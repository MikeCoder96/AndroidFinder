package com.androidfinder.tablet;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeSet;

/**
 * Pure (Android-free, unit-tested) rules for what can be offered: the resolution ladder, the
 * refresh-rate list, the Mac host's limits and per-codec/decoder availability of a combination.
 */
final class Limits {
    private Limits() {}

    // What the Mac host can create and encode (it clamps to these; TabletConfig.sanitised() in mac/Sources/StreamHost.swift).
    static final int HOST_MIN_W = 640, HOST_MAX_W = 3840;
    static final int HOST_MIN_H = 400, HOST_MAX_H = 2400;
    static final int HOST_MIN_FPS = 24, HOST_MAX_FPS = 120;
    /** H.264 level 5.2 MaxMBPS; above it the host forces 60 fps. */
    static final long H264_MAX_MACROBLOCKS_PER_SECOND = 2_073_600L;
    /** A software decoder must be estimated at ≥ 110 % of the stream rate. */
    static final double SOFTWARE_HEADROOM = 1.1;
    /** The refresh segmented control shows at most this many buttons. */
    static final int MAX_REFRESH_OPTIONS = 5;

    static final class Rung {
        final int width, height;
        final String note;
        final boolean recommended;

        Rung(int width, int height, String note, boolean recommended) {
            this.width = width;
            this.height = height;
            this.note = note;
            this.recommended = recommended;
        }

        @Override
        public String toString() {
            return width + "x" + height;
        }
    }

    /**
     * Resolution ladder for a panel (either orientation; results are landscape), largest first:
     * native, ~0.865×, 0.75×, ~0.65× (Recommended), 0.5×. The "~" rungs snap the width to a
     * multiple of 64 and use the panel's standard aspect when within 1 % of one (2960×1848 →
     * 2560×1600, 1920×1200); the exact factors keep the panel aspect (2220×1386, 1480×924).
     * Anything larger than the Mac's 3840×2400 is replaced by the largest panel-aspect size that
     * fits (even dimensions); rungs below 640×400 are dropped; equal sizes are deduplicated.
     */
    static List<Rung> ladder(int panelW, int panelH) {
        int pw = Math.max(panelW, panelH), ph = Math.min(panelW, panelH);
        int capW = pw, capH = ph;
        boolean capped = pw > HOST_MAX_W || ph > HOST_MAX_H;
        if (capped) {
            double s = Math.min(HOST_MAX_W / (double) pw, HOST_MAX_H / (double) ph);
            capW = ((int) Math.floor(pw * s)) & ~1;
            capH = ((int) Math.floor(ph * s)) & ~1;
        }
        double aspect = pw / (double) ph;
        double snapped = aspect;
        for (double std : new double[]{16 / 10.0, 16 / 9.0, 4 / 3.0, 3 / 2.0}) {
            if (Math.abs(aspect - std) / std < 0.01) snapped = std;
        }
        List<Rung> raw = new ArrayList<>();
        raw.add(new Rung(capW, capH, capped ? "Largest the Mac can send · sharpest" : "Native · sharpest, heaviest", false));
        int w = Math.round(pw * 0.865f / 64f) * 64;
        raw.add(new Rung(w, even(w / snapped), "Very sharp", false));
        raw.add(new Rung(even(pw * 0.75), even(ph * 0.75), "Sharp", false));
        w = Math.round(pw * 0.65f / 64f) * 64;
        raw.add(new Rung(w, even(w / snapped), "Recommended", true));
        raw.add(new Rung(even(pw * 0.5), even(ph * 0.5), "Lightest", false));

        List<Rung> out = new ArrayList<>();
        for (Rung r : raw) {
            Rung c = r.width > capW || r.height > capH ? new Rung(capW, capH, raw.get(0).note, r.recommended) : r;
            if (c.width < HOST_MIN_W || c.height < HOST_MIN_H) continue;
            boolean dup = false;
            for (Rung o : out) dup |= o.width == c.width && o.height == c.height;
            if (!dup) out.add(c);
        }
        return out;
    }

    static int even(double v) {
        return (int) Math.round(v / 2) * 2;
    }

    /** Distinct panel rates; a panel running at R Hz also presents R/2 natively (kept heuristic). */
    static int[] panelRates(Iterable<Integer> modeRates) {
        TreeSet<Integer> rates = new TreeSet<>();
        for (int r : modeRates) if (r > 0) rates.add(r);
        if (!rates.isEmpty() && rates.last() / 2 >= 48) rates.add(rates.last() / 2);
        int[] out = new int[rates.size()];
        int i = 0;
        for (int r : rates) out[i++] = r;
        return out;
    }

    /**
     * Refresh options (ascending) for the given panel rates. Rule: a rate is offered if it is
     * within the host's 24…120 and either 30 (always), or a native panel rate, or one of the
     * common rates 48/50/60/72/90/100/120 that divides a panel rate evenly (within 1 Hz, so the
     * panel shows every frame for the same number of refreshes). At most
     * {@link #MAX_REFRESH_OPTIONS}: derived (non-native) rates other than 30/60 go first.
     * Examples: 60/120 → 30, 60, 120; 60/90 → 30, 60, 90; 144 → 30, 48, 72.
     */
    static int[] refreshOptions(int[] panelRates) {
        TreeSet<Integer> natives = new TreeSet<>();
        for (int r : panelRates) natives.add(r);
        TreeSet<Integer> candidates = new TreeSet<>(natives);
        for (int c : new int[]{30, 48, 50, 60, 72, 90, 100, 120}) candidates.add(c);
        List<Integer> options = new ArrayList<>();
        for (int c : candidates) {
            if (c < HOST_MIN_FPS || c > HOST_MAX_FPS) continue;
            if (c == 30 || natives.contains(c) || dividesSomeRate(c, natives)) options.add(c);
        }
        // Too many: drop derived rates (not native, not 30/60), lowest first.
        for (int i = 0; i < options.size() && options.size() > MAX_REFRESH_OPTIONS; ) {
            int c = options.get(i);
            if (c != 30 && c != 60 && !natives.contains(c)) options.remove(i); else i++;
        }
        // Still too many: drop the lowest natives other than 30/60 and the highest option.
        for (int i = 0; i < options.size() - 1 && options.size() > MAX_REFRESH_OPTIONS; ) {
            int c = options.get(i);
            if (c != 30 && c != 60) options.remove(i); else i++;
        }
        int[] out = new int[options.size()];
        for (int i = 0; i < out.length; i++) out[i] = options.get(i);
        return out;
    }

    private static boolean dividesSomeRate(int c, Iterable<Integer> rates) {
        for (int r : rates) {
            if (r < c - 1) continue;
            int rem = r % c;
            if (rem <= 1 || c - rem <= 1) return true;
        }
        return false;
    }

    static long h264MacroblocksPerSecond(int w, int h, int fps) {
        return (long) ((w + 15) / 16) * ((h + 15) / 16) * fps;
    }

    /** What the Mac host will actually stream at these settings (it clamps otherwise). */
    static boolean hostSupports(String codec, int w, int h, int fps) {
        if (w < HOST_MIN_W || w > HOST_MAX_W || h < HOST_MIN_H || h > HOST_MAX_H) return false;
        if (fps < HOST_MIN_FPS || fps > HOST_MAX_FPS) return false;
        return !Codecs.H264.equals(codec) || h264MacroblocksPerSecond(w, h, fps) <= H264_MAX_MACROBLOCKS_PER_SECOND;
    }

    /**
     * An objection to a combination. A hard limit (decoder capabilities, Mac host, H.264 level)
     * blocks it; a software-speed estimate only warns — the combination stays selectable.
     */
    static final class Verdict {
        final String reason;
        /** True for the software-speed estimate: offered, with "may stutter". */
        final boolean warningOnly;

        Verdict(String reason, boolean warningOnly) {
            this.reason = reason;
            this.warningOnly = warningOnly;
        }

        static boolean blocks(Verdict v) {
            return v != null && !v.warningOnly;
        }
    }

    /** Decoder facts for {@link #evaluate}. */
    static final class Decoder {
        final boolean hardware;
        /** VideoCapabilities.areSizeAndRateSupported result; null if unknown. */
        final Boolean capsSupported;
        /** Probe throughput at the clip size (0 = not measured yet). */
        final double probeFps;
        final long clipPixels;

        Decoder(boolean hardware, Boolean capsSupported, double probeFps, long clipPixels) {
            this.hardware = hardware;
            this.capsSupported = capsSupported;
            this.probeFps = probeFps;
            this.clipPixels = clipPixels;
        }
    }

    /**
     * Objections to (codec, w, h, fps), null if none. Hard limits: the Mac host, H.264 level 5.2,
     * and for hardware decoders their VideoCapabilities. Software decoders are judged by speed
     * instead (their advertised limits are not real: c2 dav1d claims 2048² yet decodes
     * 2960×1848): if the estimated fps = probe fps × clip pixels / combo pixels is below
     * fps × 1.1 the result is a warning only — unless a capability check measured the
     * combination ({@code measuredSmooth} suppresses it; a measured failure is shown by the UI).
     */
    static Verdict evaluate(String codec, int w, int h, int fps, Decoder d, boolean measuredSmooth) {
        if (w < HOST_MIN_W || w > HOST_MAX_W || h < HOST_MIN_H || h > HOST_MAX_H
                || fps < HOST_MIN_FPS || fps > HOST_MAX_FPS) {
            return new Verdict("the Mac can't stream this", false);
        }
        if (Codecs.H264.equals(codec) && h264MacroblocksPerSecond(w, h, fps) > H264_MAX_MACROBLOCKS_PER_SECOND) {
            return new Verdict("beyond H.264 level 5.2", false);
        }
        if (d == null) return new Verdict("no " + Codecs.name(codec) + " decoder", false);
        if (d.hardware) {
            if (Boolean.FALSE.equals(d.capsSupported)) return new Verdict("beyond the hardware decoder's limits", false);
            return null;
        }
        if (measuredSmooth || d.probeFps <= 0 || d.clipPixels <= 0) return null;
        double estimate = d.probeFps * d.clipPixels / ((double) w * h);
        if (estimate < fps * SOFTWARE_HEADROOM) {
            return new Verdict(String.format(Locale.US, "software %s ≈%.0f fps estimated",
                    Codecs.name(codec), estimate), true);
        }
        return null;
    }

    interface Allowed {
        boolean test(int w, int h, int fps);
    }

    /**
     * Keep (w, h, fps) if allowed; otherwise the highest allowed resolution at the current refresh,
     * otherwise the highest allowed refresh at the current resolution, otherwise the best allowed
     * combination overall (highest refresh, then largest size). Null if nothing is allowed.
     * {@code ladder} is largest first, {@code fpsOptions} ascending.
     */
    static int[] chooseValid(List<Rung> ladder, int[] fpsOptions, int w, int h, int fps, Allowed allowed) {
        if (allowed.test(w, h, fps)) return new int[]{w, h, fps};
        for (Rung r : ladder) if (allowed.test(r.width, r.height, fps)) return new int[]{r.width, r.height, fps};
        for (int i = fpsOptions.length - 1; i >= 0; i--) {
            if (allowed.test(w, h, fpsOptions[i])) return new int[]{w, h, fpsOptions[i]};
        }
        for (int i = fpsOptions.length - 1; i >= 0; i--) {
            for (Rung r : ladder) if (allowed.test(r.width, r.height, fpsOptions[i])) return new int[]{r.width, r.height, fpsOptions[i]};
        }
        return null;
    }

    /**
     * First-launch codec: the first of AV1-hardware, HEVC-hardware, H.264-hardware, AV1-software
     * that is usable; otherwise any usable codec; otherwise AV1. {@code status}: codec id →
     * "hardware" | "software" | "unusable" (missing = unusable).
     */
    static String defaultCodec(Map<String, String> status) {
        String[][] order = {{Codecs.AV1, "hardware"}, {Codecs.HEVC, "hardware"},
                {Codecs.H264, "hardware"}, {Codecs.AV1, "software"}};
        for (String[] o : order) if (o[1].equals(status.get(o[0]))) return o[0];
        for (String id : Codecs.IDS) {
            String s = status.get(id);
            if (s != null && !"unusable".equals(s)) return id;
        }
        return Codecs.AV1;
    }

    /** First-launch size: native (largest rung) for hardware decoding, else the Recommended rung. */
    static Rung defaultRung(List<Rung> ladder, boolean hardware) {
        if (hardware) return ladder.get(0);
        for (Rung r : ladder) if (r.recommended) return r;
        return ladder.get(ladder.size() / 2);
    }

    /** First-launch refresh: 60 if offered, else the highest option ≤ 60, else the lowest. */
    static int defaultFps(int[] fpsOptions) {
        int best = -1;
        for (int f : fpsOptions) if (f <= 60 && f > best) best = f;
        return best > 0 ? best : fpsOptions[0];
    }
}
