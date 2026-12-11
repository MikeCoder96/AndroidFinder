package com.androidfinder.tablet;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

/** Wire constants and encoders for PROTOCOL.md (v2). All integers little-endian. */
final class Protocol {
    private Protocol() {}

    static final int PORT = 1450;
    static final int VERSION = 2;
    static final int MAX_PAYLOAD = 32 * 1024 * 1024;
    static final int HEADER_SIZE = 5;

    // Tablet -> host
    static final int HELLO = 0x01;
    static final int CONFIG = 0x02;
    static final int FRAME_DONE = 0x03;
    static final int KEYFRAME_REQUEST = 0x04;
    static final int MOUSE = 0x20;
    static final int SCROLL = 0x21;
    static final int PEN = 0x22;
    /** Both directions: the sender ended the session (needed on the accessory: USB has no FIN). */
    static final int BYE = 0x7E;
    static final int PING = 0x7F;

    // Host -> tablet
    static final int STREAM_START = 0x81;
    static final int VIDEO = 0x82;
    static final int CURSOR_POS = 0x83;
    static final int CURSOR_SHAPE = 0x84;
    static final int NOTICE = 0x85;
    static final int HOST_STATS = 0x86;
    static final int AUDIO_START = 0x87;
    static final int AUDIO = 0x88;
    static final int AUDIO_STOP = 0x89;

    static final int MOUSE_MOVE = 0;
    static final int MOUSE_DOWN = 1;
    static final int MOUSE_UP = 2;
    static final int BUTTON_LEFT = 0;
    static final int BUTTON_RIGHT = 1;
    static final int BUTTON_MIDDLE = 2;

    static final int PHASE_DISCRETE = 0;
    static final int PHASE_BEGAN = 1;
    static final int PHASE_CHANGED = 2;
    static final int PHASE_ENDED = 3;
    static final int PHASE_MOMENTUM = 4;
    static final int PHASE_MOMENTUM_ENDED = 5;

    static final int PEN_CONTACT = 1;
    static final int PEN_IN_RANGE = 1 << 1;
    static final int PEN_BARREL = 1 << 2;
    static final int PEN_ERASER = 1 << 3;

    private static ByteBuffer message(int type, int payloadLength) {
        ByteBuffer b = ByteBuffer.allocate(HEADER_SIZE + payloadLength).order(ByteOrder.LITTLE_ENDIAN);
        b.put((byte) type).putInt(payloadLength);
        return b;
    }

    static byte[] empty(int type) {
        return message(type, 0).array();
    }

    static byte[] json(int type, String json) {
        byte[] utf8 = json.getBytes(StandardCharsets.UTF_8);
        return message(type, utf8.length).put(utf8).array();
    }

    static byte[] frameDone(int seq, int decodeMicros) {
        return message(FRAME_DONE, 8).putInt(seq).putInt(Math.max(0, decodeMicros)).array();
    }

    static byte[] mouse(int action, int button, int x, int y) {
        return message(MOUSE, 6).put((byte) action).put((byte) button)
                .putShort((short) x).putShort((short) y).array();
    }

    static boolean isMouseMove(byte[] m) {
        return m.length == HEADER_SIZE + 6 && m[0] == MOUSE && m[HEADER_SIZE] == MOUSE_MOVE;
    }

    static byte[] scroll(int dx, int dy, int phase) {
        return message(SCROLL, 5).putShort(clampShort(dx)).putShort(clampShort(dy))
                .put((byte) phase).array();
    }

    static byte[] pen(int flags, int x, int y, int pressure, int tiltX, int tiltY) {
        return message(PEN, 11).put((byte) flags).putShort((short) x).putShort((short) y)
                .putShort((short) pressure).putShort(clampShort(tiltX)).putShort(clampShort(tiltY))
                .array();
    }

    static short clampShort(int v) {
        return (short) Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, v));
    }
}
