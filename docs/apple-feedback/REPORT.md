# Feedback for Apple: ScreenCaptureKit skips ~60 ms of frames about once every 1–2 s

Ready to paste into Feedback Assistant. Attach `ScreenCaptureKitFrameGaps.swift` (in this folder) and,
if Feedback Assistant offers it, the sysdiagnose it collects.

---

**Title**

ScreenCaptureKit drops ~60 ms of frames every 1–2 s while the captured content updates at a steady 120 Hz

**Area / framework**

ScreenCaptureKit (SCStream), macOS

**Type**

Incorrect/Unexpected Behavior (performance: dropped frames)

**Description**

While on-screen content changes on every display refresh at 120 Hz, an `SCStream` capturing that display
regularly stops delivering frames for about 57–71 ms (7–8 refreshes), roughly once every one to two
seconds, and its delivered frame rate fluctuates between ~80 and ~119 fps. The content itself is
updated on every refresh with no gap (measured with the display's `CADisplayLink`). The dropped frames
are never delivered, so screen-sharing / remote-display apps show a visible hitch at that moment.

It happens on the built-in display (no external or virtual display attached) and equally on a virtual
display (CGVirtualDisplay, 2960×1848 @ 120 Hz) and when capturing at 60 fps. It is not caused by the
frame-rate cap (`minimumFrameInterval` is 1/240 s in the sample) and not by the sample's own processing
(the output handler only records a timestamp).

**Steps to reproduce**

1. Give Terminal Screen Recording permission (System Settings → Privacy & Security → Screen & System
   Audio Recording).
2. Build and run the attached single-file sample:
   ```
   swiftc -O ScreenCaptureKitFrameGaps.swift -o ScreenCaptureKitFrameGaps \
       -framework AppKit -framework QuartzCore -framework ScreenCaptureKit -framework CoreMedia
   ./ScreenCaptureKitFrameGaps 20
   ```
   It moves a square on the main display on every refresh (`CADisplayLink`, 120 Hz) and captures the
   same display with `SCStream` (NV12, full pixel size, `minimumFrameInterval` 1/240 s, `queueDepth` 8,
   `showsCursor` false). Every second it prints the refresh intervals of the animation and the intervals
   between complete frames delivered by ScreenCaptureKit.

**Expected result**

ScreenCaptureKit delivers a frame for (nearly) every refresh in which the content changed: ~120 fps,
no gaps much longer than one refresh (8.3 ms).

**Actual result**

The animation runs at a steady 120 fps; the capture delivers 80–119 fps and skips 57–71 ms about once
every one to two seconds. Output on the machine below (first second is warm-up):

```
macOS Version 27.0.1 (Build 26A434); capturing display 1 (3600x2338) for 20 s while animating it at 120 Hz
animation 120/s, gaps > 25 ms: 0, worst  13 ms   |   capture   119/s, gaps > 25 ms: 0, worst  14 ms
animation 120/s, gaps > 25 ms: 0, worst   9 ms   |   capture   110/s, gaps > 25 ms: 1, worst  60 ms
animation 120/s, gaps > 25 ms: 0, worst  12 ms   |   capture   112/s, gaps > 25 ms: 1, worst  57 ms
animation 120/s, gaps > 25 ms: 0, worst  13 ms   |   capture    99/s, gaps > 25 ms: 1, worst  57 ms
animation 120/s, gaps > 25 ms: 0, worst  12 ms   |   capture    86/s, gaps > 25 ms: 1, worst  62 ms
animation 120/s, gaps > 25 ms: 0, worst  13 ms   |   capture    84/s, gaps > 25 ms: 1, worst  59 ms
animation 121/s, gaps > 25 ms: 0, worst  13 ms   |   capture    88/s, gaps > 25 ms: 1, worst  57 ms
animation 120/s, gaps > 25 ms: 0, worst  14 ms   |   capture    81/s, gaps > 25 ms: 1, worst  59 ms
animation 120/s, gaps > 25 ms: 0, worst  13 ms   |   capture    80/s, gaps > 25 ms: 1, worst  58 ms
--- total over 20 s
animation  2635 intervals,   3 gaps > 25 ms, worst 35 ms
capture    2110 intervals,  10 gaps > 25 ms, worst 71 ms
```

Other measurements on the same machine (same method, content drawn at 120 Hz, 15 s each):

| Captured display | Delivered | Gaps > 25 ms | Worst |
|---|---|---|---|
| Built-in, 1800×1169 pt | 110 fps | 15 | 66 ms |
| Virtual display 2960×1848 @ 120 Hz | 101–107 fps | 14–18 | 59–67 ms |
| Same, `minimumFrameInterval` 1/120 s | 95 fps | 20 | 69 ms |

**Environment**

- MacBook Pro (M1 Pro), macOS 27.0.1 (26A434)
- Built-in ProMotion display at 120 Hz; also reproduced with a CGVirtualDisplay at 120 Hz
- Running on battery and on power

**Impact**

Remote-display, screen-sharing and streaming apps built on ScreenCaptureKit show a visible stutter about
once a second during any motion (dragging windows, scrolling, video), even though the system composes
every frame on time.
