package com.androidfinder.tablet;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.PixelFormat;
import android.graphics.PorterDuff;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.view.Choreographer;
import android.view.Surface;
import android.view.SurfaceControl;

import java.nio.ByteBuffer;

/**
 * The Mac cursor as its own SurfaceFlinger layer, a child of the video SurfaceView's layer.
 * Moving it is one SurfaceControl transaction (setPosition): no view invalidation and no UI-thread
 * hop. The buffer is redrawn only when the shape changes.
 *
 * <p>The link's reader thread only records the newest position / shape. A display-priority cursor
 * thread applies them once per vsync (Choreographer), coalescing everything that arrived since:
 * a SurfaceControl transaction can block its caller for many milliseconds when SurfaceFlinger is
 * busy, and doing that on the reader thread held back the next video frames (~100 ms stalls while
 * the pointer moved, with fast decoding). All methods are thread-safe.
 *
 * <p>(A View moved with translation/layout above a SurfaceView was not repainted by HWUI's
 * partial-update damage tracking on this device; invalidating the whole window instead costs
 * ~20 % CPU on the render thread for a moving pointer.)
 */
final class CursorLayer {
    private static final int Z_ABOVE_VIDEO = 10;

    private final HandlerThread thread = new HandlerThread("cursor", Process.THREAD_PRIORITY_DISPLAY);
    private final Handler handler;
    /** Cursor thread only. */
    private Choreographer choreographer;

    // Newest state from the reader thread; guarded by pending. Never held while touching SurfaceFlinger.
    private final Object pending = new Object();
    private int nextX, nextY;            // newest position received (change detection)
    private boolean nextVisible;
    /**
     * Positions not shown yet, oldest first: one per display refresh. Showing only the newest at each
     * refresh skipped a position whenever two arrived within one refresh (~120/s with jitter on a
     * 120 Hz screen), a visible double step of the arrow. At most {@link #MAX_QUEUED} wait.
     */
    private final java.util.ArrayDeque<int[]> positions = new java.util.ArrayDeque<>();
    private static final int MAX_QUEUED = 3;
    private Bitmap nextBitmap;
    private int nextHotX, nextHotY;
    private boolean shapeDirty, frameScheduled;

    // Layer state; guarded by lock (cursor thread, and the UI thread for attach / detach / scale).
    private final Object lock = new Object();
    private SurfaceControl parent;
    private SurfaceControl layer;
    private Surface surface;
    private int layerWidth, layerHeight;
    private Bitmap bitmap;
    private int hotX, hotY;
    private int posX, posY;
    private boolean visible;
    private float scale = 1f;

    CursorLayer() {
        thread.start();
        handler = new Handler(thread.getLooper());
        handler.post(() -> choreographer = Choreographer.getInstance());
    }

    /** Activity destroyed: stop the cursor thread. */
    void release() {
        detach();
        thread.quitSafely();
    }

    /** UI thread: the SurfaceView's surface exists. */
    void attach(SurfaceControl surfaceViewControl) {
        synchronized (lock) {
            releaseLayerLocked();
            parent = surfaceViewControl;
            if (bitmap != null) createLayerLocked();
        }
    }

    /** UI thread: the SurfaceView's surface is going away. */
    void detach() {
        synchronized (lock) {
            releaseLayerLocked();
            parent = null;
        }
    }

    /** Stream pixels → SurfaceView pixels (the SurfaceView is laid out on the content rect). */
    void setScale(float s) {
        synchronized (lock) {
            if (s == scale) return;
            scale = s;
            updateLocked();
        }
    }

    /** Reader thread: a new shape (shown from the next vsync). */
    void setShape(int w, int h, int hx, int hy, byte[] premultipliedRgba) {
        Bitmap b = null;
        if (w > 0 && h > 0) {
            b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            b.setPremultiplied(true);
            // ARGB_8888 stores pixels as R,G,B,A bytes in memory: same order as the wire.
            b.copyPixelsFromBuffer(ByteBuffer.wrap(premultipliedRgba));
        }
        synchronized (pending) {
            nextBitmap = b;
            nextHotX = hx;
            nextHotY = hy;
            shapeDirty = true;
            scheduleLocked();
        }
    }

    /**
     * Reader thread: the newest pointer position (shown from the next vsync). Returns true when the
     * pointer moved while shown here (the idle-dim activity signal).
     */
    boolean setPosition(int x, int y, boolean show) {
        synchronized (pending) {
            if (x == nextX && y == nextY && show == nextVisible) return false;
            boolean moved = show && (x != nextX || y != nextY);
            nextX = x;
            nextY = y;
            nextVisible = show;
            positions.addLast(new int[] {x, y, show ? 1 : 0});
            while (positions.size() > MAX_QUEUED) positions.pollFirst();   // behind: catch up
            scheduleLocked();
            return moved;
        }
    }

    void reset() {
        synchronized (pending) {
            nextBitmap = null;
            nextVisible = false;
            shapeDirty = false;
            positions.clear();
        }
        synchronized (lock) {
            bitmap = null;
            visible = false;
            releaseLayerLocked();
        }
    }

    /** pending held. */
    private void scheduleLocked() {
        if (frameScheduled) return;
        frameScheduled = true;
        handler.post(() -> {
            if (choreographer != null) choreographer.postFrameCallback(frame);
            else applyPending();
        });
    }

    private final Choreographer.FrameCallback frame = frameTimeNanos -> applyPending();

    /** Cursor thread: show the next queued position (and a new shape) with one transaction. */
    private void applyPending() {
        int x, y, hx, hy;
        boolean show, newShape, more;
        Bitmap b;
        synchronized (pending) {
            frameScheduled = false;
            int[] p = positions.pollFirst();
            x = p != null ? p[0] : posX;
            y = p != null ? p[1] : posY;
            show = p != null ? p[2] != 0 : visible;
            more = !positions.isEmpty();
            newShape = shapeDirty;
            shapeDirty = false;
            b = nextBitmap;
            hx = nextHotX;
            hy = nextHotY;
            if (more) scheduleLocked();   // the rest, one per refresh
        }
        synchronized (lock) {
            posX = x;
            posY = y;
            visible = show;
            if (newShape) {
                bitmap = b;
                hotX = hx;
                hotY = hy;
                if (parent == null) return;
                if (b == null) {
                    releaseLayerLocked();
                    return;
                }
                if (layer == null || layerWidth != b.getWidth() || layerHeight != b.getHeight()) {
                    releaseLayerLocked();
                    createLayerLocked();
                    return;
                }
                drawLocked();
            }
            updateLocked();
        }
    }

    private void createLayerLocked() {
        layerWidth = bitmap.getWidth();
        layerHeight = bitmap.getHeight();
        layer = new SurfaceControl.Builder()
                .setName("AndroidFinder cursor")
                .setParent(parent)
                .setBufferSize(layerWidth, layerHeight)
                .setFormat(PixelFormat.TRANSLUCENT)
                .build();
        surface = new Surface(layer);
        drawLocked();
        try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
            t.setLayer(layer, Z_ABOVE_VIDEO);
            applyGeometry(t);
            t.apply();
        }
    }

    private void drawLocked() {
        Canvas c = surface.lockHardwareCanvas();
        try {
            c.drawColor(0, PorterDuff.Mode.CLEAR);
            c.drawBitmap(bitmap, 0, 0, null);
        } finally {
            surface.unlockCanvasAndPost(c);
        }
    }

    private void updateLocked() {
        if (layer == null) return;
        try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
            applyGeometry(t);
            t.apply();
        }
    }

    private void applyGeometry(SurfaceControl.Transaction t) {
        float x = (posX - hotX) * scale, y = (posY - hotY) * scale;
        if (android.os.Build.VERSION.SDK_INT >= 31) {
            t.setScale(layer, scale, scale);
            t.setPosition(layer, x, y);
        } else {
            t.setGeometry(layer, null, new android.graphics.Rect(Math.round(x), Math.round(y),
                    Math.round(x + layerWidth * scale), Math.round(y + layerHeight * scale)),
                    Surface.ROTATION_0);
        }
        t.setVisibility(layer, visible);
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
    }
}
