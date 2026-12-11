package com.androidfinder.tablet;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

import org.junit.Test;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayDeque;

public class LinkTest {

    /** Hands out one queued "transfer" per read and fails on any read shorter than 16 KiB. */
    private static final class Transfers extends InputStream {
        final ArrayDeque<byte[]> transfers = new ArrayDeque<>();
        Runnable beforeRead = () -> { };

        @Override
        public int read() {
            throw new AssertionError("single-byte read");
        }

        @Override
        public int read(byte[] b, int off, int len) {
            assertEquals(0, off);
            assertEquals(Link.TRANSFER_SIZE, len);
            beforeRead.run();
            byte[] t = transfers.poll();
            if (t == null) return -1;
            System.arraycopy(t, 0, b, 0, t.length);
            return t.length;
        }
    }

    private static final byte[] PING = Protocol.empty(Protocol.PING);

    @Test
    public void byeIsAnEmptyMessageThatEndsATransfer() {
        assertArrayEquals(new byte[] {0x7E, 0, 0, 0, 0}, Protocol.empty(Protocol.BYE));
        assertFalse(Link.needsTerminator(true, Protocol.empty(Protocol.BYE).length));
    }

    @Test
    public void readsWholeTransfersAndServesLeftovers() throws IOException {
        Transfers src = new Transfers();
        byte[] a = new byte[10];
        byte[] b = new byte[Link.TRANSFER_SIZE];
        for (int i = 0; i < a.length; i++) a[i] = (byte) i;
        for (int i = 0; i < b.length; i++) b[i] = (byte) (i * 7);
        src.transfers.add(a);
        src.transfers.add(b);
        AccessoryChannel.Transfers t = new AccessoryChannel.Transfers(src);
        DataInputStream in = new DataInputStream(t.newView());
        byte[] header = new byte[3];
        in.readFully(header);
        assertArrayEquals(new byte[] {0, 1, 2}, header);
        byte[] rest = new byte[7 + 100];
        in.readFully(rest); // spans both transfers
        for (int i = 0; i < 7; i++) assertEquals(i + 3, rest[i]);
        for (int i = 0; i < 100; i++) assertEquals((byte) (i * 7), rest[7 + i]);
        assertEquals(Link.TRANSFER_SIZE - 100, in.skipBytes(Link.TRANSFER_SIZE));
        assertEquals(-1, in.read());
    }

    @Test
    public void endedSessionGetsNoLeftoverAndHandsOverTheNextTransfer() throws IOException {
        Transfers src = new Transfers();
        src.transfers.add(new byte[] {1, 2, 3, 4});
        AccessoryChannel.Transfers t = new AccessoryChannel.Transfers(src);
        AccessoryChannel.Transfers.View v = t.newView();
        assertEquals(1, v.read());
        v.end();
        try {
            v.read();
            fail();
        } catch (EOFException expected) {
        }
        assertFalse(v.handedOver);

        // Ended while blocked in the read: the transfer that wakes it belongs to the next connection.
        AccessoryChannel.Transfers.View w = t.newView();
        t.drop();
        src.beforeRead = w::end;
        src.transfers.add(PING);
        try {
            w.read();
            fail();
        } catch (EOFException expected) {
        }
        assertTrue(w.handedOver);
        assertTrue(t.startsWithPing());
    }

    @Test
    public void connectionsStartWithAWholePing() throws IOException {
        Transfers src = new Transfers();
        src.transfers.add(new byte[] {0x7F, 0, 0});
        src.transfers.add(new byte[] {0x7F, 1, 0, 0, 0, 9});
        byte[] pingThenMore = new byte[12];
        System.arraycopy(PING, 0, pingThenMore, 0, PING.length);
        src.transfers.add(pingThenMore);
        AccessoryChannel.Transfers t = new AccessoryChannel.Transfers(src);
        assertTrue(t.next());
        assertFalse(t.startsWithPing()); // too short
        assertTrue(t.next());
        assertFalse(t.startsWithPing()); // PING header with a payload length
        assertTrue(t.next());
        assertTrue(t.startsWithPing());
        assertFalse(t.next());
    }

    @Test
    public void terminatorOnlyForWholePacketsOnTheAccessory() {
        assertTrue(Link.needsTerminator(true, 512));
        assertTrue(Link.needsTerminator(true, 16384));
        assertFalse(Link.needsTerminator(true, 513));
        assertFalse(Link.needsTerminator(true, 5));
        assertFalse(Link.needsTerminator(false, 512));
    }
}
