package com.androidfinder.tablet;

import android.os.ParcelFileDescriptor;
import android.util.Log;

import java.io.EOFException;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;

/**
 * The opened USB accessory, kept open while it is attached. One long-lived reader thread runs
 * the sessions one after another: closing the file does not unblock a pending accessory read
 * (the thread sits in the kernel until the next transfer), so the file is never closed between
 * sessions. A transfer that starts with a whole PING on an idle link starts a new session (the
 * Mac opens every connection with one); anything else on an idle link is a dead connection's
 * leftover and is dropped.
 */
final class AccessoryChannel {
    private static final String TAG = "AndroidFinder.Accessory";

    interface Host {
        /** Reader thread: a new connection began. Return the started session, or null to refuse. */
        Session onAccessoryConnection(AccessoryChannel channel, Link link);
        /**
         * Reader thread: the link ended by itself (EOF / I/O error: unplugged, USB functions
         * changed). The file is already closed; reopen only on a fresh attach.
         */
        void onAccessoryLost(AccessoryChannel channel, String reason);
    }

    private final ParcelFileDescriptor pfd;
    private final Transfers transfers;
    private final OutputStream out;
    private final Host host;
    private volatile boolean closed;
    /** The session running on the reader thread (or the last one), for BYE on close. */
    private volatile Session current;

    AccessoryChannel(ParcelFileDescriptor pfd, Host host) {
        this.pfd = pfd;
        this.host = host;
        transfers = new Transfers(new FileInputStream(pfd.getFileDescriptor()));
        out = new FileOutputStream(pfd.getFileDescriptor());
    }

    void start() {
        Thread t = new Thread(this::loop, "androidfinder-accessory");
        t.setPriority(Thread.MAX_PRIORITY);
        t.start();
    }

    /**
     * Idempotent. Ends the running session with BYE, then closes the file once that is written
     * (bounded wait, off the caller's thread: a USB write blocks while the Mac does not read).
     * A read still pending in the kernel returns with the next transfer (or on detach).
     */
    void close(String reason) {
        if (closed) return;
        closed = true;
        Session s = current;
        new Thread(() -> {
            if (s != null) {
                s.close(reason);
                s.awaitWriterDone(500);
            }
            try {
                pfd.close();
            } catch (IOException ignored) {
            }
        }, "androidfinder-accessory-close").start();
    }

    private void loop() {
        String reason = "USB accessory closed";
        try {
            boolean pending = false; // the buffer holds a transfer not looked at yet
            while (!closed) {
                if (!pending && !transfers.next()) {
                    reason = "The USB connection ended";
                    break;
                }
                pending = false;
                if (closed) break;
                if (!transfers.startsWithPing()) {
                    transfers.drop();
                    continue;
                }
                Transfers.View view = transfers.newView();
                // The previous session's writer may still be finishing its BYE: keep the order.
                Session prev = current;
                if (prev != null) prev.awaitWriterDone(1000);
                Session s = host.onAccessoryConnection(this,
                        Link.accessorySession(view, out, view::end));
                if (s == null) {
                    transfers.drop(); // refused (another link is in use): the Mac keeps pinging
                    continue;
                }
                current = s;
                s.readLoop();
                if (view.failure != null) throw view.failure;
                pending = view.handedOver;
                if (!pending) transfers.drop(); // never feed a dead session's tail to the next one
            }
        } catch (IOException e) {
            reason = "USB connection lost (" + e.getMessage() + ")";
        }
        Log.i(TAG, "accessory reader finished: " + reason);
        if (closed) return; // closed by us; close() releases the file
        // The link is gone: end the session without BYE and release the file now, so the system
        // can open /dev/usb_accessory again (it must, to switch a host into accessory mode).
        closed = true;
        Session s = current;
        if (s != null) s.close(reason, false);
        try {
            pfd.close();
        } catch (IOException ignored) {
        }
        host.onAccessoryLost(this, reason);
    }

    /**
     * Whole-transfer reads ({@link Link#TRANSFER_SIZE}) with a leftover buffer: the accessory
     * driver loses data on reads shorter than a transfer. Single reader thread.
     */
    static final class Transfers {
        private final InputStream in;
        private final byte[] buf = new byte[Link.TRANSFER_SIZE];
        private int pos, end;

        Transfers(InputStream in) {
            this.in = in;
        }

        /** Reads the next transfer into the (empty) buffer; false at end of stream. */
        boolean next() throws IOException {
            int n;
            do {
                n = in.read(buf, 0, Link.TRANSFER_SIZE);
            } while (n == 0);
            if (n < 0) return false;
            pos = 0;
            end = n;
            return true;
        }

        boolean startsWithPing() {
            return end - pos >= Protocol.HEADER_SIZE && (buf[pos] & 0xFF) == Protocol.PING
                    && buf[pos + 1] == 0 && buf[pos + 2] == 0 && buf[pos + 3] == 0 && buf[pos + 4] == 0;
        }

        void drop() {
            pos = end = 0;
        }

        View newView() {
            return new View();
        }

        /** One session's stream. Ends on {@link #end}; a transfer that arrives afterwards is handed over. */
        final class View extends InputStream {
            private volatile boolean ended;
            boolean handedOver;
            IOException failure;

            void end() {
                ended = true;
            }

            @Override
            public int read() throws IOException {
                byte[] one = new byte[1];
                return read(one, 0, 1) < 0 ? -1 : one[0] & 0xFF;
            }

            @Override
            public int read(byte[] b, int off, int len) throws IOException {
                if (len == 0) return 0;
                if (ended) throw new EOFException("session ended");
                if (pos >= end) {
                    boolean got;
                    try {
                        got = next();
                    } catch (IOException e) {
                        failure = e;
                        throw e;
                    }
                    if (!got) return -1;
                    if (ended) {
                        handedOver = true; // the first transfer of the next connection
                        throw new EOFException("session ended");
                    }
                }
                int n = Math.min(len, end - pos);
                System.arraycopy(buf, pos, b, off, n);
                pos += n;
                return n;
            }

            @Override
            public int available() {
                return ended ? 0 : end - pos;
            }
        }
    }
}
