package com.androidfinder.tablet;

import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.ImageFormat;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Startup check of which codecs this device really decodes, and how: for each codec the decoder
 * VideoDecoder would choose (and the next candidate if that fails) is created with the stream
 * path's format keys, rendered into an ImageReader, and fed a bundled 1920×1200 clip (1 keyframe
 * + 30 P-frames, assets/probe/*.sdpc, made by tools/make_probe_clips.py). It measures whether it
 * configures, whether every frame comes out, the latency of isolated frames (each fed alone, so a
 * decoder that waits for the next input fails) and the sustained throughput. Results are cached
 * per build fingerprint + app version + decoder names.
 */
final class DecoderProbe {
    private static final String TAG = "AndroidFinder.Probe";
    static final String HARDWARE = "hardware";
    static final String SOFTWARE = "software";
    static final String UNUSABLE = "unusable";

    private static final int ISOLATED_FRAMES = 3;          // frames 1..3, each fed alone
    private static final long ISOLATED_TIMEOUT_MS = 400;
    private static final long BURST_TIMEOUT_MS = 1500;
    private static final String PREFS_KEY = "decoderProbe";
    /** Bump when assets/probe changes so cached measurements of the old clips are discarded. */
    private static final int CLIP_SET_VERSION = 2; // 2: AV1 clip uses the Mac's SVT-AV1 settings

    static final class Result {
        String codec, name, status, note = "";
        boolean flagHardware;
        double fps, isolatedMs;
        int clipWidth, clipHeight, maxWidth, maxHeight;

        boolean usable() {
            return !UNUSABLE.equals(status);
        }

        JSONObject toJson() throws JSONException {
            return new JSONObject().put("codec", codec).put("name", name).put("status", status)
                    .put("note", note).put("flagHardware", flagHardware).put("fps", fps)
                    .put("isolatedMs", isolatedMs).put("clipW", clipWidth).put("clipH", clipHeight)
                    .put("maxW", maxWidth).put("maxH", maxHeight);
        }

        static Result fromJson(JSONObject j) {
            Result r = new Result();
            r.codec = j.optString("codec");
            r.name = j.optString("name");
            r.status = j.optString("status", UNUSABLE);
            r.note = j.optString("note");
            r.flagHardware = j.optBoolean("flagHardware");
            r.fps = j.optDouble("fps", 0);
            r.isolatedMs = j.optDouble("isolatedMs", 0);
            r.clipWidth = j.optInt("clipW");
            r.clipHeight = j.optInt("clipH");
            r.maxWidth = j.optInt("maxW");
            r.maxHeight = j.optInt("maxH");
            return r;
        }
    }

    static final class Report {
        /** Codec id → result, Codecs.IDS order; only codecs with at least one decoder. */
        final Map<String, Result> results = new LinkedHashMap<>();
        long elapsedMs;
        boolean cached;
        /**
         * A stream was active at some point during the run: the classification holds, but the
         * speed figures competed with real decoding, so they are provisional and not cached.
         */
        boolean provisional;

        Map<String, String> statuses() {
            Map<String, String> m = new LinkedHashMap<>();
            for (Result r : results.values()) m.put(r.codec, r.status);
            return m;
        }
    }

    interface Listener {
        void onProbeDone(Report report);
    }

    /** Lets the probe tell whether a stream overlapped it (any thread). */
    interface StreamWatch {
        /** Called just before the run; returns a marker for {@link #overlapped}. */
        long begin();
        /** Whether a stream was active at any point since {@code begin()} returned {@code marker}. */
        boolean overlapped(long marker);
    }

    private DecoderProbe() {}

    static String cacheKey(Map<String, List<VideoDecoder.Choice>> candidates) {
        StringBuilder sb = new StringBuilder(Build.FINGERPRINT).append('|').append(BuildConfig.VERSION_CODE)
                .append("|clips").append(CLIP_SET_VERSION);
        for (List<VideoDecoder.Choice> list : candidates.values()) {
            for (VideoDecoder.Choice c : list) sb.append('|').append(c.name);
        }
        return sb.toString();
    }

    /** The cached report for this key, or null. Cheap; call on any thread. */
    static Report loadCached(SharedPreferences prefs, String key) {
        String json = prefs.getString(PREFS_KEY, null);
        if (json == null) return null;
        try {
            JSONObject root = new JSONObject(json);
            if (!key.equals(root.optString("key"))) return null;
            Report r = new Report();
            r.cached = true;
            r.elapsedMs = root.optLong("elapsedMs");
            JSONObject results = root.getJSONObject("results");
            for (String id : Codecs.IDS) {
                JSONObject j = results.optJSONObject(id);
                if (j != null) r.results.put(id, Result.fromJson(j));
            }
            return r;
        } catch (JSONException e) {
            return null;
        }
    }

    private static void save(SharedPreferences prefs, String key, Report report) {
        try {
            JSONObject results = new JSONObject();
            for (Result r : report.results.values()) results.put(r.codec, r.toJson());
            prefs.edit().putString(PREFS_KEY, new JSONObject().put("key", key)
                    .put("elapsedMs", report.elapsedMs).put("results", results).toString()).apply();
        } catch (JSONException e) {
            Log.w(TAG, "cannot cache probe", e);
        }
    }

    /**
     * Probe on a background thread; the listener runs on the main thread. Only an idle run (no
     * stream overlapped it) is cached as this device's result.
     */
    static void runAsync(Context context, SharedPreferences prefs, String key,
                         Map<String, List<VideoDecoder.Choice>> candidates, StreamWatch watch,
                         Listener listener) {
        Context app = context.getApplicationContext();
        new Thread(() -> {
            long marker = watch.begin();
            Report report = run(app, candidates);
            report.provisional = watch.overlapped(marker);
            if (report.provisional) {
                Log.i(TAG, "probe overlapped a stream: speed figures provisional, not cached");
            } else {
                save(prefs, key, report);
            }
            new Handler(Looper.getMainLooper()).post(() -> listener.onProbeDone(report));
        }, "androidfinder-probe").start();
    }

    private static Report run(Context context, Map<String, List<VideoDecoder.Choice>> candidates) {
        long t0 = SystemClock.elapsedRealtime();
        Report report = new Report();
        HandlerThread images = new HandlerThread("androidfinder-probe-images");
        images.start();
        Handler imageHandler = new Handler(images.getLooper());
        try {
            for (Map.Entry<String, List<VideoDecoder.Choice>> e : candidates.entrySet()) {
                String id = e.getKey();
                Clip clip;
                try {
                    clip = Clip.load(context, "probe/" + id + ".sdpc");
                } catch (IOException ex) {
                    Log.w(TAG, "no probe clip for " + id, ex);
                    continue;
                }
                Result first = null;
                List<VideoDecoder.Choice> list = e.getValue();
                for (int i = 0; i < Math.min(2, list.size()); i++) { // the choice, plus the next if it fails
                    Result r = probe(list.get(i), clip, imageHandler);
                    if (first == null) first = r;
                    if (r.usable()) {
                        first = r;
                        break;
                    }
                }
                report.results.put(id, first);
            }
        } finally {
            images.quitSafely();
        }
        report.elapsedMs = SystemClock.elapsedRealtime() - t0;
        for (Result r : report.results.values()) {
            Log.i(TAG, String.format(java.util.Locale.US, "%s %s: %s (flags %s) %.0f fps, isolated %.1f ms, max %dx%d %s",
                    r.codec, r.name, r.status, r.flagHardware ? "hw" : "sw", r.fps, r.isolatedMs,
                    r.maxWidth, r.maxHeight, r.note));
        }
        Log.i(TAG, "probe took " + report.elapsedMs + " ms");
        return report;
    }

    private static Result probe(VideoDecoder.Choice c, Clip clip, Handler imageHandler) {
        Result r = new Result();
        r.codec = c.codec;
        r.name = c.name;
        r.flagHardware = c.flagHardware;
        r.clipWidth = clip.width;
        r.clipHeight = clip.height;
        r.status = UNUSABLE;
        if (c.caps != null) {
            r.maxWidth = c.caps.getSupportedWidths().getUpper();
            r.maxHeight = c.caps.getSupportedHeights().getUpper();
        }
        ImageReader reader = ImageReader.newInstance(clip.width, clip.height, ImageFormat.PRIVATE, 4);
        reader.setOnImageAvailableListener(ir -> {
            Image img = ir.acquireNextImage();
            if (img != null) img.close();
        }, imageHandler);
        MediaCodec codec = null;
        try {
            codec = MediaCodec.createByCodecName(c.name);
            int maxInput = Math.max(1 << 20, clip.maxFrameSize());
            try {
                codec.configure(VideoDecoder.buildFormat(c.mime, clip.width, clip.height, 60, maxInput, true),
                        reader.getSurface(), null, 0);
            } catch (RuntimeException e) {
                codec.reset();
                codec.configure(VideoDecoder.buildFormat(c.mime, clip.width, clip.height, 60, maxInput, false),
                        reader.getSurface(), null, 0);
            }
            codec.start();
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();

            // Keyframe, then isolated P-frames: each must come out without further input.
            double[] isolated = new double[ISOLATED_FRAMES];
            for (int i = 0; i <= ISOLATED_FRAMES; i++) {
                long q = queue(codec, clip, i, 200);
                if (q < 0) {
                    r.note = "input stalled";
                    return r;
                }
                long deadline = SystemClock.elapsedRealtime() + ISOLATED_TIMEOUT_MS;
                boolean out = false;
                while (!out && SystemClock.elapsedRealtime() < deadline) out = drain(codec, info, 5_000) > 0;
                if (!out) {
                    r.note = i == 0 ? "no output" : "holds frames until the next input";
                    return r;
                }
                if (i > 0) isolated[i - 1] = (System.nanoTime() - q) / 1e6;
            }
            java.util.Arrays.sort(isolated);
            r.isolatedMs = isolated[ISOLATED_FRAMES / 2];

            // Burst: the rest as fast as the decoder takes it.
            int first = ISOLATED_FRAMES + 1, n = clip.frames.size() - first, next = first, outputs = 0;
            long start = System.nanoTime();
            long deadline = SystemClock.elapsedRealtime() + BURST_TIMEOUT_MS;
            while (outputs < n && SystemClock.elapsedRealtime() < deadline) {
                if (next < clip.frames.size() && queue(codec, clip, next, 0) >= 0) next++;
                outputs += drain(codec, info, 2_000);
            }
            if (outputs < n) {
                r.note = "only " + outputs + " of " + n + " frames decoded";
                return r;
            }
            r.fps = n / ((System.nanoTime() - start) / 1e9);
            // The flag is only a claim: AOSP/Google components run on the CPU in media.swcodec
            // whatever they report. A mismatch is noted and the name-based answer wins.
            boolean cpuComponent = c.name.startsWith("c2.android.") || c.name.startsWith("OMX.google.")
                    || c.name.toLowerCase(java.util.Locale.US).contains("ffmpeg");
            boolean hardware = c.flagHardware && !cpuComponent;
            if (c.flagHardware != hardware) r.note = "claims hardware, runs in software";
            r.status = hardware ? HARDWARE : SOFTWARE;
            return r;
        } catch (Exception e) {
            r.note = "fails: " + e.getClass().getSimpleName();
            Log.w(TAG, "probe " + c.name, e);
            return r;
        } finally {
            if (codec != null) {
                try {
                    codec.stop();
                } catch (RuntimeException ignored) {
                }
                codec.release();
            }
            reader.close();
        }
    }

    /** Queue frame i; returns the queue time (nanoTime) or -1 if no input buffer came in time. */
    private static long queue(MediaCodec codec, Clip clip, int i, long timeoutMs) {
        int idx = codec.dequeueInputBuffer(timeoutMs * 1000);
        if (idx < 0) return -1;
        ByteBuffer buf = codec.getInputBuffer(idx);
        Clip.Frame f = clip.frames.get(i);
        buf.clear();
        buf.put(f.data);
        long now = System.nanoTime();
        codec.queueInputBuffer(idx, 0, f.data.length, i * 16_667L,
                f.key ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
        return now;
    }

    /** Render every available output; returns how many came out. */
    private static int drain(MediaCodec codec, MediaCodec.BufferInfo info, long timeoutUs) {
        int count = 0;
        while (true) {
            int idx = codec.dequeueOutputBuffer(info, count == 0 ? timeoutUs : 0);
            if (idx >= 0) {
                codec.releaseOutputBuffer(idx, true);
                count++;
            } else if (idx != MediaCodec.INFO_OUTPUT_FORMAT_CHANGED
                    && idx != MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                return count;
            }
        }
    }

    /** A probe clip: "SDPC", u16 w, u16 h, u16 n, then n × {u32 size, u8 flags, data}. */
    private static final class Clip {
        static final class Frame {
            final byte[] data;
            final boolean key;

            Frame(byte[] data, boolean key) {
                this.data = data;
                this.key = key;
            }
        }

        int width, height;
        final List<Frame> frames = new ArrayList<>();

        static Clip load(Context context, String asset) throws IOException {
            try (InputStream in = context.getAssets().open(asset);
                 DataInputStream d = new DataInputStream(in)) {
                byte[] header = new byte[10];
                d.readFully(header);
                ByteBuffer h = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);
                if (h.getInt() != 0x43504453) throw new IOException("bad clip " + asset); // "SDPC"
                Clip c = new Clip();
                c.width = h.getShort() & 0xFFFF;
                c.height = h.getShort() & 0xFFFF;
                int n = h.getShort() & 0xFFFF;
                byte[] fh = new byte[5];
                for (int i = 0; i < n; i++) {
                    d.readFully(fh);
                    ByteBuffer b = ByteBuffer.wrap(fh).order(ByteOrder.LITTLE_ENDIAN);
                    byte[] data = new byte[b.getInt()];
                    boolean key = (b.get() & 1) != 0;
                    d.readFully(data);
                    c.frames.add(new Frame(data, key));
                }
                return c;
            }
        }

        int maxFrameSize() {
            int m = 0;
            for (Frame f : frames) m = Math.max(m, f.data.length);
            return m;
        }
    }
}
