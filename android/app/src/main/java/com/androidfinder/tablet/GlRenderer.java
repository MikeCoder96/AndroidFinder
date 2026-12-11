package com.androidfinder.tablet;

import android.graphics.SurfaceTexture;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLExt;
import android.opengl.EGLSurface;
import android.opengl.GLES11Ext;
import android.opengl.GLES30;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.util.Log;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.util.ArrayDeque;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Optional "Sharpen with GPU" path: the decoder renders into a SurfaceTexture; every frame is
 * drawn immediately in onFrameAvailable (no extra vsync wait) with a Catmull-Rom upscale to the
 * SurfaceView's native-pixel size followed by FSR1-style RCAS sharpening, then FRAME_DONE is
 * sent. Any GL failure is reported through {@link Callback#onGlFailed} so the caller can fall
 * back to direct decoder output.
 */
final class GlRenderer implements VideoDecoder.FrameRenderer, SurfaceTexture.OnFrameAvailableListener {
    private static final String TAG = "AndroidFinder.GL";
    private static final int GL_TIME_ELAPSED_EXT = 0x88BF;
    private static final int TIMER_QUERIES = 4;
    private static final float SHARPNESS_STOPS = 0.25f; // FSR RCAS: 0 = max, each stop halves

    interface Callback {
        void onGlFailed(String why);
    }

    private final VideoDecoder decoder;
    private final Callback callback;
    private final HandlerThread thread;
    private final Handler handler;

    // GL-thread state.
    private EGLDisplay display = EGL14.EGL_NO_DISPLAY;
    private EGLContext context = EGL14.EGL_NO_CONTEXT;
    private EGLSurface window = EGL14.EGL_NO_SURFACE;
    private int oesTexture;
    private SurfaceTexture surfaceTexture;
    private Surface codecSurface;
    private int upscaleProgram, rcasProgram;
    private int fbo, fboTexture, fboWidth, fboHeight;
    private FloatBuffer quad;
    private final float[] texMatrix = new float[16];
    private final int[] size = new int[1];
    private int[] queries;
    private int queryHead, queryCount;
    private volatile int srcWidth = 16, srcHeight = 10;
    private volatile boolean failed;

    // pts → (seq, queuedNanos) of frames released to the SurfaceTexture but not drawn yet.
    private final ArrayDeque<long[]> undrawn = new ArrayDeque<>();
    private long lastDrawnPts = -1; // guarded by undrawn

    // Stats (any thread).
    final AtomicLong gpuNanosTotal = new AtomicLong();
    final AtomicLong gpuSamples = new AtomicLong();
    final AtomicLong drawNanosTotal = new AtomicLong();
    final AtomicLong drawSamples = new AtomicLong();

    private GlRenderer(VideoDecoder decoder, Callback callback) {
        this.decoder = decoder;
        this.callback = callback;
        thread = new HandlerThread("androidfinder-gl", Process.THREAD_PRIORITY_URGENT_DISPLAY);
        thread.start();
        handler = new Handler(thread.getLooper());
    }

    /** Creates the renderer drawing into {@code output}; returns null (and cleans up) on failure. */
    static GlRenderer create(Surface output, int streamWidth, int streamHeight, VideoDecoder decoder, Callback cb) {
        GlRenderer r = new GlRenderer(decoder, cb);
        r.srcWidth = streamWidth;
        r.srcHeight = streamHeight;
        String[] error = new String[1];
        r.runSync(() -> {
            try {
                r.init(output);
            } catch (RuntimeException e) {
                Log.w(TAG, "GL init failed", e);
                error[0] = e.getMessage();
                r.destroyGl();
            }
        });
        if (error[0] != null || r.codecSurface == null) {
            r.thread.quitSafely();
            return null;
        }
        return r;
    }

    /** The surface the decoder must render into. */
    Surface inputSurface() {
        return codecSurface;
    }

    void setStreamSize(int w, int h) {
        srcWidth = w;
        srcHeight = h;
        handler.post(() -> {
            if (surfaceTexture != null) surfaceTexture.setDefaultBufferSize(w, h);
        });
    }

    /** Blocks until the EGL window surface no longer uses the output surface. */
    void release() {
        runSync(this::destroyGl);
        flush();
        thread.quitSafely();
    }

    private void runSync(Runnable task) {
        CountDownLatch latch = new CountDownLatch(1);
        handler.post(() -> {
            try {
                task.run();
            } finally {
                latch.countDown();
            }
        });
        try {
            latch.await(3, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    // ------------------------------------------------------------------ FrameRenderer (codec thread)

    @Override
    public void onDecoded(long ptsUs, int seq, long queuedNanos) {
        synchronized (undrawn) {
            if (failed || ptsUs <= lastDrawnPts) {
                // Already drawn (onFrameAvailable won the race) or the GL path is dead.
                decoder.frameRendered(seq, failed ? 0 : micros(queuedNanos));
                return;
            }
            undrawn.addLast(new long[]{ptsUs, seq, queuedNanos});
        }
    }

    @Override
    public void flush() {
        synchronized (undrawn) {
            for (long[] f : undrawn) decoder.frameRendered((int) f[1], 0);
            undrawn.clear();
        }
    }

    private static int micros(long queuedNanos) {
        return (int) Math.max(1, (System.nanoTime() - queuedNanos) / 1000);
    }

    // ------------------------------------------------------------------ GL thread

    @Override
    public void onFrameAvailable(SurfaceTexture st) {
        if (failed || st != surfaceTexture) return;
        long t0 = System.nanoTime();
        try {
            st.updateTexImage();
            long pts = st.getTimestamp() / 1000;
            st.getTransformMatrix(texMatrix);
            draw();
            if (!EGL14.eglSwapBuffers(display, window)) {
                throw new RuntimeException("eglSwapBuffers 0x" + Integer.toHexString(EGL14.eglGetError()));
            }
            drawNanosTotal.addAndGet(System.nanoTime() - t0);
            drawSamples.incrementAndGet();
            synchronized (undrawn) {
                lastDrawnPts = Math.max(lastDrawnPts, pts);
                while (!undrawn.isEmpty() && undrawn.peekFirst()[0] <= pts) {
                    long[] f = undrawn.pollFirst();
                    decoder.frameRendered((int) f[1], micros(f[2]));
                }
            }
        } catch (RuntimeException e) {
            fail("GPU sharpening failed: " + e.getMessage());
        }
    }

    private void fail(String why) {
        if (failed) return;
        Log.w(TAG, why);
        failed = true;
        flush();
        callback.onGlFailed(why);
    }

    private void init(Surface output) {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        int[] version = new int[2];
        if (!EGL14.eglInitialize(display, version, 0, version, 1)) throw eglError("eglInitialize");
        int[] attribs = {
                EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_RENDERABLE_TYPE, EGLExt.EGL_OPENGL_ES3_BIT_KHR,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
                EGL14.EGL_NONE};
        EGLConfig[] configs = new EGLConfig[1];
        int[] n = new int[1];
        if (!EGL14.eglChooseConfig(display, attribs, 0, configs, 0, 1, n, 0) || n[0] == 0) {
            throw eglError("eglChooseConfig");
        }
        context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                new int[]{EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE}, 0);
        if (context == EGL14.EGL_NO_CONTEXT) throw eglError("eglCreateContext");
        window = EGL14.eglCreateWindowSurface(display, configs[0], output, new int[]{EGL14.EGL_NONE}, 0);
        if (window == EGL14.EGL_NO_SURFACE) throw eglError("eglCreateWindowSurface");
        if (!EGL14.eglMakeCurrent(display, window, window, context)) throw eglError("eglMakeCurrent");
        EGL14.eglSwapInterval(display, 0); // never block the draw on vsync; newest frame wins

        upscaleProgram = program(VERTEX, UPSCALE_FRAGMENT);
        rcasProgram = program(VERTEX, RCAS_FRAGMENT);
        quad = ByteBuffer.allocateDirect(8 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer();
        quad.put(new float[]{-1, -1, 1, -1, -1, 1, 1, 1}).position(0);

        int[] t = new int[1];
        GLES30.glGenTextures(1, t, 0);
        oesTexture = t[0];
        GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTexture);
        GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR);
        GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR);
        GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE);
        GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE);

        String ext = GLES30.glGetString(GLES30.GL_EXTENSIONS);
        if (ext != null && ext.contains("GL_EXT_disjoint_timer_query")) {
            queries = new int[TIMER_QUERIES];
            GLES30.glGenQueries(TIMER_QUERIES, queries, 0);
        }
        checkGl("init");

        surfaceTexture = new SurfaceTexture(oesTexture);
        surfaceTexture.setDefaultBufferSize(srcWidth, srcHeight);
        surfaceTexture.setOnFrameAvailableListener(this, handler);
        codecSurface = new Surface(surfaceTexture);
        Log.i(TAG, "GPU sharpening ready: " + GLES30.glGetString(GLES30.GL_RENDERER)
                + (queries != null ? " (timer queries)" : ""));
    }

    private void draw() {
        EGL14.eglQuerySurface(display, window, EGL14.EGL_WIDTH, size, 0);
        int outW = size[0];
        EGL14.eglQuerySurface(display, window, EGL14.EGL_HEIGHT, size, 0);
        int outH = size[0];
        if (outW <= 0 || outH <= 0) return;
        ensureFbo(outW, outH);

        boolean timing = queries != null && queryCount < TIMER_QUERIES;
        if (timing) GLES30.glBeginQuery(GL_TIME_ELAPSED_EXT, queries[(queryHead + queryCount) % TIMER_QUERIES]);

        // Pass 1: Catmull-Rom upscale of the decoder picture into the native-size FBO.
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fbo);
        GLES30.glViewport(0, 0, outW, outH);
        GLES30.glUseProgram(upscaleProgram);
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0);
        GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTexture);
        GLES30.glUniform1i(GLES30.glGetUniformLocation(upscaleProgram, "uTex"), 0);
        GLES30.glUniformMatrix4fv(GLES30.glGetUniformLocation(upscaleProgram, "uTexMatrix"), 1, false, texMatrix, 0);
        GLES30.glUniform2f(GLES30.glGetUniformLocation(upscaleProgram, "uSrcSize"), srcWidth, srcHeight);
        drawQuad(upscaleProgram);

        // Pass 2: RCAS sharpening to the window.
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0);
        GLES30.glUseProgram(rcasProgram);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, fboTexture);
        GLES30.glUniform1i(GLES30.glGetUniformLocation(rcasProgram, "uTex"), 0);
        GLES30.glUniform1f(GLES30.glGetUniformLocation(rcasProgram, "uSharpness"),
                (float) Math.pow(2.0, -SHARPNESS_STOPS));
        drawQuad(rcasProgram);

        if (timing) {
            GLES30.glEndQuery(GL_TIME_ELAPSED_EXT);
            queryCount++;
        }
        collectTimerQueries();
        checkGl("draw");
    }

    private void collectTimerQueries() {
        if (queries == null) return;
        int[] v = new int[1];
        while (queryCount > 0) {
            int q = queries[queryHead];
            GLES30.glGetQueryObjectuiv(q, GLES30.GL_QUERY_RESULT_AVAILABLE, v, 0);
            if (v[0] == 0) break;
            GLES30.glGetQueryObjectuiv(q, GLES30.GL_QUERY_RESULT, v, 0);
            gpuNanosTotal.addAndGet(v[0] & 0xFFFFFFFFL);
            gpuSamples.incrementAndGet();
            queryHead = (queryHead + 1) % TIMER_QUERIES;
            queryCount--;
        }
    }

    private void drawQuad(int program) {
        int pos = GLES30.glGetAttribLocation(program, "aPos");
        GLES30.glEnableVertexAttribArray(pos);
        GLES30.glVertexAttribPointer(pos, 2, GLES30.GL_FLOAT, false, 0, quad);
        GLES30.glDrawArrays(GLES30.GL_TRIANGLE_STRIP, 0, 4);
        GLES30.glDisableVertexAttribArray(pos);
    }

    private void ensureFbo(int w, int h) {
        if (fbo != 0 && w == fboWidth && h == fboHeight) return;
        int[] id = new int[1];
        if (fbo != 0) {
            GLES30.glDeleteFramebuffers(1, new int[]{fbo}, 0);
            GLES30.glDeleteTextures(1, new int[]{fboTexture}, 0);
        }
        GLES30.glGenTextures(1, id, 0);
        fboTexture = id[0];
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, fboTexture);
        GLES30.glTexStorage2D(GLES30.GL_TEXTURE_2D, 1, GLES30.GL_RGBA8, w, h);
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_NEAREST);
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_NEAREST);
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE);
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE);
        GLES30.glGenFramebuffers(1, id, 0);
        fbo = id[0];
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fbo);
        GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0,
                GLES30.GL_TEXTURE_2D, fboTexture, 0);
        int status = GLES30.glCheckFramebufferStatus(GLES30.GL_FRAMEBUFFER);
        if (status != GLES30.GL_FRAMEBUFFER_COMPLETE) {
            throw new RuntimeException("framebuffer incomplete 0x" + Integer.toHexString(status));
        }
        fboWidth = w;
        fboHeight = h;
    }

    private void destroyGl() {
        if (codecSurface != null) codecSurface.release();
        codecSurface = null;
        if (surfaceTexture != null) surfaceTexture.release();
        surfaceTexture = null;
        if (display != EGL14.EGL_NO_DISPLAY) {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
            if (window != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, window);
            if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context);
            EGL14.eglReleaseThread();
            // No eglTerminate: the default display is shared with the UI's HWUI renderer.
        }
        window = EGL14.EGL_NO_SURFACE;
        context = EGL14.EGL_NO_CONTEXT;
        display = EGL14.EGL_NO_DISPLAY;
        failed = true;
    }

    private static int program(String vs, String fs) {
        int p = GLES30.glCreateProgram();
        GLES30.glAttachShader(p, shader(GLES30.GL_VERTEX_SHADER, vs));
        GLES30.glAttachShader(p, shader(GLES30.GL_FRAGMENT_SHADER, fs));
        GLES30.glLinkProgram(p);
        int[] ok = new int[1];
        GLES30.glGetProgramiv(p, GLES30.GL_LINK_STATUS, ok, 0);
        if (ok[0] == 0) throw new RuntimeException("link: " + GLES30.glGetProgramInfoLog(p));
        return p;
    }

    private static int shader(int type, String src) {
        int s = GLES30.glCreateShader(type);
        GLES30.glShaderSource(s, src);
        GLES30.glCompileShader(s);
        int[] ok = new int[1];
        GLES30.glGetShaderiv(s, GLES30.GL_COMPILE_STATUS, ok, 0);
        if (ok[0] == 0) throw new RuntimeException("compile: " + GLES30.glGetShaderInfoLog(s));
        return s;
    }

    private static void checkGl(String where) {
        int e = GLES30.glGetError();
        if (e != GLES30.GL_NO_ERROR) throw new RuntimeException(where + ": GL error 0x" + Integer.toHexString(e));
    }

    private static RuntimeException eglError(String what) {
        return new RuntimeException(what + " failed: EGL 0x" + Integer.toHexString(EGL14.eglGetError()));
    }

    private static final String VERTEX =
            "#version 300 es\n"
            + "in vec2 aPos;\n"
            + "out vec2 vUv;\n"
            + "void main() {\n"
            + "  vUv = aPos * 0.5 + 0.5;\n"
            + "  gl_Position = vec4(aPos, 0.0, 1.0);\n"
            + "}\n";

    /** 5-tap Catmull-Rom (bicubic, sharp) using bilinear taps; sampled through the ST transform. */
    private static final String UPSCALE_FRAGMENT =
            "#version 300 es\n"
            + "#extension GL_OES_EGL_image_external_essl3 : require\n"
            + "precision highp float;\n"
            + "uniform samplerExternalOES uTex;\n"
            + "uniform mat4 uTexMatrix;\n"
            + "uniform vec2 uSrcSize;\n"
            + "in vec2 vUv;\n"
            + "out vec4 outColor;\n"
            + "vec3 tap(vec2 uv) {\n"
            + "  return texture(uTex, (uTexMatrix * vec4(uv, 0.0, 1.0)).xy).rgb;\n"
            + "}\n"
            + "void main() {\n"
            + "  vec2 p = vUv * uSrcSize;\n"
            + "  vec2 tc = floor(p - 0.5) + 0.5;\n"
            + "  vec2 f = p - tc;\n"
            + "  vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));\n"
            + "  vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);\n"
            + "  vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));\n"
            + "  vec2 w3 = f * f * (-0.5 + 0.5 * f);\n"
            + "  vec2 w12 = w1 + w2;\n"
            + "  vec2 t0 = (tc - 1.0) / uSrcSize;\n"
            + "  vec2 t3 = (tc + 2.0) / uSrcSize;\n"
            + "  vec2 t12 = (tc + w2 / w12) / uSrcSize;\n"
            + "  float a = w12.x * w0.y, b = w0.x * w12.y, c = w12.x * w12.y, d = w3.x * w12.y, e = w12.x * w3.y;\n"
            + "  vec3 col = tap(vec2(t12.x, t0.y)) * a + tap(vec2(t0.x, t12.y)) * b\n"
            + "           + tap(t12) * c + tap(vec2(t3.x, t12.y)) * d + tap(vec2(t12.x, t3.y)) * e;\n"
            + "  outColor = vec4(clamp(col / (a + b + c + d + e), 0.0, 1.0), 1.0);\n"
            + "}\n";

    /** AMD FidelityFX FSR1 RCAS (robust contrast-adaptive sharpening), per-channel lobe. */
    private static final String RCAS_FRAGMENT =
            "#version 300 es\n"
            + "precision highp float;\n"
            + "uniform sampler2D uTex;\n"
            + "uniform float uSharpness;\n"
            + "out vec4 outColor;\n"
            + "void main() {\n"
            + "  ivec2 p = ivec2(gl_FragCoord.xy);\n"
            + "  ivec2 m = textureSize(uTex, 0) - 1;\n"
            + "  vec3 b = texelFetch(uTex, clamp(p + ivec2(0, -1), ivec2(0), m), 0).rgb;\n"
            + "  vec3 d = texelFetch(uTex, clamp(p + ivec2(-1, 0), ivec2(0), m), 0).rgb;\n"
            + "  vec3 e = texelFetch(uTex, p, 0).rgb;\n"
            + "  vec3 f = texelFetch(uTex, clamp(p + ivec2(1, 0), ivec2(0), m), 0).rgb;\n"
            + "  vec3 h = texelFetch(uTex, clamp(p + ivec2(0, 1), ivec2(0), m), 0).rgb;\n"
            + "  vec3 mn4 = min(min(b, d), min(f, h));\n"
            + "  vec3 mx4 = max(max(b, d), max(f, h));\n"
            + "  vec3 hitMin = min(mn4, e) / (4.0 * max(mx4, e) + 1e-5);\n"
            + "  vec3 hitMax = (1.0 - max(mx4, e)) / (4.0 * min(mn4, e) - 4.0 - 1e-5);\n"
            + "  vec3 lobeRGB = max(-hitMin, hitMax);\n"
            + "  float lobe = max(-0.1875, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * uSharpness;\n"
            + "  vec3 col = (lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0);\n"
            + "  outColor = vec4(clamp(col, 0.0, 1.0), 1.0);\n"
            + "}\n";
}
