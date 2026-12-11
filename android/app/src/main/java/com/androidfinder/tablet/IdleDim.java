package com.androidfinder.tablet;

/**
 * Dims the panel (the tablet's biggest power draw) while the Mac shows nothing new: no video
 * frame, no cursor movement on this tablet and no local input for the chosen number of minutes.
 */
final class IdleDim {
    /** Choices for "Dim when the Mac is idle", minutes; 0 = off. */
    static final int[] MINUTES = {0, 1, 2, 5, 10};
    static final int DEFAULT_MINUTES = 2;
    /** Window brightness while dimmed (0…1). */
    static final float DIM_BRIGHTNESS = 0.05f;
    /** How often the stream view re-evaluates; dimming may start up to this late. */
    static final long CHECK_INTERVAL_MS = 5_000;

    private IdleDim() {
    }

    /** True when the window should be dimmed at {@code nowMs} (same clock as {@code lastActivityMs}). */
    static boolean shouldDim(long nowMs, long lastActivityMs, int minutes) {
        return minutes > 0 && nowMs - lastActivityMs >= minutes * 60_000L;
    }

    static boolean isOption(int minutes) {
        for (int m : MINUTES) if (m == minutes) return true;
        return false;
    }

    static String label(int minutes) {
        return minutes == 0 ? "Off" : minutes + " min";
    }
}
