package com.androidfinder.tablet;

import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Live capability check: streams each resolution × refresh combination with the host's
 * synthetic full-motion "benchmark" source and measures what this tablet + Mac sustain.
 * Driven on the UI thread; the record* methods are called from the socket / codec threads.
 */
final class Benchmark {
    static final long START_TIMEOUT_MS = 10_000;
    /** Discarded after each STREAM_START: covers Mac encoder creation and decoder re-configuration. */
    static final long WARMUP_MS = 2_000;
    static final long MEASURE_MS = 3_000;

    static final String CAUSE_NONE = "";
    static final String CAUSE_TABLET = "tablet";
    static final String CAUSE_MAC = "mac";
    static final String CAUSE_NO_STREAM = "nostream";

    interface Host {
        /** Send CONFIG; false if there is no connection. */
        boolean sendConfig(JSONObject config);
        void onBenchmarkProgress(int index, int total, Combo combo, String phase);
        void onBenchmarkFinished(List<Result> results, boolean cancelled);
    }

    static final class Combo {
        final int width, height, fps;

        Combo(int width, int height, int fps) {
            this.width = width;
            this.height = height;
            this.fps = fps;
        }

        String key() {
            return width + "x" + height + "@" + fps;
        }

        @Override
        public String toString() {
            return width + " × " + height + " @ " + fps + " Hz";
        }
    }

    static final class Result {
        final Combo combo;
        int streamWidth, streamHeight, streamFps;
        /** decodeP50/P95: decoder service time per frame; latencyP95: FRAME_DONE queued→shown. */
        double renderedFps, receivedFps, decodeP50, decodeP95, latencyP95;
        double hostSentFps = -1, hostEncodeP95 = -1, mbps = -1;
        boolean pass;
        String cause = CAUSE_NONE;

        Result(Combo combo) {
            this.combo = combo;
        }

        String verdict() {
            if (pass) return "smooth";
            switch (cause) {
                case CAUSE_MAC: return "may stutter — Mac encoder";
                case CAUSE_NO_STREAM: return "no stream from the Mac";
                default: return "may stutter — tablet decoder";
            }
        }

        JSONObject toJson() throws JSONException {
            return new JSONObject().put("w", combo.width).put("h", combo.height).put("fps", combo.fps)
                    .put("rendered", round1(renderedFps)).put("received", round1(receivedFps))
                    .put("p50", round1(decodeP50)).put("p95", round1(decodeP95))
                    .put("latP95", round1(latencyP95))
                    .put("hostSent", round1(hostSentFps)).put("hostEncP95", round1(hostEncodeP95))
                    .put("mbps", round1(mbps)).put("pass", pass).put("cause", cause);
        }

        static Result fromJson(JSONObject j) {
            Result r = new Result(new Combo(j.optInt("w"), j.optInt("h"), j.optInt("fps")));
            r.renderedFps = j.optDouble("rendered");
            r.receivedFps = j.optDouble("received");
            r.decodeP50 = j.optDouble("p50");
            r.decodeP95 = j.optDouble("p95");
            r.latencyP95 = j.optDouble("latP95", 0);
            r.hostSentFps = j.optDouble("hostSent", -1);
            r.hostEncodeP95 = j.optDouble("hostEncP95", -1);
            r.mbps = j.optDouble("mbps", -1);
            r.pass = j.optBoolean("pass");
            r.cause = j.optString("cause", CAUSE_NONE);
            return r;
        }

        private static double round1(double v) {
            return Math.round(v * 10) / 10.0;
        }
    }

    private enum Phase { IDLE, WAIT_START, WARMUP, MEASURE }

    private final Host host;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final List<Combo> combos;
    private final JSONObject restoreConfig;
    private final List<Result> results = new ArrayList<>();
    private int index = -1;
    private Phase phase = Phase.IDLE;
    private long measureStartMs;

    // Collected from other threads, guarded by lock.
    private final Object lock = new Object();
    private boolean collecting;
    private int framesRendered, framesReceived;
    private int[] serviceMicros = new int[1024];
    private int serviceCount;
    private int[] latencyMicros = new int[1024];
    private int latencyCount;
    private final List<JSONObject> hostStats = new ArrayList<>();

    Benchmark(Host host, List<Combo> combos, JSONObject restoreConfig) {
        this.host = host;
        this.combos = combos;
        this.restoreConfig = restoreConfig;
    }

    /**
     * Resolutions from the settings list × every refresh option ≥ 60, skipping combinations the
     * codec/host cannot do at all. Software-speed estimates are not a reason to skip: this check
     * is what can prove them wrong.
     */
    static List<Combo> candidates(Settings s) {
        List<Combo> list = new ArrayList<>();
        for (Limits.Rung r : s.resolutions) {
            for (int fps : s.fpsOptions) {
                if (fps < 60) continue;
                Limits.Verdict v = s.availability(r.width, r.height, fps);
                if (Limits.Verdict.blocks(v)) continue;
                list.add(new Combo(r.width, r.height, fps));
            }
        }
        return list;
    }

    boolean isRunning() {
        return phase != Phase.IDLE;
    }

    void start() {
        next();
    }

    void cancel() {
        if (!isRunning()) return;
        finish(true);
    }

    // ------------------------------------------------------------------ inputs (any thread)

    void recordStreamStart(int w, int h, int fps) {
        ui.post(() -> {
            if (phase != Phase.WAIT_START) return;
            Result r = new Result(combos.get(index));
            r.streamWidth = w;
            r.streamHeight = h;
            r.streamFps = fps;
            results.add(r);
            phase = Phase.WARMUP;
            ui.removeCallbacks(timeout);
            host.onBenchmarkProgress(index, combos.size(), combos.get(index), "warming up");
            ui.postDelayed(this::beginMeasure, WARMUP_MS);
        });
    }

    void recordVideo() {
        synchronized (lock) {
            if (collecting) framesReceived++;
        }
    }

    void recordFrameDone(int micros) {
        synchronized (lock) {
            if (!collecting || micros <= 0) return;
            framesRendered++;
            if (latencyCount == latencyMicros.length) latencyMicros = Arrays.copyOf(latencyMicros, latencyCount * 2);
            latencyMicros[latencyCount++] = micros;
        }
    }

    void recordDecodeService(int micros) {
        synchronized (lock) {
            if (!collecting) return;
            if (serviceCount == serviceMicros.length) serviceMicros = Arrays.copyOf(serviceMicros, serviceCount * 2);
            serviceMicros[serviceCount++] = micros;
        }
    }

    void recordHostStats(JSONObject json) {
        synchronized (lock) {
            if (collecting) hostStats.add(json);
        }
    }

    // ------------------------------------------------------------------ state machine (UI thread)

    private final Runnable timeout = () -> {
        if (phase != Phase.WAIT_START) return;
        Result r = new Result(Benchmark.this.combos.get(index));
        r.cause = CAUSE_NO_STREAM;
        results.add(r);
        next();
    };

    private void next() {
        index++;
        if (index >= combos.size()) {
            finish(false);
            return;
        }
        Combo c = combos.get(index);
        JSONObject cfg = new JSONObject();
        try {
            for (java.util.Iterator<String> it = restoreConfig.keys(); it.hasNext(); ) {
                String k = it.next();
                cfg.put(k, restoreConfig.get(k));
            }
            cfg.put("width", c.width).put("height", c.height).put("fps", c.fps).put("benchmark", true);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        phase = Phase.WAIT_START;
        if (!host.sendConfig(cfg)) {
            finish(true);
            return;
        }
        host.onBenchmarkProgress(index, combos.size(), c, "starting stream");
        ui.postDelayed(timeout, START_TIMEOUT_MS);
    }

    private void beginMeasure() {
        if (phase != Phase.WARMUP) return;
        synchronized (lock) {
            collecting = true;
            framesRendered = framesReceived = serviceCount = latencyCount = 0;
            hostStats.clear();
        }
        measureStartMs = SystemClock.elapsedRealtime();
        phase = Phase.MEASURE;
        host.onBenchmarkProgress(index, combos.size(), combos.get(index), "measuring");
        ui.postDelayed(this::endMeasure, MEASURE_MS);
    }

    private void endMeasure() {
        if (phase != Phase.MEASURE) return;
        double seconds = (SystemClock.elapsedRealtime() - measureStartMs) / 1000.0;
        Result r = results.get(results.size() - 1);
        int[] service, latency;
        List<JSONObject> stats;
        synchronized (lock) {
            collecting = false;
            r.renderedFps = framesRendered / seconds;
            r.receivedFps = framesReceived / seconds;
            service = Arrays.copyOf(serviceMicros, serviceCount);
            latency = Arrays.copyOf(latencyMicros, latencyCount);
            stats = new ArrayList<>(hostStats);
        }
        Arrays.sort(service);
        Arrays.sort(latency);
        r.decodeP50 = percentile(service, 0.50) / 1000.0;
        r.decodeP95 = percentile(service, 0.95) / 1000.0;
        r.latencyP95 = percentile(latency, 0.95) / 1000.0;
        if (!stats.isEmpty()) {
            double sent = 0, enc = 0, mbps = 0;
            for (JSONObject s : stats) {
                sent += s.optDouble("sentFps", 0);
                enc = Math.max(enc, s.optDouble("encodeP95Ms", 0));
                mbps += s.optDouble("mbps", 0);
            }
            r.hostSentFps = sent / stats.size();
            r.hostEncodeP95 = enc;
            r.mbps = mbps / stats.size();
        }
        classify(r);
        next();
    }

    /** Shown-on-screen latency (queued -> rendered) above this feels laggy regardless of frame rate. */
    static final double MAX_SMOOTH_LATENCY_P95_MS = 25.0;

    /**
     * PASS: the tablet showed ≥ 95 % of the target frames and its p95 latency stays within
     * {@link #MAX_SMOOTH_LATENCY_P95_MS}. Throughput is judged by frames shown, not by per-frame
     * decode time: dav1d pipelines tiles across cores, so at 120 Hz it sustains ~117 fps while one
     * frame still takes ~12 ms (measured on the SM-X900 against the real Mac host).
     * Otherwise blame: Mac encoder when its encode p95 exceeds the frame budget; tablet when it shows
     * fewer frames than it received, decodes over budget or is over the latency bound; Mac when it
     * simply sent too few frames.
     */
    static void classify(Result r) {
        int fps = r.combo.fps;
        double budgetMs = 1000.0 / fps;
        r.pass = r.renderedFps >= 0.95 * fps && r.latencyP95 <= MAX_SMOOTH_LATENCY_P95_MS;
        if (r.pass) {
            r.cause = CAUSE_NONE;
        } else if (r.hostEncodeP95 > budgetMs) {
            r.cause = CAUSE_MAC;
        } else if (r.renderedFps < 0.95 * r.receivedFps || r.decodeP95 >= budgetMs
                || r.latencyP95 > MAX_SMOOTH_LATENCY_P95_MS) {
            r.cause = CAUSE_TABLET;
        } else if (r.hostSentFps >= 0 && r.hostSentFps < 0.95 * fps) {
            r.cause = CAUSE_MAC;
        } else {
            r.cause = CAUSE_TABLET;
        }
    }

    private static double percentile(int[] sorted, double q) {
        if (sorted.length == 0) return 0;
        return sorted[Math.min(sorted.length - 1, (int) (q * sorted.length))];
    }

    private void finish(boolean cancelled) {
        phase = Phase.IDLE;
        ui.removeCallbacksAndMessages(null);
        synchronized (lock) {
            collecting = false;
        }
        try {
            JSONObject restore = new JSONObject(restoreConfig.toString()).put("benchmark", false);
            host.sendConfig(restore);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        host.onBenchmarkFinished(new ArrayList<>(results), cancelled);
    }

    /** Best passing combination: most pixels × fps. Null if nothing passed. */
    static Result recommend(List<Result> results) {
        Result best = null;
        for (Result r : results) {
            if (!r.pass) continue;
            long score = (long) r.combo.width * r.combo.height * r.combo.fps;
            if (best == null || score > (long) best.combo.width * best.combo.height * best.combo.fps) best = r;
        }
        return best;
    }

    /**
     * When nothing passed: among combinations that still showed ≥ 95 % of their frames, the one
     * whose decode p95 overshoots its frame budget the least. Null if none kept up at all.
     */
    static Result closest(List<Result> results) {
        Result best = null;
        double bestRatio = Double.MAX_VALUE;
        for (Result r : results) {
            if (r.renderedFps < 0.95 * r.combo.fps) continue;
            double ratio = r.decodeP95 * r.combo.fps / 1000.0;
            if (ratio < bestRatio) {
                bestRatio = ratio;
                best = r;
            }
        }
        return best;
    }

    static String toJson(List<Result> results) {
        JSONArray a = new JSONArray();
        try {
            for (Result r : results) a.put(r.toJson());
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        return a.toString();
    }

    static List<Result> fromJson(String json) {
        List<Result> list = new ArrayList<>();
        if (json == null) return list;
        try {
            JSONArray a = new JSONArray(json);
            for (int i = 0; i < a.length(); i++) list.add(Result.fromJson(a.getJSONObject(i)));
        } catch (JSONException ignored) {
        }
        return list;
    }
}
