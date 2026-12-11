# AV1 mode — extended desktop over AV1

AV1 runs as a **mode of the SuperDisplay host binary**, so it inherits the product's virtual display,
ScreenCaptureKit window composition, and `CGEvent` input injection. Only the codec and wire format
differ from the H.264 product in [`_host/`](../_host/).

It needs its own tablet app because the purchased SuperDisplay app hardcodes
`MediaCodec.createDecoderByType("video/avc")`. That receiver lives in `android/` here.

```sh
# tablet
adb install -r android/app/build/outputs/apk/debug/app-debug.apk   # open "SuperDisplay AV1 Receiver"

# mac
cd _host && ./build.sh
./SuperDisplayHost.app/Contents/MacOS/SuperDisplayHost --av1 --transport usb --width 1920 --height 1200 --fps 10
```

Verified on the SM-X900: the extended desktop renders with real macOS application windows, and a
tablet tap moves the Mac cursor onto the virtual display.

Use the H.264 product when you want the shipped menu-bar app and the lowest latency; use AV1 when
you want the higher-resolution stream and can run the separate receiver.

## Protocol

The tablet receiver listens on TCP `1450`; the host connects through
`adb forward tcp:1456 tcp:1450`. The host writes:

```text
8 bytes   SDAV1\0\0\1
u32       width (little endian)
u32       height
u32       fps
repeat:
  u32     AV1 access-unit length
  u64     presentation timestamp in microseconds
  u32     sequence number
  bytes   AV1 OBUs (one IVF frame with its IVF header removed)
```

The receiver returns the 4-byte sequence number after queueing each access unit, which paces the
stream.

Touch travels the other way on a second socket, delivered by `adb reverse tcp:1451 tcp:1451` to the
host's listener on `127.0.0.1:1451`. Packets are a fixed 8 bytes:

```text
u8  magic 0xA1
u8  kind  1 = touch
u8  phase 1 = down/move, 0 = up
u8  pointer id
u16 x normalised 0…32767 (little endian)
u16 y normalised 0…32767 (little endian)
```

The host maps those normalised coordinates onto `CGDisplayBounds` of the virtual display.

## Build and run

The Android app requires API 35, AGP 8.7.3 and Java 17:

```sh
cd _av1/android
JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home \
  ANDROID_SDK_ROOT=/opt/homebrew/share/android-commandlinetools \
  gradle :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Open **SuperDisplay AV1 Receiver** on the tablet. It listens automatically, runs immersive
fullscreen with no app chrome, and streams touch back to the Mac.

Build the macOS side (AV1 is now a mode of the product binary, so it inherits the bundle's TCC
identity — that is what makes ScreenCaptureKit window composition work):

```sh
cd _host && ./build.sh
```

Run over USB:

```sh
_host/SuperDisplayHost.app/Contents/MacOS/SuperDisplayHost \
  --av1 --transport usb --width 1920 --height 1200 --fps 10
```

The host establishes two tunnels and reuses the product's engine:

| Leg | Tunnel | Purpose |
|---|---|---|
| video | `adb forward tcp:1456 tcp:1450` | host → tablet AV1 receiver |
| input | `adb reverse tcp:1451 tcp:1451` | tablet touch → host injector |

Both are removed on exit.

### What this mode reuses

* `CGVirtualDisplay` — the same fabricated extended monitor as the H.264 product.
* **ScreenCaptureKit** — the same capture path, which composites real application windows.
* `InputInjector` — the same `CGEvent` injection, so tablet touch moves the Mac cursor and clicks.

Only the codec and the wire format differ.

### Verified on the SM-X900

| Check | Result |
|---|---|
| Extended desktop with a real macOS window (TextEdit) on the tablet | yes |
| AV1 decode (`c2.android.av1-dav1d.decoder`) | yes |
| Sustained rate under motion, 1920×1200 | **55–59 fps** (SCK caps at 60) |
| Idle rate on a static desktop | ~10/s — ScreenCaptureKit is change-driven, so this is expected |
| Send → tablet ACK | avg **6.5 ms**, p50 5.8 ms, p95 9.6 ms |
| Tablet tap → Mac cursor | lands exactly on the mapped point |
| 1920×1200 / 2560×1600 / 2960×1848 | all decode; the tablet decoder sets the usable rate |

#### Pointer handling

ScreenCaptureKit's own cursor compositing is **off**. On a `CGVirtualDisplay` it keeps painting the
arrow at the display edge whenever the cursor is really on another screen, which looked like a stuck
pointer. The host stamps its own arrow from the live global cursor position instead:

* arrow appears only while the pointer is actually inside the tablet's desktop;
* moving only the mouse still updates the tablet (capture is change-driven, so the render tick
  re-sends when the pointer moved even if the screen did not);
* leaving the display emits a short burst of clean frames so the arrow is erased, not left behind.

#### Quality vs frame rate

SVT-AV1 warns that presets ≥ 10 are automation-grade ("visual artifacts may occur"), which is exactly
what fast presets produced on gradients. The shipped default is therefore **preset 9 at CRF 30**
(quality), measured at ~30 fps under continuous motion at 1920×1200. `--preset 12 --crf 24` raises
that to ~55–59 fps with slightly more compression shortcuts; both are exposed as flags.


#### Why it was slow, and what fixed it

Three separate causes, each measured:

1. **Random-access AV1 with B-frames and lookahead** buffered frames before emitting anything.
   `-svtav1-params pred-struct=1:lookahead=0` switches to low-delay P; `-g` is now 1 second.
2. **A 10 fps default** — the pipeline sustains far more, so the default was the ceiling.
   Default is now `--fps 60`.
3. **A fixed-cadence pacer** wasted up to one tick per frame. Frames are now produced by a render
   tick that reads the newest capture and the live pointer, so nothing waits on a stale schedule.

Encoder headroom at the fast presets is large (`libsvtav1` preset 13 measures ~128 fps standalone at
1920×1200), so the remaining cost is per-frame copy/convert plus the quality preset chosen.

### Options

| Flag | Default | Meaning |
|---|---|---|
| `--av1` | — | select AV1 mode |
| `--transport usb\|wifi\|auto` | `usb` | USB uses the adb tunnels above |
| `<tablet-ip>` | — | required for Wi-Fi; the tablet listens on 1450 |
| `--width` / `--height` | 1920×1200 | even values; the virtual monitor is created at this size |
| `--fps` | 60 | capture/encode target; the pipeline measured 55–59 fps at 1920×1200 |
| `--crf` | 32 | libsvtav1 quality |
| `--preset` | 13 | libsvtav1 speed |
| `--video-port` / `--input-port` | 1450 / 1451 | tablet video port / host input port |
| `--usb-port` | 1456 | local port for the video forward |
| `--seconds` | 0 (until stopped) | run duration |
| `--no-inject` | off | stream video without injecting touch |

Requires Screen Recording (capture) and Accessibility (injection) for `SuperDisplayHost.app`.

## Use the H.264 product instead

```sh
_host/packaging/install.sh      # once: menu-bar app + LaunchAgent
```

Then open **SuperDisplay** on the tablet and press **Connect** in the SuperDisplayHost menu-bar item.
That path is the shipped, interactive product over H.264; the AV1 mode above trades codec for a
separate receiver app.

