package com.androidfinder.tablet;

import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.PixelFormat;
import android.graphics.PorterDuff;
import android.graphics.PorterDuffXfermode;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.os.SystemClock;
import android.view.Choreographer;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceControl;

/**
 * Ink preview: a thin trail drawn under the S Pen tip the moment the samples arrive, fading out
 * once the Mac's real stroke has had time to come back in the video (see {@link InkTrail}). It is
 * its own SurfaceFlinger layer, a child of the video SurfaceView's layer covering it, above the
 * video and below the cursor.
 *
 * <p>Like {@link CursorLayer}: the UI thread only records samples; a display-priority ink thread
 * redraws the layer once per vsync (Choreographer) while there is ink to show. When the trail
 * empties it posts one clear buffer, hides the layer and stops scheduling frames. All methods
 * are thread-safe.
 */
final class InkLayer {
    /** Above the video, below the cursor (CursorLayer.Z_ABOVE_VIDEO = 10). */
    private static final int Z_INK = 5;
    /** Far more than INK_MS of samples at the S Pen's report rate. */
    private static final int CAPACITY = 512;
    private static final int CORE_COLOR = 0x202020, CORE_ALPHA = 217; // ~85 %
    private static final int HALO_COLOR = 0xF0F0F0, HALO_ALPHA = 90;  // ~35 %, 1 px each side

    private final float density;
    private final HandlerThread thread = new HandlerThread("ink", Process.THREAD_PRIORITY_DISPLAY);
    private final Handler handler;
    /** Ink thread only. */
    private Choreographer choreographer;

    // Samples from the UI thread; guarded by pending. Never held while touching SurfaceFlinger.
    private final Object pending = new Object();
    private final InkTrail trail = new InkTrail(CAPACITY);
    private boolean enabled = true, frameScheduled;

    // Layer state; guarded by lock (ink thread, and the UI thread for attach / detach / size).
    private final Object lock = new Object();
    private final InkTrail drawn = new InkTrail(CAPACITY);
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private SurfaceControl parent;
    private SurfaceControl layer;
    private Surface surface;
    private int width, height;       // SurfaceView size in pixels
    private int layerWidth, layerHeight;
    private boolean shown;

    InkLayer(float density) {
        this.density = density;
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeCap(Paint.Cap.ROUND);
        paint.setStrokeJoin(Paint.Join.ROUND);
        // Each segment replaces what is under it: overlapping round caps of a translucent line
        // would otherwise darken every joint, and the core covers the inner part of the halo.
        paint.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.SRC));
        thread.start();
        handler = new Handler(thread.getLooper());
        handler.post(() -> choreographer = Choreographer.getInstance());
    }

    /** Activity destroyed: stop the ink thread. */
    void release() {
        detach();
        thread.quitSafely();
    }

    /** UI thread: the SurfaceView's surface exists. */
    void attach(SurfaceControl surfaceViewControl) {
        synchronized (lock) {
            releaseLayerLocked();
            parent = surfaceViewControl;
        }
    }

    /** UI thread: the SurfaceView's surface is going away. */
    void detach() {
        synchronized (lock) {
            releaseLayerLocked();
            parent = null;
        }
    }

    /** UI thread: the SurfaceView's size in pixels (the layer covers it). */
    void setSize(int w, int h) {
        synchronized (lock) {
            width = w;
            height = h;
        }
    }

    /** The "Ink preview" setting; off drops the trail and draws nothing. */
    void setEnabled(boolean on) {
        synchronized (pending) {
            enabled = on;
            if (!on) trail.clear();
            scheduleLocked(); // hides a visible trail
        }
    }

    /** Stream left: drop the trail. */
    void reset() {
        synchronized (pending) {
            trail.clear();
            scheduleLocked();
        }
    }

    /**
     * UI thread: the samples of pen pointer i in a contact event, historical ones included, in
     * SurfaceView pixels (view coordinates minus the SurfaceView's offset).
     */
    void add(MotionEvent ev, int i, float offsetX, float offsetY, boolean strokeStart) {
        synchronized (pending) {
            if (!enabled) return;
            int n = ev.getHistorySize();
            for (int h = 0; h < n; h++) {
                trail.add(ev.getHistoricalX(i, h) - offsetX, ev.getHistoricalY(i, h) - offsetY,
                        ev.getHistoricalPressure(i, h), ev.getHistoricalEventTime(h), strokeStart);
                strokeStart = false;
            }
            trail.add(ev.getX(i) - offsetX, ev.getY(i) - offsetY, ev.getPressure(i), ev.getEventTime(), strokeStart);
            scheduleLocked();
        }
    }

    /** pending held. */
    private void scheduleLocked() {
        if (frameScheduled) return;
        frameScheduled = true;
        // The constructor's Choreographer lookup is the ink looper's first message.
        handler.post(() -> choreographer.postFrameCallback(frame));
    }

    private final Choreographer.FrameCallback frame = frameTimeNanos -> drawFrame();

    /** Ink thread: draw what is still visible, or clear and hide once nothing is. */
    private void drawFrame() {
        long now = SystemClock.uptimeMillis();
        boolean more;
        synchronized (pending) {
            more = trail.prune(now) > 0;
            if (more) drawn.copyFrom(trail);
            else frameScheduled = false;
        }
        synchronized (lock) {
            if (more) {
                if (parent != null && width > 0 && height > 0) {
                    if (layer == null || layerWidth != width || layerHeight != height) {
                        releaseLayerLocked();
                        createLayerLocked();
                    }
                    draw(now);
                    if (!shown) setShownLocked(true);
                }
            } else if (shown) {
                draw(now); // empty: a clear buffer, so the next show starts blank
                setShownLocked(false);
            }
        }
        if (more) choreographer.postFrameCallback(frame);
    }

    /** lock held, layer exists. Halo pass under core pass, one segment per adjacent pair. */
    private void draw(long now) {
        Canvas c = surface.lockHardwareCanvas();
        try {
            c.drawColor(0, PorterDuff.Mode.CLEAR);
            int n = drawn.size();
            for (int pass = 0; pass < 2; pass++) {
                boolean halo = pass == 0;
                for (int i = 0; i < n; i++) {
                    boolean last = i + 1 >= n || drawn.startsStroke(i + 1);
                    if (!drawn.startsStroke(i)) {
                        segment(c, halo, now, i - 1, i);
                    } else if (last) {
                        segment(c, halo, now, i, i); // a lone point: a dot
                    }
                }
            }
        } finally {
            surface.unlockCanvasAndPost(c);
        }
    }

    private void segment(Canvas c, boolean halo, long now, int from, int to) {
        float a = InkTrail.fade(now - drawn.time(to));
        if (a <= 0f) return;
        float w = InkTrail.width(drawn.pressure(to), density);
        if (halo) {
            paint.setColor(HALO_COLOR);
            paint.setAlpha(Math.round(HALO_ALPHA * a));
            paint.setStrokeWidth(w + 2f);
        } else {
            paint.setColor(CORE_COLOR);
            paint.setAlpha(Math.round(CORE_ALPHA * a));
            paint.setStrokeWidth(w);
        }
        if (from == to) c.drawPoint(drawn.x(to), drawn.y(to), paint);
        else c.drawLine(drawn.x(from), drawn.y(from), drawn.x(to), drawn.y(to), paint);
    }

    private void createLayerLocked() {
        layerWidth = width;
        layerHeight = height;
        layer = new SurfaceControl.Builder()
                .setName("AndroidFinder ink")
                .setParent(parent)
                .setBufferSize(layerWidth, layerHeight)
                .setFormat(PixelFormat.TRANSLUCENT)
                .build();
        surface = new Surface(layer);
        shown = false;
        try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
            t.setLayer(layer, Z_INK);
            t.setVisibility(layer, false);
            t.apply();
        }
    }

    private void setShownLocked(boolean show) {
        shown = show;
        try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
            t.setVisibility(layer, show);
            t.apply();
        }
    }

    private void releaseLayerLocked() {
        if (layer == null) return;
        try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
            t.reparent(layer, null);
            t.apply();
        }
        surface.release();
        layer.release();
        surface = null;
        layer = null;
        shown = false;
    }
}
