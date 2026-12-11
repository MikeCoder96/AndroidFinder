package com.androidfinder.tablet;

import android.os.SystemClock;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.FilterInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;

/**
 * One host connection over a {@link Link}: a reader thread that parses framed messages, a writer
 * thread that drains a queue (so callers never block on the link) and sends PING after 1 s of
 * silence, and a watchdog that closes the session after 5 s without receiving a byte.
 */
final class Session {
    private static final String TAG = "AndroidFinder.Session";
    private static final long PING_INTERVAL_MS = 1000;
    private static final long RECEIVE_TIMEOUT_MS = 5000;

    interface Listener {
        void onStreamStart(Session s, JSONObject json);
        void onVideo(Session s, int seq, boolean keyframe, byte[] data);
        void onCursorPos(Session s, int x, int y, boolean visible);
        void onCursorShape(Session s, int w, int h, int hotX, int hotY, byte[] rgba);
        void onNotice(Session s, String level, String text);
        void onHostStats(Session s, JSONObject json);
        void onAudioStart(Session s, int rate, int channels);
        /** {@code pcm} is reused by the next AUDIO: consume it before returning. */
        void onAudio(Session s, byte[] pcm, int len);
        void onAudioStop(Session s);
        void onClosed(Session s, String reason);
    }

    final Link link;
    private final Listener listener;

    private final ArrayDeque<byte[]> queue = new ArrayDeque<>();
    private boolean closed;
    /** Guarded by queue: the writer sends BYE before it exits (accessory; USB has no FIN). */
    private boolean byeOnClose;
    private volatile long lastReceiveMs;
    private long lastSendMs;
    private final java.util.concurrent.CountDownLatch writerDone = new java.util.concurrent.CountDownLatch(1);

    Session(Link link, Listener listener) {
        this.link = link;
        this.listener = listener;
        lastReceiveMs = lastSendMs = SystemClock.elapsedRealtime();
    }

    /**
     * Sends HELLO and starts the writer and watchdog. With {@code readerThread} false the caller
     * runs {@link #readLoop} itself (the accessory's long-lived reader thread).
     */
    void start(byte[] hello, boolean readerThread) {
        send(hello);
        if (readerThread) {
            Thread reader = new Thread(this::readLoop, "androidfinder-reader");
            reader.setPriority(Thread.MAX_PRIORITY);
            reader.start();
        }
        new Thread(this::writeLoop, "androidfinder-writer").start();
        new Thread(this::watchdogLoop, "androidfinder-watchdog").start();
    }

    /** The 5 s silence rule; separate so a writer blocked on the link cannot defeat it. */
    private void watchdogLoop() {
        while (true) {
            synchronized (queue) {
                if (closed) return;
            }
            long idle = SystemClock.elapsedRealtime() - lastReceiveMs;
            if (idle >= RECEIVE_TIMEOUT_MS) {
                close("No data from the Mac for 5 s");
                return;
            }
            try {
                Thread.sleep(Math.min(500, RECEIVE_TIMEOUT_MS - idle));
            } catch (InterruptedException e) {
                return;
            }
        }
    }

    /** Thread-safe, non-blocking. A MOUSE move replaces a still-queued MOUSE move at the tail. */
    void send(byte[] message) {
        synchronized (queue) {
            if (closed) return;
            if (Protocol.isMouseMove(message) && !queue.isEmpty()
                    && Protocol.isMouseMove(queue.peekLast())) {
                queue.pollLast();
            }
            queue.addLast(message);
            queue.notify();
        }
    }

    /** This side ends the session; on the accessory the Mac is told with BYE. */
    void close(String reason) {
        close(reason, true);
    }

    /** {@code sayBye} false: the link is gone or the Mac already said BYE. */
    void close(String reason, boolean sayBye) {
        synchronized (queue) {
            if (closed) return;
            closed = true;
            byeOnClose = sayBye && link.isAccessory();
            queue.clear();
            queue.notifyAll();
        }
        link.close();
        Log.i(TAG, "closed: " + reason);
        listener.onClosed(this, reason);
    }

    /** True once the writer thread has finished (its BYE, if any, written), false on timeout. */
    boolean awaitWriterDone(long timeoutMs) {
        try {
            return writerDone.await(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    private void writeLoop() {
        byte[][] batch = new byte[64][];
        byte[] buf = new byte[64 * 1024];
        byte[] ping = Protocol.empty(Protocol.PING);
        try {
            OutputStream out = link.out;
            boolean bye = false;
            while (true) {
                int n = 0;
                synchronized (queue) {
                    while (!closed && queue.isEmpty()) {
                        long idle = SystemClock.elapsedRealtime() - lastSendMs;
                        if (idle >= PING_INTERVAL_MS) {
                            queue.add(ping);
                            break;
                        }
                        queue.wait(Math.max(1, PING_INTERVAL_MS - idle));
                    }
                    if (closed) {
                        bye = byeOnClose;
                        n = -1;
                    }
                    while (n >= 0 && n < batch.length && !queue.isEmpty()) batch[n++] = queue.pollFirst();
                }
                if (n < 0) {
                    if (bye) {
                        out.write(Protocol.empty(Protocol.BYE)); // 5 bytes: never a multiple of 512
                        out.flush();
                    }
                    return;
                }
                // One write per batch (one USB transfer on the accessory).
                int len = 0;
                for (int i = 0; i < n; i++) len += batch[i].length;
                int total = len + (Link.needsTerminator(link.packetized, len) ? ping.length : 0);
                if (total > buf.length) buf = new byte[Math.max(total, buf.length * 2)];
                int pos = 0;
                for (int i = 0; i < n; i++) {
                    System.arraycopy(batch[i], 0, buf, pos, batch[i].length);
                    pos += batch[i].length;
                    batch[i] = null;
                }
                if (total > len) System.arraycopy(ping, 0, buf, pos, ping.length);
                out.write(buf, 0, total);
                out.flush();
                lastSendMs = SystemClock.elapsedRealtime();
            }
        } catch (IOException e) {
            close("Connection lost (" + e.getMessage() + ")");
        } catch (InterruptedException e) {
            close("Interrupted");
        } finally {
            writerDone.countDown();
        }
    }

    /** Stamps {@link #lastReceiveMs} on every byte received (the watchdog's clock). */
    private final class Stamping extends FilterInputStream {
        Stamping(InputStream in) {
            super(in);
        }

        @Override
        public int read() throws IOException {
            int b = in.read();
            if (b >= 0) lastReceiveMs = SystemClock.elapsedRealtime();
            return b;
        }

        @Override
        public int read(byte[] b, int off, int len) throws IOException {
            int n = in.read(b, off, len);
            if (n > 0) lastReceiveMs = SystemClock.elapsedRealtime();
            return n;
        }
    }

    /** Parses messages from {@link Link#in} until the link fails or the session is closed. */
    void readLoop() {
        try {
            DataInputStream in = new DataInputStream(new Stamping(link.in));
            byte[] header = new byte[Protocol.HEADER_SIZE];
            byte[] small = new byte[64];
            byte[] audio = new byte[0];
            boolean audioOk = false;
            boolean formatLogged = false;
            while (true) {
                in.readFully(header);
                int type = header[0] & 0xFF;
                int len = le32(header, 1);
                if (len < 0 || len > Protocol.MAX_PAYLOAD) {
                    close("Protocol error: bad payload length " + (len & 0xFFFFFFFFL));
                    return;
                }
                long handleStart = SystemClock.uptimeMillis();
                switch (type) {
                    case Protocol.VIDEO: {
                        if (len < 13) { skip(in, len); break; }
                        in.readFully(small, 0, 13);
                        int seq = le32(small, 0);
                        boolean key = (small[12] & 1) != 0;
                        byte[] data = new byte[len - 13];
                        in.readFully(data);
                        listener.onVideo(this, seq, key, data);
                        break;
                    }
                    case Protocol.CURSOR_POS: {
                        if (len < 9) { skip(in, len); break; }
                        in.readFully(small, 0, 9);
                        skip(in, len - 9);
                        listener.onCursorPos(this, le32(small, 0), le32(small, 4), small[8] != 0);
                        break;
                    }
                    case Protocol.CURSOR_SHAPE: {
                        if (len < 8) { skip(in, len); break; }
                        in.readFully(small, 0, 8);
                        int w = le16(small, 0), h = le16(small, 2);
                        int hx = le16(small, 4), hy = le16(small, 6);
                        long need = (long) w * h * 4;
                        if (need > len - 8) { skip(in, len - 8); break; }
                        byte[] rgba = new byte[(int) need];
                        in.readFully(rgba);
                        skip(in, (int) (len - 8 - need));
                        listener.onCursorShape(this, w, h, hx, hy, rgba);
                        break;
                    }
                    case Protocol.STREAM_START: {
                        JSONObject json = readJson(in, len);
                        if (json != null) listener.onStreamStart(this, json);
                        break;
                    }
                    case Protocol.HOST_STATS: {
                        JSONObject json = readJson(in, len);
                        if (json != null) listener.onHostStats(this, json);
                        break;
                    }
                    case Protocol.NOTICE: {
                        JSONObject json = readJson(in, len);
                        if (json != null) {
                            listener.onNotice(this, json.optString("level", "info"),
                                    json.optString("text", ""));
                        }
                        break;
                    }
                    case Protocol.AUDIO_START: {
                        JSONObject json = readJson(in, len);
                        if (json == null) break;
                        String format = json.optString("format", "s16le");
                        int rate = json.optInt("rate"), channels = json.optInt("channels", 2);
                        audioOk = "s16le".equals(format) && rate > 0 && (channels == 1 || channels == 2);
                        if (audioOk) {
                            listener.onAudioStart(this, rate, channels);
                        } else {
                            if (!formatLogged) Log.w(TAG, "unsupported AUDIO_START " + json);
                            formatLogged = true;
                            listener.onAudioStop(this);
                        }
                        break;
                    }
                    case Protocol.AUDIO: {
                        if (!audioOk) { skip(in, len); break; }
                        if (audio.length < len) audio = new byte[len];
                        in.readFully(audio, 0, len);
                        listener.onAudio(this, audio, len);
                        break;
                    }
                    case Protocol.AUDIO_STOP:
                        skip(in, len);
                        audioOk = false;
                        listener.onAudioStop(this);
                        break;
                    case Protocol.BYE:
                        skip(in, len);
                        close("The Mac ended the session", false);
                        break;
                    default:
                        skip(in, len); // PING and unknown types
                }
                // Video frames queue behind whatever this thread is doing: a long message
                // (payload read + handling) is a visible stall, so say which one it was.
                long took = SystemClock.uptimeMillis() - handleStart;
                if (took > 30) Log.w(TAG, "reader: message 0x" + Integer.toHexString(type) + " (" + len + " B) took " + took + " ms");
            }
        } catch (EOFException e) {
            close("The Mac closed the connection");
        } catch (IOException e) {
            close("Connection lost (" + e.getMessage() + ")");
        } catch (RuntimeException e) {
            Log.e(TAG, "reader crashed", e);
            close("Internal error: " + e);
        }
    }

    private static JSONObject readJson(DataInputStream in, int len) throws IOException {
        byte[] b = new byte[len];
        in.readFully(b);
        try {
            return new JSONObject(new String(b, StandardCharsets.UTF_8));
        } catch (JSONException e) {
            Log.w(TAG, "bad JSON payload", e);
            return null;
        }
    }

    private static void skip(DataInputStream in, int n) throws IOException {
        while (n > 0) {
            int s = in.skipBytes(n);
            if (s <= 0) {
                in.readByte();
                s = 1;
            }
            n -= s;
        }
    }

    private static int le32(byte[] b, int o) {
        return (b[o] & 0xFF) | (b[o + 1] & 0xFF) << 8 | (b[o + 2] & 0xFF) << 16 | (b[o + 3] & 0xFF) << 24;
    }

    private static int le16(byte[] b, int o) {
        return (b[o] & 0xFF) | (b[o + 1] & 0xFF) << 8;
    }
}
