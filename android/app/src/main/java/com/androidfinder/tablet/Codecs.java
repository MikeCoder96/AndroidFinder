package com.androidfinder.tablet;

/** The three stream codecs: settings / HELLO ids, STREAM_START names, MIME types and labels. */
final class Codecs {
    private Codecs() {}

    static final String AV1 = "av1";
    static final String HEVC = "hevc";
    static final String H264 = "h264";
    static final String[] IDS = {AV1, HEVC, H264};

    static String mime(String id) {
        switch (id) {
            case HEVC: return "video/hevc";
            case H264: return "video/avc";
            default: return "video/av01";
        }
    }

    /** STREAM_START.codec ("av01" | "hvc1" | "avc1") → id; null if unknown. */
    static String fromStreamCodec(String streamCodec) {
        switch (streamCodec) {
            case "av01": return AV1;
            case "hvc1": return HEVC;
            case "avc1": return H264;
            default: return null;
        }
    }

    static String name(String id) {
        switch (id) {
            case HEVC: return "HEVC";
            case H264: return "H.264";
            default: return "AV1";
        }
    }

    /** Settings label; the decoder kind comes from the device. */
    static String label(String id, boolean hardware) {
        String decode = hardware ? "hardware decoding" : "decoded in software";
        switch (id) {
            case HEVC:
                return "HEVC (H.265) — " + decode + (hardware ? ", lowest battery use" : "");
            case H264:
                return "H.264 — " + decode + ", most compatible";
            default:
                return "AV1 — best compression, " + decode + (hardware ? "" : " (more battery)");
        }
    }
}
