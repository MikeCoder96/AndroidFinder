package com.androidfinder.tablet;

import android.content.Context;
import android.graphics.Rect;
import android.util.AttributeSet;
import android.view.MotionEvent;
import android.view.PointerIcon;
import android.view.SurfaceView;
import android.view.View;
import android.widget.FrameLayout;

/**
 * Full-screen black container. The SurfaceView child is aspect-fitted (centered, letterboxed)
 * to the stream size; every other child fills the layout. Routes all pointer input to the
 * {@link InputHandler}.
 */
public final class StreamLayout extends FrameLayout {
    private int streamWidth = 16, streamHeight = 10;
    private final Rect content = new Rect();
    private SurfaceView surfaceView;
    private CursorLayer cursor;
    private InkLayer ink;
    private InputHandler input;

    public StreamLayout(Context context, AttributeSet attrs) {
        super(context, attrs);
        setPointerIcon(PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL));
    }

    @Override
    protected void onFinishInflate() {
        super.onFinishInflate();
        surfaceView = findViewById(R.id.video_surface);
    }

    /** The cursor layer is positioned in SurfaceView pixels: it needs the stream → view scale. */
    void setCursorLayer(CursorLayer c) {
        cursor = c;
    }

    /** The ink layer covers the SurfaceView: it needs its size. */
    void setInkLayer(InkLayer l) {
        ink = l;
    }

    void setInputHandler(InputHandler h) {
        input = h;
    }

    void setStreamSize(int w, int h) {
        if (w <= 0 || h <= 0 || (w == streamWidth && h == streamHeight)) return;
        streamWidth = w;
        streamHeight = h;
        requestLayout();
    }

    int streamWidth() {
        return streamWidth;
    }

    /** Video content rectangle in this view's coordinates. UI thread only. */
    Rect contentRect() {
        return content;
    }

    @Override
    protected void onMeasure(int widthSpec, int heightSpec) {
        super.onMeasure(widthSpec, heightSpec);
        int w = getMeasuredWidth(), h = getMeasuredHeight();
        float scale = Math.min(w / (float) streamWidth, h / (float) streamHeight);
        int cw = Math.min(w, Math.round(streamWidth * scale));
        int ch = Math.min(h, Math.round(streamHeight * scale));
        int left = (w - cw) / 2, top = (h - ch) / 2;
        content.set(left, top, left + cw, top + ch);
        surfaceView.measure(MeasureSpec.makeMeasureSpec(cw, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(ch, MeasureSpec.EXACTLY));
    }

    @Override
    protected void onLayout(boolean changed, int l, int t, int r, int b) {
        super.onLayout(changed, l, t, r, b);
        surfaceView.layout(content.left, content.top, content.right, content.bottom);
        if (cursor != null) cursor.setScale(content.width() / (float) streamWidth);
        if (ink != null) ink.setSize(content.width(), content.height());
    }

    @Override
    public boolean onTouchEvent(MotionEvent ev) {
        return input != null && input.onTouch(ev);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent ev) {
        if (input != null && input.onGenericMotion(ev)) return true;
        return super.dispatchGenericMotionEvent(ev);
    }

    @Override
    public PointerIcon onResolvePointerIcon(MotionEvent event, int pointerIndex) {
        return PointerIcon.getSystemIcon(getContext(), PointerIcon.TYPE_NULL);
    }
}
