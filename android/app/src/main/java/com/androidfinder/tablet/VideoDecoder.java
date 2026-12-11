package com.androidfinder.tablet;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;
import android.view.Choreographer;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.util.ArrayDeque;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Video decoder (AV1 / HEVC / H.264) in MediaCodec async mode. All codec state lives on one
 * HandlerThread; the socket reader only posts frames here and never blocks. Every submitted frame
 * yields exactly one {@link Sink#onFrameDone} (decode time 0 when it was dropped or failed).
 */
final class VideoDecoder {
    private static final String TAG = "AndroidFinder.Decoder";
    private static final int MAX_PENDING = 8;
    private static final long STALL_MS = 1000;
    private static final long KEY_REQUEST_MIN_INTERVAL_MS = 250;
    /** Decoded pictures that may wait for a refresh before older ones are dropped (latency bound). */
    private static final int MAX_READY = 2;

    interface Sink {
        void onFrameDone(int seq, int decodeMicros);
        void onKeyframeNeeded();
        void onDecoderError(String message);
        /**
         * Decoder busy time for one frame: output time minus max(queued, previous output). Unlike
         * FRAME_DONE's queued→rendered latency it excludes waiting behind earlier frames, so it
         * is the per-frame cost that must fit in 1/fps for the decoder to keep up.
         */
        void onDecodeServiceTime(int micros);
    }

    static final class Choice {
        final String codec;   // Codecs id
        final String mime;
        final String name;
        /** Measured by DecoderProbe when available, else MediaCodecInfo's flags. */
        final boolean hardware;
        /** What MediaCodecInfo claims (may disagree with the measurement). */
        final boolean flagHardware;
        final MediaCodecInfo.VideoCapabilities caps;

        Choice(String codec, String mime, String name, boolean hardware, boolean flagHardware,
               MediaCodecInfo.VideoCapabilities caps) {
            this.codec = codec;
            this.mime = mime;
            this.name = name;
            this.hardware = hardware;
            this.flagHardware = flagHardware;
            this.caps = caps;
        }

        Choice withHardware(boolean measuredHardware) {
            return new Choice(codec, mime, name, measuredHardware, flagHardware, caps);
        }

        /** VideoCapabilities.areSizeAndRateSupported, null if the decoder reports nothing. */
        Boolean supports(int w, int h, int fps) {
            if (caps == null) return null;
            try {
                return caps.areSizeAndRateSupported(w, h, fps);
            } catch (RuntimeException e) {
                return null;
            }
        }
    }

    /**
     * Decoder candidates per codec (Codecs.IDS order), best first: hardware, then dav1d for
     * AV1, then any other software decoder. Secure-only components are skipped.
     */
    static java.util.Map<String, java.util.List<Choice>> candidates() {
        java.util.Map<String, java.util.List<Choice>> map = new java.util.LinkedHashMap<>();
        MediaCodecInfo[] infos = new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
        for (String id : Codecs.IDS) {
            String mime = Codecs.mime(id);
            java.util.List<Choice> hw = new java.util.ArrayList<>(), preferredSw = new java.util.ArrayList<>(),
                    sw = new java.util.ArrayList<>();
            for (MediaCodecInfo info : infos) {
                if (info.isEncoder() || info.getName().endsWith(".secure")) continue;
                boolean supports = false;
                for (String t : info.getSupportedTypes()) supports |= t.equalsIgnoreCase(mime);
                if (!supports) continue;
                boolean isHw = info.isHardwareAccelerated() && !info.isSoftwareOnly();
                MediaCodecInfo.VideoCapabilities caps = null;
                try {
                    caps = info.getCapabilitiesForType(mime).getVideoCapabilities();
                } catch (RuntimeException ignored) {
                }
                Choice c = new Choice(id, mime, info.getName(), isHw, isHw, caps);
                if (isHw) hw.add(c);
                else if (info.getName().contains("dav1d")) preferredSw.add(c);
                else sw.add(c);
            }
            hw.addAll(preferredSw);
            hw.addAll(sw);
            if (!hw.isEmpty()) map.put(id, hw);
        }
        return map;
    }

    /** Flag-based choice (first candidate per codec), used until the probe has measured them. */
    static java.util.Map<String, Choice> firstCandidates(java.util.Map<String, java.util.List<Choice>> candidates) {
        java.util.Map<String, Choice> map = new java.util.LinkedHashMap<>();
        for (java.util.Map.Entry<String, java.util.List<Choice>> e : candidates.entrySet()) {
            map.put(e.getKey(), e.getValue().get(0));
        }
        return map;
    }

    private static final class Frame {
        final int seq;
        final boolean key;
        final byte[] data;
        final long arrivalNanos = System.nanoTime();

        Frame(int seq, boolean key, byte[] data) {
            this.seq = seq;
            this.key = key;
            this.data = data;
        }
    }

    private static final class InFlight {
        final long pts;
        final int seq;
        final long queuedNanos;

        InFlight(long pts, int seq, long queuedNanos) {
            this.pts = pts;
            this.seq = seq;
            this.queuedNanos = queuedNanos;
        }
    }

    private volatile java.util.Map<String, Choice> decoders;
    /** Decoder of the current stream (null before the first STREAM_START). */
    volatile Choice choice;
    private final Sink sink;
    private final HandlerThread thread;
    private final Handler handler;

    // Codec-thread state.
    private MediaCodec codec;
    private Surface surface;
    private int width, height, fps;
    private int maxInputSize;
    private final ArrayDeque<Frame> pending = new ArrayDeque<>();
    private final ArrayDeque<Integer> freeInputs = new ArrayDeque<>();
    private final ArrayDeque<InFlight> inFlight = new ArrayDeque<>();
    private long nextPts;
    private boolean needKey = true;
    private long lastKeyRequestMs;
    private boolean decodedSinceConfigure;
    private FrameRenderer renderer;
    private boolean watchdogScheduled;
    private long lastOutputNanos;

    // Frame pacing (codec thread). A picture released the moment it is decoded is dropped by the
    // display whenever the next one is decoded within the same refresh: measured on the Tab S8 Ultra
    // at 2960x1848@120, ~102 frames/s received but only 86/s shown, a skipped step every few
    // frames (visible stutter at any speed). Decoded pictures therefore wait here and one is
    // released per display refresh, aimed at the next one.
    private final ArrayDeque<long[]> ready = new ArrayDeque<>();   // {output index, pts}
    private Choreographer choreographer;
    private boolean vsyncPosted;
    private long lastVsyncNanos;
    private long vsyncPeriodNanos = 8_333_333;

    // Stats (read from the UI thread).
    final AtomicInteger renderedFrames = new AtomicInteger();
    final AtomicLong decodeMicrosTotal = new AtomicLong();

    VideoDecoder(java.util.Map<String, Choice> decoders, Sink sink) {
        this.decoders = decoders;
        this.sink = sink;
        thread = new HandlerThread("androidfinder-codec", Process.THREAD_PRIORITY_URGENT_DISPLAY);
        thread.start();
        handler = new Handler(thread.getLooper());
    }

    /** The probe replaced the flag-based choices; takes effect at the next STREAM_START. */
    void setDecoders(java.util.Map<String, Choice> map) {
        decoders = map;
    }

    /** STREAM_START: (re)create the decoder for this codec and these dimensions. */
    void configure(int w, int h, int frameRate, String codecId) {
        handler.post(() -> {
            dropPending();
            releaseCodec(); // always a fresh codec: a codec switch must not reuse the old one
            Choice c = codecId == null ? null : decoders.get(codecId);
            choice = c;
            if (c == null) {
                width = height = fps = 0; // frames are completed as dropped
                sink.onDecoderError("This tablet cannot decode the stream's codec ("
                        + (codecId == null ? "unknown" : Codecs.name(codecId)) + ")");
                return;
            }
            width = w;
            height = h;
            fps = frameRate;
            maxInputSize = Math.max(1 << 20, w * h / 2);
            decodedSinceConfigure = false;
            if (surface != null) startCodec();
        });
    }

    void submit(int seq, boolean key, byte[] data) {
        Frame f = new Frame(seq, key, data);
        handler.post(() -> {
            if (width == 0) { // no STREAM_START yet
                sink.onFrameDone(f.seq, 0);
                return;
            }
            pending.addLast(f);
            while (pending.size() > MAX_PENDING) {
                sink.onFrameDone(pending.pollFirst().seq, 0);
                needKey = true;
            }
            feed();
            if (codec != null) scheduleWatchdog();
        });
    }

    /**
     * Frames released to a GL SurfaceTexture are drawn later; the renderer then calls
     * {@link #frameRendered} so FRAME_DONE follows the actual draw.
     */
    interface FrameRenderer {
        /** Codec thread: the picture with this pts was released to the renderer's surface. */
        void onDecoded(long ptsUs, int seq, long queuedNanos);
        /** Codec thread: the codec is going away; complete every frame not drawn yet. */
        void flush();
    }

    /** Any thread: one frame reached the screen (or was dropped, decodeMicros 0). */
    void frameRendered(int seq, int decodeMicros) {
        if (decodeMicros > 0) {
            renderedFrames.incrementAndGet();
            decodeMicrosTotal.addAndGet(decodeMicros);
        }
        sink.onFrameDone(seq, decodeMicros);
    }

    /**
     * Output surface created (non-null) or destroyed (null), optionally drawn by a GL renderer.
     * Blocks until the codec no longer uses the old surface, as required before surfaceDestroyed
     * returns.
     */
    void setOutput(Surface s, FrameRenderer r) {
        CountDownLatch done = new CountDownLatch(1);
        handler.post(() -> {
            try {
                if (s == surface && r == renderer) return;
                releaseCodec();
                surface = s;
                renderer = r;
                if (s != null && width > 0) {
                    startCodec();
                    Frame first = pending.peekFirst();
                    // Before the first frame of a stream the host's keyframe is still on its way.
                    if (decodedSinceConfigure && (first == null || !first.key)) requestKeyframe();
                }
            } finally {
                done.countDown();
            }
        });
        try {
            done.await(2, TimeUnit.SECONDS);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
    }

    /** Session ended: forget everything (no FRAME_DONE, the connection is gone). */
    void reset() {
        handler.post(() -> {
            pending.clear();
            inFlight.clear();
            releaseCodec();
            width = height = fps = 0;
        });
    }

    void shutdown() {
        reset();
        thread.quitSafely();
    }

    private MediaFormat format(Choice ch, boolean optionalKeys) {
        return buildFormat(ch.mime, width, height, fps, maxInputSize, optionalKeys);
    }

    /** The decoder format of the real stream path (also used by DecoderProbe). */
    static MediaFormat buildFormat(String mime, int width, int height, int fps, int maxInputSize,
                                   boolean optionalKeys) {
        MediaFormat f = MediaFormat.createVideoFormat(mime, width, height);
        f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxInputSize);
        if (optionalKeys) {
            if (Build.VERSION.SDK_INT >= 30) f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
            f.setInteger(MediaFormat.KEY_PRIORITY, 0);
            if (fps > 0) f.setInteger(MediaFormat.KEY_OPERATING_RATE, fps);
            // Qualcomm decoders otherwise hold each picture until the NEXT input arrives (measured
            // on the Tab S8 Ultra: c2.qti.avc.decoder without these keys never outputs an isolated
            // frame — a static screen would not show its last change). Ignored by other decoders.
            f.setInteger("vendor.qti-ext-dec-low-latency.enable", 1);
            f.setInteger("vendor.qti-ext-dec-picture-order.enable", 1); // decode order: no B-frames
        }
        return f;
    }

    private void startCodec() {
        Choice ch = choice;
        MediaCodec c = null;
        try {
            c = MediaCodec.createByCodecName(ch.name);
            final MediaCodec self = c;
            MediaCodec.Callback cb = new MediaCodec.Callback() {
                @Override
                public void onInputBufferAvailable(MediaCodec mc, int index) {
                    if (mc != codec) return;
                    freeInputs.addLast(index);
                    feed();
                }

                @Override
                public void onOutputBufferAvailable(MediaCodec mc, int index, MediaCodec.BufferInfo info) {
                    if (mc != codec) return;
                    boolean render = info.size > 0 || (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) == 0;
                    if (render && renderer == null) {
                        // Direct to the screen: shown at the next refresh (see `ready`), but FRAME_DONE
                        // goes now. Acknowledging only once shown kept each frame in the host's window
                        // 4-8 ms longer: at 2960x1848@120 the window filled and the Mac dropped 4-31
                        // captured frames a second (skipped steps). `ready` already bounds the wait.
                        ready.addLast(new long[] {index, info.presentationTimeUs});
                        completed(info.presentationTimeUs);
                        postVsync();
                        return;
                    }
                    try {
                        mc.releaseOutputBuffer(index, render);   // the GPU renderer paces its own drawing
                    } catch (RuntimeException e) {
                        recover("releaseOutputBuffer failed: " + e);
                        return;
                    }
                    completed(info.presentationTimeUs);
                }

                @Override
                public void onError(MediaCodec mc, MediaCodec.CodecException e) {
                    if (mc != codec) return;
                    Log.w(TAG, "codec error", e);
                    recover("Decoder error: " + e.getDiagnosticInfo());
                }

                @Override
                public void onOutputFormatChanged(MediaCodec mc, MediaFormat format) {
                    Log.i(TAG, "output format " + format);
                }
            };
            c.setCallback(cb, handler);
            try {
                c.configure(format(ch, true), surface, null, 0);
            } catch (RuntimeException e) {
                Log.w(TAG, "configure with low-latency keys failed, retrying without", e);
                c.reset();
                c.setCallback(cb, handler);
                c.configure(format(ch, false), surface, null, 0);
            }
            codec = self;
            freeInputs.clear();
            needKey = true;
            c.start();
            Log.i(TAG, "started " + ch.name + " " + width + "x" + height + "@" + fps);
        } catch (Exception e) {
            Log.e(TAG, "cannot start decoder", e);
            if (c != null) c.release();
            codec = null;
            sink.onDecoderError("Cannot start the " + Codecs.name(ch.codec) + " decoder: " + e.getMessage());
        }
    }

    private void releaseCodec() {
        MediaCodec c = codec;
        codec = null;
        freeInputs.clear();
        ready.clear();   // output indices die with the codec; their frames are completed just below
        for (InFlight f : inFlight) sink.onFrameDone(f.seq, 0);
        inFlight.clear();
        if (renderer != null) renderer.flush();
        if (c == null) return;
        try {
            c.stop();
        } catch (RuntimeException ignored) {
        }
        c.release();
    }

    /** Codec thread: run {@link #vsync} at the next display refresh (Choreographer of this looper). */
    private void postVsync() {
        if (vsyncPosted) return;
        vsyncPosted = true;
        if (choreographer == null) choreographer = Choreographer.getInstance();
        choreographer.postFrameCallback(vsync);
    }

    /**
     * Codec thread, once per display refresh while pictures wait: release the oldest, timed for the
     * next refresh, so two pictures never compete for one refresh (the display would drop one).
     * More than {@link #MAX_READY} waiting (the stream outruns the display): drop the oldest instead
     * of letting latency grow.
     */
    private final Choreographer.FrameCallback vsync = new Choreographer.FrameCallback() {
        @Override
        public void doFrame(long frameTimeNanos) {
            vsyncPosted = false;
            long d = frameTimeNanos - lastVsyncNanos;
            if (lastVsyncNanos != 0 && d > 4_000_000 && d < 20_000_000) {
                vsyncPeriodNanos = (vsyncPeriodNanos * 7 + d) / 8;   // follows 60/120 Hz switches
            }
            lastVsyncNanos = frameTimeNanos;
            MediaCodec c = codec;
            if (c == null) {
                ready.clear();
                return;
            }
            try {
                while (ready.size() > MAX_READY) {
                    c.releaseOutputBuffer((int) ready.pollFirst()[0], false);
                }
                long[] next = ready.pollFirst();
                if (next != null) c.releaseOutputBuffer((int) next[0], frameTimeNanos + vsyncPeriodNanos);
            } catch (RuntimeException e) {
                recover("releaseOutputBuffer failed: " + e);
                return;
            }
            if (!ready.isEmpty()) postVsync();
        }
    };

    private void dropPending() {
        for (Frame f : pending) sink.onFrameDone(f.seq, 0);
        pending.clear();
    }

    /** Decode failed: complete every outstanding frame, ask for a keyframe, start fresh. */
    private void recover(String why) {
        Log.w(TAG, "recover: " + why);
        dropPending();
        releaseCodec();
        if (surface != null && width > 0) startCodec();
        requestKeyframe();
    }

    private void requestKeyframe() {
        long now = SystemClock.elapsedRealtime();
        if (now - lastKeyRequestMs < KEY_REQUEST_MIN_INTERVAL_MS) return;
        lastKeyRequestMs = now;
        sink.onKeyframeNeeded();
    }

    private void feed() {
        while (codec != null && !pending.isEmpty() && !freeInputs.isEmpty()) {
            Frame f = pending.peekFirst();
            if (needKey && !f.key) {
                pending.pollFirst();
                sink.onFrameDone(f.seq, 0);
                requestKeyframe();
                continue;
            }
            int index = freeInputs.peekFirst();
            ByteBuffer buf;
            try {
                buf = codec.getInputBuffer(index);
            } catch (RuntimeException e) {
                recover("getInputBuffer failed: " + e);
                return;
            }
            if (buf == null) {
                freeInputs.pollFirst();
                continue;
            }
            if (f.data.length > buf.capacity()) {
                // Keep the frame queued and restart with bigger input buffers.
                maxInputSize = f.data.length + f.data.length / 2;
                Log.i(TAG, "frame of " + f.data.length + " B exceeds input buffer, restarting");
                releaseCodec();
                startCodec();
                return;
            }
            pending.pollFirst();
            freeInputs.pollFirst();
            buf.clear();
            buf.put(f.data);
            long pts = nextPts;
            nextPts += 1000;
            decodedSinceConfigure = true;
            try {
                codec.queueInputBuffer(index, 0, f.data.length, pts,
                        f.key ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
            } catch (RuntimeException e) {
                sink.onFrameDone(f.seq, 0);
                recover("queueInputBuffer failed: " + e);
                return;
            }
            inFlight.addLast(new InFlight(pts, f.seq, System.nanoTime()));
            needKey = false;
            scheduleWatchdog();
        }
    }

    private void completed(long pts) {
        while (!inFlight.isEmpty()) {
            InFlight f = inFlight.peekFirst();
            if (f.pts > pts) break;
            inFlight.pollFirst();
            if (f.pts < pts) {
                // The decoder produced no picture for it: it was corrupt or referenced a lost
                // frame. Complete it and ask for a clean keyframe.
                sink.onFrameDone(f.seq, 0);
                requestKeyframe();
                continue;
            }
            long now = System.nanoTime();
            sink.onDecodeServiceTime((int) ((now - Math.max(f.queuedNanos, lastOutputNanos)) / 1000));
            lastOutputNanos = now;
            if (renderer != null) {
                renderer.onDecoded(pts, f.seq, f.queuedNanos);
            } else {
                frameRendered(f.seq, (int) ((System.nanoTime() - f.queuedNanos) / 1000));
            }
            break;
        }
    }

    private void scheduleWatchdog() {
        if (watchdogScheduled) return;
        watchdogScheduled = true;
        handler.postDelayed(watchdog, 500);
    }

    /**
     * The codec must make progress: a queued frame without output, or a frame waiting for an
     * input buffer the codec never returns, for longer than STALL_MS means it is wedged (seen with
     * c2 dav1d after corrupt input: it stops returning input buffers). Recover instead of
     * stalling the host's FRAME_DONE window.
     */
    private final Runnable watchdog = new Runnable() {
        @Override
        public void run() {
            watchdogScheduled = false;
            if (codec == null) return;
            long now = System.nanoTime();
            InFlight oldest = inFlight.peekFirst();
            Frame waiting = pending.peekFirst();
            long age = Math.max(oldest == null ? 0 : now - oldest.queuedNanos,
                    waiting == null ? 0 : now - waiting.arrivalNanos) / 1_000_000;
            if (age > STALL_MS) {
                recover("decoder stalled (" + inFlight.size() + " in flight, " + pending.size()
                        + " waiting, " + freeInputs.size() + " free inputs)");
            } else if (oldest != null || waiting != null) {
                scheduleWatchdog();
            }
        }
    };
}
