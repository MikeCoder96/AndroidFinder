package com.androidfinder.tablet;

import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.os.Build;
import android.util.Range;

import java.util.List;
import java.util.Locale;

/** Static facts about this tablet for the capability check. Call off the UI thread. */
final class Capabilities {
    private Capabilities() {}

    static String describe(Settings settings, java.util.Map<String, VideoDecoder.Choice> chosen) {
        StringBuilder sb = new StringBuilder();
        String soc = Build.VERSION.SDK_INT >= 31
                ? Build.SOC_MANUFACTURER + " " + Build.SOC_MODEL : Build.HARDWARE;
        sb.append("Device     ").append(Build.MANUFACTURER).append(' ').append(Build.MODEL)
                .append(" · Android ").append(Build.VERSION.RELEASE).append('\n');
        sb.append("SoC        ").append(soc).append(" · ")
                .append(Runtime.getRuntime().availableProcessors()).append(" CPU cores\n");
        sb.append("GPU        ").append(gpuRenderer()).append('\n');
        sb.append(String.format(Locale.US, "Panel      %d × %d, %s Hz\n", settings.panelWidth,
                settings.panelHeight, join(settings.panelRefresh)));

        MediaCodecInfo[] infos = new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
        for (String id : Codecs.IDS) describeCodec(sb, settings, infos, id, chosen.get(id));
        return sb.toString().trim();
    }

    private static void describeCodec(StringBuilder sb, Settings settings, MediaCodecInfo[] infos,
                                      String id, VideoDecoder.Choice chosen) {
        String mime = Codecs.mime(id);
        sb.append(Codecs.name(id)).append(" decoders\n");
        MediaCodecInfo chosenInfo = null;
        for (MediaCodecInfo info : infos) {
            if (info.isEncoder()) continue;
            boolean supports = false;
            for (String t : info.getSupportedTypes()) supports |= t.equalsIgnoreCase(mime);
            if (!supports) continue;
            boolean inUse = chosen != null && info.getName().equals(chosen.name);
            sb.append("  ").append(info.getName())
                    .append(info.isHardwareAccelerated() ? " · hardware" : "")
                    .append(info.isSoftwareOnly() ? " · software only" : "")
                    .append(inUse ? " · in use" : "")
                    .append('\n');
            if (inUse) chosenInfo = info;
        }
        if (chosenInfo == null) {
            sb.append("  none\n");
            return;
        }
        MediaCodecInfo.CodecCapabilities caps = chosenInfo.getCapabilitiesForType(mime);
        MediaCodecInfo.VideoCapabilities vc = caps.getVideoCapabilities();
        sb.append(String.format(Locale.US, "  sizes %s × %s · low latency %s\n",
                vc.getSupportedWidths(), vc.getSupportedHeights(),
                caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency) ? "yes" : "no"));
        sb.append("  achievable fps (getAchievableFrameRatesFor):");
        for (Limits.Rung r : settings.resolutions) {
            String achievable;
            try {
                Range<Double> a = vc.getAchievableFrameRatesFor(r.width, r.height);
                achievable = a == null ? "n/a"
                        : String.format(Locale.US, "%.0f–%.0f", a.getLower(), a.getUpper());
            } catch (IllegalArgumentException e) {
                achievable = "unsupported";
            }
            sb.append(String.format(Locale.US, "\n    %d×%d %s", r.width, r.height, achievable));
        }
        sb.append('\n');
        if (Build.VERSION.SDK_INT >= 29) {
            List<MediaCodecInfo.VideoCapabilities.PerformancePoint> points = vc.getSupportedPerformancePoints();
            if (points == null || points.isEmpty()) {
                sb.append("  performance points: none reported\n");
            } else {
                sb.append("  performance points:");
                for (int i = 0; i < Math.min(4, points.size()); i++) sb.append("\n    ").append(points.get(i));
                if (points.size() > 4) sb.append("\n    … ").append(points.size() - 4).append(" more");
                sb.append('\n');
            }
        }
    }

    private static String join(int[] v) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < v.length; i++) {
            if (i > 0) sb.append('/');
            sb.append(v[i]);
        }
        return sb.toString();
    }

    /** GL_RENDERER from a throwaway offscreen EGL context. */
    static String gpuRenderer() {
        EGLDisplay display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        EGLContext context = EGL14.EGL_NO_CONTEXT;
        EGLSurface surface = EGL14.EGL_NO_SURFACE;
        try {
            int[] version = new int[2];
            if (!EGL14.eglInitialize(display, version, 0, version, 1)) return "unknown";
            int[] attribs = {EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT, EGL14.EGL_NONE};
            EGLConfig[] configs = new EGLConfig[1];
            int[] n = new int[1];
            if (!EGL14.eglChooseConfig(display, attribs, 0, configs, 0, 1, n, 0) || n[0] == 0) return "unknown";
            context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                    new int[]{EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE}, 0);
            surface = EGL14.eglCreatePbufferSurface(display, configs[0],
                    new int[]{EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE}, 0);
            if (!EGL14.eglMakeCurrent(display, surface, surface, context)) return "unknown";
            String glVersion = GLES20.glGetString(GLES20.GL_VERSION); // "OpenGL ES 3.2 V@0615.98 (GIT@…)"
            String[] words = glVersion == null ? new String[0] : glVersion.split(" ");
            String shortVersion = words.length >= 3 ? words[0] + " " + words[1] + " " + words[2] : glVersion;
            return GLES20.glGetString(GLES20.GL_RENDERER) + " · " + shortVersion;
        } finally {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
            if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface);
            if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context);
            EGL14.eglReleaseThread();
        }
    }
}
