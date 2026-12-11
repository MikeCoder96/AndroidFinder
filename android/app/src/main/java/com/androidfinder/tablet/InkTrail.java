package com.androidfinder.tablet;

/**
 * The recent pen samples of the ink preview: a fixed-capacity ring of points (x, y, pressure,
 * uptime ms, stroke start), oldest first. Pure data, no Android types; not thread-safe
 * ({@link InkLayer} guards it).
 *
 * <p>A segment joins point i-1 to point i of the same stroke and is as old as point i (its newer
 * end). Each segment fades from full opacity while younger than {@link #FULL_MS} to nothing at
 * {@link #INK_MS}: about when the Mac's real stroke has arrived in the video.
 */
final class InkTrail {
    /** Segments older than this are gone. */
    static final long INK_MS = 90;
    /** Segments younger than this are fully opaque. */
    static final long FULL_MS = 50;
    /** Line width at zero / full pressure, in dp. */
    static final float MIN_WIDTH_DP = 0.75f, MAX_WIDTH_DP = 2f;

    private final float[] xs, ys, ps;
    private final long[] ts;
    private final boolean[] starts;
    private int head, count; // head = index of the oldest point

    InkTrail(int capacity) {
        xs = new float[capacity];
        ys = new float[capacity];
        ps = new float[capacity];
        ts = new long[capacity];
        starts = new boolean[capacity];
    }

    /** Opacity (0…1) of a segment this old. */
    static float fade(long ageMs) {
        if (ageMs <= FULL_MS) return 1f;
        if (ageMs >= INK_MS) return 0f;
        return (INK_MS - ageMs) / (float) (INK_MS - FULL_MS);
    }

    /** Line width in pixels for a pressure (0…1, clamped) at this display density. */
    static float width(float pressure, float density) {
        float p = Math.max(0f, Math.min(1f, pressure));
        return density * (MIN_WIDTH_DP + (MAX_WIDTH_DP - MIN_WIDTH_DP) * p);
    }

    int size() {
        return count;
    }

    float x(int i) {
        return xs[slot(i)];
    }

    float y(int i) {
        return ys[slot(i)];
    }

    float pressure(int i) {
        return ps[slot(i)];
    }

    long time(int i) {
        return ts[slot(i)];
    }

    /** Point i begins a stroke (no segment joins it to point i-1). */
    boolean startsStroke(int i) {
        return i == 0 || starts[slot(i)];
    }

    /** Appends a sample; when full, the oldest one is overwritten. */
    void add(float x, float y, float pressure, long uptimeMs, boolean strokeStart) {
        int s;
        if (count == xs.length) {
            s = head;
            head = (head + 1) % xs.length;
        } else {
            s = slot(count);
            count++;
        }
        xs[s] = x;
        ys[s] = y;
        ps[s] = pressure;
        ts[s] = uptimeMs;
        starts[s] = strokeStart;
    }

    /**
     * Drops the points no visible segment needs: an expired point goes unless the next point of
     * its stroke is still young (it is the older end of a fading segment). Returns the size left.
     */
    int prune(long nowMs) {
        while (count > 0 && nowMs - ts[head] >= INK_MS
                && (count == 1 || startsStroke(1) || nowMs - time(1) >= INK_MS)) {
            head = (head + 1) % xs.length;
            count--;
        }
        return count;
    }

    void clear() {
        head = 0;
        count = 0;
    }

    /** Replaces this trail's points with a copy of another's (same capacity). */
    void copyFrom(InkTrail o) {
        int first = Math.min(o.count, o.xs.length - o.head);
        System.arraycopy(o.xs, o.head, xs, 0, first);
        System.arraycopy(o.ys, o.head, ys, 0, first);
        System.arraycopy(o.ps, o.head, ps, 0, first);
        System.arraycopy(o.ts, o.head, ts, 0, first);
        System.arraycopy(o.starts, o.head, starts, 0, first);
        int rest = o.count - first;
        System.arraycopy(o.xs, 0, xs, first, rest);
        System.arraycopy(o.ys, 0, ys, first, rest);
        System.arraycopy(o.ps, 0, ps, first, rest);
        System.arraycopy(o.ts, 0, ts, first, rest);
        System.arraycopy(o.starts, 0, starts, first, rest);
        head = 0;
        count = o.count;
    }

    private int slot(int i) {
        return (head + i) % xs.length;
    }
}
