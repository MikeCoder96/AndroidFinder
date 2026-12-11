package com.androidfinder.tablet;

import android.graphics.Rect;
import android.os.Handler;
import android.os.Looper;
import android.view.Choreographer;
import android.view.HapticFeedbackConstants;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.VelocityTracker;
import android.view.ViewConfiguration;
import android.widget.OverScroller;

/**
 * Turns finger gestures, S Pen and external mouse events on the stream view into MOUSE / SCROLL /
 * PEN messages. Coordinates are normalised (0…65535) over the video content rectangle; scroll
 * deltas are in stream pixels. UI thread only.
 */
final class InputHandler {
    interface Out {
        void send(byte[] message);
    }

    private enum Finger { IDLE, PENDING, DRAG, LONG_PRESSED, TWO_PENDING, SCROLL, IGNORE }

    private enum Tool { NONE, FINGER, PEN, MOUSE }

    private static final float WHEEL_PIXELS_PER_NOTCH = 40f;
    private static final long PEN_EXIT_DELAY_MS = 80;

    private final StreamLayout view;
    private final Out out;
    private final InkLayer ink;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final int touchSlop;
    private final int longPressTimeout;
    private final int twoFingerTapTimeout;
    private final int minFling, maxFling;
    private final OverScroller scroller;

    private Tool gestureTool = Tool.NONE;

    // Finger gesture state.
    private Finger finger = Finger.IDLE;
    private int primaryId;
    private float downX, downY;
    private long twoDownTime;
    private float startCx, startCy, lastCx, lastCy;
    private float remX, remY;
    private VelocityTracker velocity;
    private boolean momentum;
    private int flingX, flingY;

    // Pen state.
    private boolean penInRange;
    private float penX, penY;

    // Wheel fractional remainder.
    private float wheelRemX, wheelRemY;

    InputHandler(StreamLayout view, Out out, InkLayer ink) {
        this.view = view;
        this.out = out;
        this.ink = ink;
        ViewConfiguration vc = ViewConfiguration.get(view.getContext());
        touchSlop = vc.getScaledTouchSlop();
        longPressTimeout = ViewConfiguration.getLongPressTimeout();
        twoFingerTapTimeout = Math.max(ViewConfiguration.getDoubleTapTimeout(), 250);
        minFling = vc.getScaledMinimumFlingVelocity();
        maxFling = vc.getScaledMaximumFlingVelocity();
        scroller = new OverScroller(view.getContext());
    }

    /** Stop any in-progress gesture/momentum (e.g. when the stream view goes away). */
    void cancel() {
        ui.removeCallbacks(longPress);
        stopMomentum();
        if (finger == Finger.DRAG) send(Protocol.mouse(Protocol.MOUSE_UP, Protocol.BUTTON_LEFT, nx(downX), ny(downY)));
        finger = Finger.IDLE;
        gestureTool = Tool.NONE;
        if (penInRange) penExit.run();
    }

    // ---------------------------------------------------------------- dispatch

    boolean onTouch(MotionEvent ev) {
        int action = ev.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) gestureTool = classify(ev, 0);
        switch (gestureTool) {
            case PEN:
                pen(ev);
                break;
            case MOUSE:
                if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_MOVE) {
                    send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx(ev.getX()), ny(ev.getY())));
                }
                break;
            case FINGER:
                if (penInRange) break; // palm rejection while the S Pen is near
                finger(ev);
                break;
            default:
                break;
        }
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) gestureTool = Tool.NONE;
        return true;
    }

    boolean onGenericMotion(MotionEvent ev) {
        if (!ev.isFromSource(InputDevice.SOURCE_CLASS_POINTER)) return false;
        Tool tool = classify(ev, 0);
        int action = ev.getActionMasked();
        if (tool == Tool.PEN) {
            switch (action) {
                case MotionEvent.ACTION_HOVER_ENTER:
                case MotionEvent.ACTION_HOVER_MOVE:
                case MotionEvent.ACTION_BUTTON_PRESS:
                case MotionEvent.ACTION_BUTTON_RELEASE:
                    ui.removeCallbacks(penExit);
                    penInRange = true;
                    sendPenSamples(ev, 0, penFlags(ev, 0, false));
                    return true;
                case MotionEvent.ACTION_HOVER_EXIT:
                    // A HOVER_EXIT also precedes every pen-down; only report "left proximity"
                    // if no contact follows shortly.
                    penX = ev.getX();
                    penY = ev.getY();
                    ui.removeCallbacks(penExit);
                    ui.postDelayed(penExit, PEN_EXIT_DELAY_MS);
                    return true;
                default:
                    return true;
            }
        }
        if (tool == Tool.MOUSE) {
            switch (action) {
                case MotionEvent.ACTION_HOVER_ENTER:
                case MotionEvent.ACTION_HOVER_MOVE:
                    send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx(ev.getX()), ny(ev.getY())));
                    return true;
                case MotionEvent.ACTION_BUTTON_PRESS:
                case MotionEvent.ACTION_BUTTON_RELEASE: {
                    int button = mouseButton(ev.getActionButton());
                    if (button < 0) return true;
                    int x = nx(ev.getX()), y = ny(ev.getY());
                    send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, x, y));
                    send(Protocol.mouse(action == MotionEvent.ACTION_BUTTON_PRESS
                            ? Protocol.MOUSE_DOWN : Protocol.MOUSE_UP, button, x, y));
                    return true;
                }
                case MotionEvent.ACTION_SCROLL: {
                    // Wheel up (VSCROLL > 0) behaves like a finger moving down; wheel right
                    // (HSCROLL > 0) like a finger moving left.
                    wheelRemX += -ev.getAxisValue(MotionEvent.AXIS_HSCROLL) * WHEEL_PIXELS_PER_NOTCH;
                    wheelRemY += ev.getAxisValue(MotionEvent.AXIS_VSCROLL) * WHEEL_PIXELS_PER_NOTCH;
                    int dx = (int) wheelRemX, dy = (int) wheelRemY;
                    wheelRemX -= dx;
                    wheelRemY -= dy;
                    if (dx != 0 || dy != 0) send(Protocol.scroll(dx, dy, Protocol.PHASE_DISCRETE));
                    return true;
                }
                default:
                    return true;
            }
        }
        return false;
    }

    private static Tool classify(MotionEvent ev, int index) {
        int t = ev.getToolType(index);
        if (t == MotionEvent.TOOL_TYPE_STYLUS || t == MotionEvent.TOOL_TYPE_ERASER) return Tool.PEN;
        if (t == MotionEvent.TOOL_TYPE_MOUSE || ev.isFromSource(InputDevice.SOURCE_MOUSE)) return Tool.MOUSE;
        if (t == MotionEvent.TOOL_TYPE_FINGER) return Tool.FINGER;
        return Tool.NONE;
    }

    private static int mouseButton(int actionButton) {
        switch (actionButton) {
            case MotionEvent.BUTTON_PRIMARY: return Protocol.BUTTON_LEFT;
            case MotionEvent.BUTTON_SECONDARY: return Protocol.BUTTON_RIGHT;
            case MotionEvent.BUTTON_TERTIARY: return Protocol.BUTTON_MIDDLE;
            default: return -1;
        }
    }

    // ---------------------------------------------------------------- fingers

    private void finger(MotionEvent ev) {
        int action = ev.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            stopMomentum();
            if (velocity == null) velocity = VelocityTracker.obtain();
            velocity.clear();
        }
        if (velocity != null) velocity.addMovement(ev);

        switch (action) {
            case MotionEvent.ACTION_DOWN:
                finger = Finger.PENDING;
                primaryId = ev.getPointerId(0);
                downX = ev.getX();
                downY = ev.getY();
                ui.postDelayed(longPress, longPressTimeout);
                break;

            case MotionEvent.ACTION_POINTER_DOWN:
                if (finger == Finger.PENDING) {
                    ui.removeCallbacks(longPress);
                    if (ev.getPointerCount() == 2) {
                        finger = Finger.TWO_PENDING;
                        twoDownTime = ev.getEventTime();
                        centroid(ev, -1);
                        startCx = lastCx = cx;
                        startCy = lastCy = cy;
                    } else {
                        finger = Finger.IGNORE;
                    }
                } else if (finger == Finger.TWO_PENDING) {
                    finger = Finger.IGNORE;
                } else if (finger == Finger.SCROLL) {
                    centroid(ev, -1); // re-baseline so the centroid jump is not a scroll
                    lastCx = cx;
                    lastCy = cy;
                }
                break;

            case MotionEvent.ACTION_MOVE:
                onFingerMove(ev);
                break;

            case MotionEvent.ACTION_POINTER_UP: {
                int upIndex = ev.getActionIndex();
                if (finger == Finger.TWO_PENDING) {
                    if (ev.getEventTime() - twoDownTime <= twoFingerTapTimeout) {
                        centroid(ev, -1);
                        click(cx, cy, Protocol.BUTTON_RIGHT);
                    }
                    finger = Finger.IGNORE;
                } else if (finger == Finger.SCROLL) {
                    if (ev.getPointerCount() - 1 >= 2) {
                        centroid(ev, upIndex);
                        lastCx = cx;
                        lastCy = cy;
                    } else {
                        endScroll(ev, true);
                        finger = Finger.IGNORE;
                    }
                } else if (finger == Finger.DRAG && ev.getPointerId(upIndex) == primaryId) {
                    send(Protocol.mouse(Protocol.MOUSE_UP, Protocol.BUTTON_LEFT,
                            nx(ev.getX(upIndex)), ny(ev.getY(upIndex))));
                    finger = Finger.IGNORE;
                }
                break;
            }

            case MotionEvent.ACTION_UP:
                ui.removeCallbacks(longPress);
                if (finger == Finger.PENDING) {
                    click(downX, downY, Protocol.BUTTON_LEFT);
                } else if (finger == Finger.DRAG) {
                    onFingerMove(ev);
                    send(Protocol.mouse(Protocol.MOUSE_UP, Protocol.BUTTON_LEFT, nx(ev.getX()), ny(ev.getY())));
                } else if (finger == Finger.SCROLL) {
                    endScroll(ev, true);
                }
                finger = Finger.IDLE;
                break;

            case MotionEvent.ACTION_CANCEL:
                ui.removeCallbacks(longPress);
                if (finger == Finger.DRAG) {
                    send(Protocol.mouse(Protocol.MOUSE_UP, Protocol.BUTTON_LEFT, nx(ev.getX()), ny(ev.getY())));
                } else if (finger == Finger.SCROLL) {
                    endScroll(ev, false);
                }
                finger = Finger.IDLE;
                break;

            default:
                break;
        }
    }

    private void onFingerMove(MotionEvent ev) {
        switch (finger) {
            case PENDING: {
                int i = ev.findPointerIndex(primaryId);
                if (i < 0) return;
                if (Math.hypot(ev.getX(i) - downX, ev.getY(i) - downY) <= touchSlop) return;
                ui.removeCallbacks(longPress);
                finger = Finger.DRAG;
                int x = nx(downX), y = ny(downY);
                send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, x, y));
                send(Protocol.mouse(Protocol.MOUSE_DOWN, Protocol.BUTTON_LEFT, x, y));
                sendDragMoves(ev, i);
                break;
            }
            case DRAG: {
                int i = ev.findPointerIndex(primaryId);
                if (i >= 0) sendDragMoves(ev, i);
                break;
            }
            case TWO_PENDING: {
                centroid(ev, -1);
                if (Math.hypot(cx - startCx, cy - startCy) <= touchSlop) return;
                finger = Finger.SCROLL;
                // Point at the fingers first so the Mac scrolls the view under them.
                send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx(cx), ny(cy)));
                remX = remY = 0;
                sendScroll(cx - startCx, cy - startCy, Protocol.PHASE_BEGAN, true);
                lastCx = cx;
                lastCy = cy;
                break;
            }
            case SCROLL: {
                centroid(ev, -1);
                sendScroll(cx - lastCx, cy - lastCy, Protocol.PHASE_CHANGED, false);
                lastCx = cx;
                lastCy = cy;
                break;
            }
            default:
                break;
        }
    }

    private void sendDragMoves(MotionEvent ev, int i) {
        for (int h = 0; h < ev.getHistorySize(); h++) {
            send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx(ev.getHistoricalX(i, h)), ny(ev.getHistoricalY(i, h))));
        }
        send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx(ev.getX(i)), ny(ev.getY(i))));
    }

    private void click(float x, float y, int button) {
        int nx = nx(x), ny = ny(y);
        send(Protocol.mouse(Protocol.MOUSE_MOVE, 0, nx, ny));
        send(Protocol.mouse(Protocol.MOUSE_DOWN, button, nx, ny));
        send(Protocol.mouse(Protocol.MOUSE_UP, button, nx, ny));
    }

    private final Runnable longPress = () -> {
        if (finger != Finger.PENDING) return;
        finger = Finger.LONG_PRESSED;
        InputHandler.this.view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
        click(downX, downY, Protocol.BUTTON_RIGHT);
    };

    // Centroid output (avoids allocation).
    private float cx, cy;

    private void centroid(MotionEvent ev, int skipIndex) {
        float sx = 0, sy = 0;
        int n = 0;
        for (int i = 0; i < ev.getPointerCount(); i++) {
            if (i == skipIndex) continue;
            sx += ev.getX(i);
            sy += ev.getY(i);
            n++;
        }
        if (n > 0) {
            cx = sx / n;
            cy = sy / n;
        }
    }

    /** View-pixel delta → stream-pixel SCROLL, keeping the fractional remainder. */
    private void sendScroll(float dxView, float dyView, int phase, boolean always) {
        float scale = streamScale();
        remX += dxView * scale;
        remY += dyView * scale;
        int dx = (int) remX, dy = (int) remY;
        remX -= dx;
        remY -= dy;
        if (always || dx != 0 || dy != 0) send(Protocol.scroll(dx, dy, phase));
    }

    private void endScroll(MotionEvent ev, boolean allowFling) {
        send(Protocol.scroll(0, 0, Protocol.PHASE_ENDED));
        if (!allowFling || velocity == null) return;
        velocity.computeCurrentVelocity(1000, maxFling);
        float vx = 0, vy = 0;
        int n = ev.getPointerCount();
        for (int i = 0; i < n; i++) {
            vx += velocity.getXVelocity(ev.getPointerId(i));
            vy += velocity.getYVelocity(ev.getPointerId(i));
        }
        vx /= n;
        vy /= n;
        if (Math.hypot(vx, vy) < minFling) return;
        scroller.fling(0, 0, Math.round(vx), Math.round(vy),
                Integer.MIN_VALUE, Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE);
        momentum = true;
        flingX = flingY = 0;
        remX = remY = 0;
        Choreographer.getInstance().postFrameCallback(flingFrame);
    }

    private final Choreographer.FrameCallback flingFrame = new Choreographer.FrameCallback() {
        @Override
        public void doFrame(long frameTimeNanos) {
            if (!momentum) return;
            boolean more = scroller.computeScrollOffset();
            int x = scroller.getCurrX(), y = scroller.getCurrY();
            sendScroll(x - flingX, y - flingY, Protocol.PHASE_MOMENTUM, false);
            flingX = x;
            flingY = y;
            if (more && !scroller.isFinished()) {
                Choreographer.getInstance().postFrameCallback(this);
            } else {
                momentum = false;
                send(Protocol.scroll(0, 0, Protocol.PHASE_MOMENTUM_ENDED));
            }
        }
    };

    private void stopMomentum() {
        if (!momentum) return;
        momentum = false;
        scroller.forceFinished(true);
        Choreographer.getInstance().removeFrameCallback(flingFrame);
        send(Protocol.scroll(0, 0, Protocol.PHASE_MOMENTUM_ENDED));
    }

    // ---------------------------------------------------------------- pen

    private void pen(MotionEvent ev) {
        int i = penIndex(ev);
        int action = ev.getActionMasked();
        switch (action) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN:
            case MotionEvent.ACTION_MOVE:
                // Each stylus sample as it arrives instead of vsync-batched: earlier PEN
                // messages and ink.
                if (action == MotionEvent.ACTION_DOWN) view.requestUnbufferedDispatch(ev);
                ui.removeCallbacks(penExit);
                penInRange = true;
                int flags = penFlags(ev, i, true);
                if ((flags & (Protocol.PEN_ERASER | Protocol.PEN_BARREL)) == 0) {
                    Rect c = view.contentRect();
                    ink.add(ev, i, c.left, c.top, action != MotionEvent.ACTION_MOVE);
                }
                sendPenSamples(ev, i, flags);
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:
                if (action == MotionEvent.ACTION_POINTER_UP && ev.getActionIndex() != i) break;
                penX = ev.getX(i);
                penY = ev.getY(i);
                send(Protocol.pen(penFlags(ev, i, false), nx(penX), ny(penY), 0,
                        tiltX(ev, i, -1), tiltY(ev, i, -1)));
                // Hover events normally follow; if not, report leaving proximity.
                ui.removeCallbacks(penExit);
                ui.postDelayed(penExit, 400);
                break;
            case MotionEvent.ACTION_CANCEL:
                penX = ev.getX(i);
                penY = ev.getY(i);
                ui.removeCallbacks(penExit);
                penExit.run();
                break;
            default:
                break;
        }
    }

    private final Runnable penExit = () -> {
        penInRange = false;
        send(Protocol.pen(0, nx(penX), ny(penY), 0, 0, 0));
    };

    private static int penIndex(MotionEvent ev) {
        for (int i = 0; i < ev.getPointerCount(); i++) {
            int t = ev.getToolType(i);
            if (t == MotionEvent.TOOL_TYPE_STYLUS || t == MotionEvent.TOOL_TYPE_ERASER) return i;
        }
        return 0;
    }

    private static int penFlags(MotionEvent ev, int i, boolean contact) {
        int flags = Protocol.PEN_IN_RANGE;
        if (contact) flags |= Protocol.PEN_CONTACT;
        if ((ev.getButtonState() & (MotionEvent.BUTTON_STYLUS_PRIMARY | MotionEvent.BUTTON_STYLUS_SECONDARY)) != 0) {
            flags |= Protocol.PEN_BARREL;
        }
        if (ev.getToolType(i) == MotionEvent.TOOL_TYPE_ERASER) flags |= Protocol.PEN_ERASER;
        return flags;
    }

    private void sendPenSamples(MotionEvent ev, int i, int flags) {
        boolean contact = (flags & Protocol.PEN_CONTACT) != 0;
        for (int h = 0; h < ev.getHistorySize(); h++) {
            float p = contact ? ev.getHistoricalPressure(i, h) : 0;
            send(Protocol.pen(flags, nx(ev.getHistoricalX(i, h)), ny(ev.getHistoricalY(i, h)),
                    pressure(p), tiltX(ev, i, h), tiltY(ev, i, h)));
        }
        penX = ev.getX(i);
        penY = ev.getY(i);
        send(Protocol.pen(flags, nx(penX), ny(penY), pressure(contact ? ev.getPressure(i) : 0),
                tiltX(ev, i, -1), tiltY(ev, i, -1)));
    }

    private static int pressure(float p) {
        return Math.max(0, Math.min(65535, Math.round(p * 65535f)));
    }

    private static float axis(MotionEvent ev, int axis, int i, int h) {
        return h < 0 ? ev.getAxisValue(axis, i) : ev.getHistoricalAxisValue(axis, i, h);
    }

    /**
     * AXIS_TILT is the angle from the surface normal, AXIS_ORIENTATION the direction the stylus
     * leans (0 = toward the top of the screen, +π/2 = right). Project onto the X/Y planes.
     */
    private static int tiltX(MotionEvent ev, int i, int h) {
        double t = Math.min(axis(ev, MotionEvent.AXIS_TILT, i, h), Math.toRadians(89.9));
        double o = axis(ev, MotionEvent.AXIS_ORIENTATION, i, h);
        return clampTilt(Math.toDegrees(Math.atan(Math.tan(t) * Math.sin(o))));
    }

    private static int tiltY(MotionEvent ev, int i, int h) {
        double t = Math.min(axis(ev, MotionEvent.AXIS_TILT, i, h), Math.toRadians(89.9));
        double o = axis(ev, MotionEvent.AXIS_ORIENTATION, i, h);
        return clampTilt(Math.toDegrees(Math.atan(Math.tan(t) * -Math.cos(o))));
    }

    private static int clampTilt(double degrees) {
        return (int) Math.max(-9000, Math.min(9000, Math.round(degrees * 100)));
    }

    // ---------------------------------------------------------------- helpers

    private float streamScale() {
        Rect c = view.contentRect();
        return c.width() > 0 ? view.streamWidth() / (float) c.width() : 1f;
    }

    private int nx(float x) {
        Rect c = view.contentRect();
        if (c.width() <= 0) return 0;
        return Math.max(0, Math.min(65535, Math.round((x - c.left) * 65535f / c.width())));
    }

    private int ny(float y) {
        Rect c = view.contentRect();
        if (c.height() <= 0) return 0;
        return Math.max(0, Math.min(65535, Math.round((y - c.top) * 65535f / c.height())));
    }

    private void send(byte[] message) {
        out.send(message);
    }
}
