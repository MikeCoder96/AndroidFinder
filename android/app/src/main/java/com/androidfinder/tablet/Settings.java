package com.androidfinder.tablet;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.view.Display;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/** Panel facts, decoder facts and persisted stream settings. UI thread only. */
final class Settings {
    static final String[] QUALITY_IDS = {"balanced", "high", "max"};
    static final String[] QUALITY_LABELS = {"Balanced", "High", "Maximum"};

    // Panel (landscape).
    final int panelWidth, panelHeight;
    final int[] panelRefresh;          // native refresh rates, ascending, e.g. {60, 120}
    final List<Limits.Rung> resolutions;
    final int[] fpsOptions;            // Limits.refreshOptions(panelRefresh)

    // Decoders: codec id → decoder in use (usable codecs only) and the probe that classified them.
    Map<String, VideoDecoder.Choice> decoders = new LinkedHashMap<>();
    DecoderProbe.Report probe;         // null until measured (or loaded from the cache)

    // Persisted.
    private final SharedPreferences prefs;
    int width, height, fps;
    String quality;
    String codec;
    boolean showStats;
    boolean gpuSharpen;
    /** Play the Mac's sound on the tablet (HELLO/CONFIG "audio"). */
    boolean sound;
    /** Draw the S Pen stroke on the tablet until the Mac's arrives (InkLayer). */
    boolean inkPreview;
    /** "Dim when the Mac is idle" after this many minutes; 0 = off (IdleDim.MINUTES). */
    int dimMinutes;
    /** The user (or a stored setting) picked the codec / size+refresh; never auto-change them. */
    boolean codecSaved, sizeSaved;
    /** "Connect over": LinkPolicy.AUTO / USB / WIFI. */
    String link;

    // Last capability check for the selected codec (persisted per codec).
    List<Benchmark.Result> benchResults = new ArrayList<>();
    String benchHost;
    long benchTimeMs;

    Settings(Activity activity) {
        Display display = activity.getDisplay();
        int pw = 0, ph = 0;
        for (Display.Mode m : display.getSupportedModes()) {
            if ((long) m.getPhysicalWidth() * m.getPhysicalHeight() > (long) pw * ph) {
                pw = m.getPhysicalWidth();
                ph = m.getPhysicalHeight();
            }
        }
        panelWidth = Math.max(pw, ph);
        panelHeight = Math.min(pw, ph);
        List<Integer> modeRates = new ArrayList<>();
        for (Display.Mode m : display.getSupportedModes()) {
            if (Math.max(m.getPhysicalWidth(), m.getPhysicalHeight()) != panelWidth) continue;
            modeRates.add(Math.round(m.getRefreshRate()));
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                for (float alt : m.getAlternativeRefreshRates()) modeRates.add(Math.round(alt));
            }
        }
        // Apps may only see the highest mode (Android 16 on the Tab S8 Ultra reports just 120 Hz,
        // with empty alternatives): Limits.panelRates adds R/2.
        panelRefresh = Limits.panelRates(modeRates);
        fpsOptions = Limits.refreshOptions(panelRefresh);
        resolutions = Limits.ladder(panelWidth, panelHeight);

        prefs = activity.getSharedPreferences("settings", Context.MODE_PRIVATE);
        codecSaved = prefs.contains("codec");
        sizeSaved = prefs.contains("width");
        width = prefs.getInt("width", 0);
        height = prefs.getInt("height", 0);
        fps = prefs.getInt("fps", 0);
        quality = prefs.getString("quality", "high");
        if (indexOfQuality(quality) < 0) quality = "high";
        showStats = prefs.getBoolean("stats", false);
        gpuSharpen = prefs.getBoolean("gpuSharpen", false);
        sound = prefs.getBoolean("sound", false);
        inkPreview = prefs.getBoolean("inkPreview", true);
        codec = prefs.getString("codec", Codecs.AV1);
        dimMinutes = prefs.getInt("dimMinutes", IdleDim.DEFAULT_MINUTES);
        if (!IdleDim.isOption(dimMinutes)) dimMinutes = IdleDim.DEFAULT_MINUTES;
        link = prefs.getString("link", LinkPolicy.AUTO);
        if (!LinkPolicy.isMode(link)) link = LinkPolicy.AUTO;
    }

    /**
     * New decoder facts (flag-based at startup, measured once the probe is done). Applies the
     * first-launch defaults while nothing was chosen yet and keeps the selection valid.
     * Returns a message if a saved selection had to move, else null.
     */
    String setDecoders(Map<String, VideoDecoder.Choice> map, DecoderProbe.Report report) {
        decoders = map;
        probe = report;
        if (!codecSaved || !decoders.containsKey(codec)) {
            Map<String, String> status = new LinkedHashMap<>();
            for (VideoDecoder.Choice c : decoders.values()) {
                status.put(c.codec, c.hardware ? DecoderProbe.HARDWARE : DecoderProbe.SOFTWARE);
            }
            codec = Limits.defaultCodec(status);
        }
        loadBenchmark();
        if (!sizeSaved) {
            applyDefaultSize();
        } else {
            if (indexOfResolution(width, height) < 0) {
                Limits.Rung r = Limits.defaultRung(resolutions, false);
                width = r.width;
                height = r.height;
            }
            if (indexOfFps(fps) < 0) fps = Limits.defaultFps(fpsOptions);
        }
        String moved = ensureValidSelection();
        return sizeSaved ? moved : null; // automatic defaults move silently
    }

    /** First-launch size/refresh for the selected codec: native@60 on hardware, else Recommended. */
    private void applyDefaultSize() {
        VideoDecoder.Choice d = decoders.get(codec);
        Limits.Rung r = Limits.defaultRung(resolutions, d != null && d.hardware);
        width = r.width;
        height = r.height;
        fps = Limits.defaultFps(fpsOptions);
    }

    /**
     * The user picked a codec. Size/refresh follow the new codec's default while never chosen;
     * a chosen one that the codec cannot do moves (message for a snackbar, else null).
     */
    String selectCodec(String id) {
        codec = id;
        codecSaved = true;
        loadBenchmark();
        if (!sizeSaved) applyDefaultSize();
        String moved = ensureValidSelection();
        save();
        return moved;
    }

    /** "Chosen automatically: …" while the codec was never picked by the user. */
    String autoCodecReason() {
        if (codecSaved) return null;
        VideoDecoder.Choice d = decoders.get(codec);
        if (d == null) return null;
        return "Chosen automatically: " + Codecs.name(codec) + " — "
                + (d.hardware ? "decoded by this tablet's hardware, the most efficient choice"
                : "no hardware decoder is usable here, so the best software decoder")
                + (probe == null ? " (checking decoders…)" : "");
    }

    /** Objection to (w, h, fps) for the selected codec (hard limit or speed warning), or null. */
    Limits.Verdict availability(int w, int h, int f) {
        VideoDecoder.Choice d = decoders.get(codec);
        Limits.Decoder facts = null;
        if (d != null) {
            DecoderProbe.Result pr = probe == null ? null : probe.results.get(codec);
            // Provisional speeds (measured while a stream competed for the CPU) don't drive warnings.
            double probeFps = pr != null && pr.name.equals(d.name) && !probe.provisional ? pr.fps : 0;
            long clipPixels = pr == null ? 0 : (long) pr.clipWidth * pr.clipHeight;
            facts = new Limits.Decoder(d.hardware, d.supports(w, h, f), probeFps, clipPixels);
        }
        Benchmark.Result measured = benchResult(w, h, f);
        return Limits.evaluate(codec, w, h, f, facts, measured != null && measured.pass);
    }

    /**
     * Move a (codec, size, refresh) that hits a hard limit to the closest one that does not
     * (Limits.chooseValid); speed warnings never move anything. Returns a user-facing message
     * when it moved, else null.
     */
    String ensureValidSelection() {
        int[] v = Limits.chooseValid(resolutions, fpsOptions, width, height, fps,
                (w, h, f) -> !Limits.Verdict.blocks(availability(w, h, f)));
        if (v == null || (v[0] == width && v[1] == height && v[2] == fps)) return null;
        Limits.Verdict why = availability(width, height, fps);
        String msg = String.format(Locale.US, "%d × %d at %d Hz is %s — switched to %d × %d at %d Hz",
                width, height, fps, why == null ? "not available with " + Codecs.name(codec) : why.reason,
                v[0], v[1], v[2]);
        width = v[0];
        height = v[1];
        fps = v[2];
        if (sizeSaved) save();
        return msg;
    }

    /** AV1 keeps the original key names, other codecs get a suffix. */
    private static String benchKey(String base, String codecId) {
        return Codecs.AV1.equals(codecId) ? base : base + "_" + codecId;
    }

    /** Reload the capability-check results of the selected codec (after a codec change). */
    void loadBenchmark() {
        benchResults = Benchmark.fromJson(prefs.getString(benchKey("benchResults", codec), null));
        benchHost = prefs.getString(benchKey("benchHost", codec), null);
        benchTimeMs = prefs.getLong(benchKey("benchTime", codec), 0);
    }

    int indexOfResolution(int w, int h) {
        for (int i = 0; i < resolutions.size(); i++) {
            Limits.Rung r = resolutions.get(i);
            if (r.width == w && r.height == h) return i;
        }
        return -1;
    }

    int indexOfFps(int f) {
        for (int i = 0; i < fpsOptions.length; i++) if (fpsOptions[i] == f) return i;
        return -1;
    }

    static int indexOfQuality(String q) {
        for (int i = 0; i < QUALITY_IDS.length; i++) if (QUALITY_IDS[i].equals(q)) return i;
        return -1;
    }

    /** Persist; codec and size/refresh only once chosen (first-launch defaults stay automatic). */
    void save() {
        SharedPreferences.Editor e = prefs.edit()
                .putString("quality", quality)
                .putBoolean("stats", showStats)
                .putBoolean("gpuSharpen", gpuSharpen)
                .putBoolean("sound", sound)
                .putBoolean("inkPreview", inkPreview)
                .putInt("dimMinutes", dimMinutes)
                .putString("link", link);
        if (sizeSaved) e.putInt("width", width).putInt("height", height).putInt("fps", fps);
        if (codecSaved) e.putString("codec", codec);
        e.apply();
    }

    void saveBenchmark(List<Benchmark.Result> results, String host, String codecId) {
        prefs.edit()
                .putString(benchKey("benchResults", codecId), Benchmark.toJson(results))
                .putString(benchKey("benchHost", codecId), host)
                .putLong(benchKey("benchTime", codecId), System.currentTimeMillis())
                .apply();
        if (codecId.equals(codec)) loadBenchmark();
    }

    /** Capability-check verdict for a combination, or null if it was not measured. */
    String verdict(int w, int h, int f) {
        Benchmark.Result r = benchResult(w, h, f);
        if (r == null && f < 60 && 60 % f == 0) {
            // 30 fps needs half the work of 60: smooth wherever 60 was.
            Benchmark.Result r60 = benchResult(w, h, 60);
            if (r60 != null && r60.pass) return "smooth";
        }
        return r == null ? null : r.verdict();
    }

    private Benchmark.Result benchResult(int w, int h, int f) {
        for (Benchmark.Result r : benchResults) {
            if (r.combo.width == w && r.combo.height == h && r.combo.fps == f) return r;
        }
        return null;
    }
}
