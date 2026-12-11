package com.androidfinder.tablet;

import java.io.BufferedInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Socket;

/**
 * The byte stream a {@link Session} runs over: a TCP socket (Wi-Fi, or USB through adb forward)
 * or the USB accessory (AOA) bulk pipes. See PROTOCOL.md "Link rules" for the accessory.
 */
final class Link {
    static final String USB = "USB";
    static final String USB_ADB = "USB (adb)";
    static final String WIFI = "Wi-Fi";

    /** USB bulk transfer size the accessory is always read with. */
    static final int TRANSFER_SIZE = 16384;
    /** High-speed bulk max packet size: a write of a multiple of this would not end a transfer. */
    static final int MAX_PACKET = 512;

    /** {@link #USB}, {@link #USB_ADB} or {@link #WIFI}. */
    final String kind;
    /** Peer address for TCP, else null. */
    final String address;
    /** Accessory: reads are whole transfers, writes avoid multiples of 512 (Link rules). */
    final boolean packetized;
    final InputStream in;
    final OutputStream out;
    private final AutoCloseable closer;

    private Link(String kind, String address, boolean packetized, InputStream in, OutputStream out,
                 AutoCloseable closer) {
        this.kind = kind;
        this.address = address;
        this.packetized = packetized;
        this.in = in;
        this.out = out;
        this.closer = closer;
    }

    static Link tcp(Socket socket) throws IOException {
        socket.setTcpNoDelay(true);
        socket.setKeepAlive(true);
        boolean loopback = socket.getInetAddress() != null && socket.getInetAddress().isLoopbackAddress();
        String address = socket.getInetAddress() == null ? "?" : socket.getInetAddress().getHostAddress();
        return new Link(loopback ? USB_ADB : WIFI, address, false,
                new BufferedInputStream(socket.getInputStream(), 256 * 1024), socket.getOutputStream(), socket);
    }

    /**
     * One session on the long-lived accessory ({@link AccessoryChannel}): closing it only ends
     * the session ({@code onClose}); the accessory stays open for the next connection.
     */
    static Link accessorySession(InputStream in, OutputStream out, Runnable onClose) {
        return new Link(USB, null, true, in, out, onClose::run);
    }

    boolean isAccessory() {
        return packetized;
    }

    /** Idempotent; ends the session's use of the link (TCP: closes the socket). */
    void close() {
        try {
            closer.close();
        } catch (Exception ignored) {
        }
    }

    /** A write of {@code length} bytes needs an empty PING appended to end the USB transfer. */
    static boolean needsTerminator(boolean packetized, int length) {
        return packetized && length % MAX_PACKET == 0;
    }
}
