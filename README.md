<h1 align="center">AndroidFinder</h1>

<p align="center">
  <strong>Turn an Android tablet into a real second screen for your Mac.</strong><br>
  Over a USB cable or Wi-Fi. Sharp text, touch and pen input, sound, no accounts.
</p>

<p align="center">
  <a href="https://github.com/MikeCoder96/AndroidFinder/actions/workflows/build.yml"><img src="https://github.com/MikeCoder96/AndroidFinder/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/MikeCoder96/AndroidFinder/releases/latest"><img src="https://img.shields.io/github/v/release/MikeCoder96/AndroidFinder?label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20silicon-black" alt="macOS 14 or later, Apple silicon">
  <img src="https://img.shields.io/badge/Android-10%2B-3DDC84" alt="Android 10 or later">
</p>

<p align="center">
  <a href="#getting-started">Getting started</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="#building-from-source">Building from source</a>
</p>

---

AndroidFinder makes macOS see your tablet as one more monitor. Drag windows onto it, arrange it in
System Settings like any display, and use the tablet's touchscreen and pen to work on it. It is made
of two small apps that talk directly to each other: a menu bar app on the Mac and a full-screen app on
the tablet. Nothing goes through a cloud service.

## Features

| | |
|---|---|
| **A genuine extended display** | Not mirroring: macOS gets a new screen with its own resolution and refresh rate (up to 120 Hz). Connect several tablets and each one becomes its own display. |
| **Readable text at full resolution** | Choose how big the Mac draws on the tablet, from 250 % to 100 %, just like "Larger Text / More Space" for a Mac screen. The picture always keeps the tablet's full resolution, so text stays sharp. |
| **Touch and pen** | Tap, drag, scroll and draw on the tablet to control the Mac. The Mac's pointer is drawn on the tablet as well. |
| **Sound on the tablet** | Optionally play the Mac's audio through the tablet's speakers (macOS 14.2 or later). |
| **USB without developer mode** | A cable connection uses Android's accessory mode: no USB debugging, no developer options. If USB debugging is on, `adb` works too, and the Mac app can download and update it for you. |
| **Wi-Fi with discovery** | Tablets on the same network are found automatically. A tablet connects over Wi-Fi only after you allow it on the Mac. |
| **Hardware video** | HEVC or H.264 encoded by the Mac's media engine, or AV1. Resolution, refresh rate, codec and quality are chosen on each tablet. |
| **Stays out of the way** | A menu bar icon with Connect / Disconnect, a Settings window with live statistics, and an optional Start at Login. |

## Getting started

### What you need

| | Requirement | Download |
|---|---|---|
| **Mac** | Apple silicon (M1 or later), macOS 14 Sonoma or later | `AndroidFinder-<version>.dmg` |
| **Tablet** | Android 10 or later | `AndroidFinder-<version>.apk` |

Both files are on the [latest release](https://github.com/MikeCoder96/AndroidFinder/releases/latest) page.

### 1. Install the Mac app

1. Open the disk image and drag **AndroidFinder** onto the Applications folder.
2. Open AndroidFinder from Applications. It lives in the menu bar (a small monitor icon) and has no
   Dock icon.
3. The first launch is blocked once, because the app is not notarized by Apple. Open
   **System Settings › Privacy & Security**, scroll down to the message about AndroidFinder and click
   **Open Anyway**.

### 2. Allow the two permissions

The first time a tablet connects, macOS asks for two permissions. Turn AndroidFinder on in both
lists, then quit the app from its menu bar icon and open it again:

| Permission | Where | Why AndroidFinder needs it |
|---|---|---|
| **Screen Recording** | Privacy & Security › Screen & System Audio Recording | to send the picture of the tablet's display to the tablet |
| **Accessibility** | Privacy & Security › Accessibility | to turn touches and pen strokes on the tablet into clicks and drags on the Mac |

### 3. Install the tablet app

Copy the APK to the tablet and open it (Android asks once to allow installing apps from your browser
or file manager). If an AndroidFinder build from elsewhere is already installed, uninstall it first.

### 4. Connect

Open AndroidFinder on the tablet, then either:

* **plug in a USB cable**: Android asks "Allow AndroidFinder to access your Mac?"; answer yes, or
* **join the same Wi-Fi** as the Mac: the Mac asks once whether this tablet may connect.

The tablet's screen appears as a new display on the Mac. Arrange it in
**System Settings › Displays** like any monitor.

## Text size

A 2560 × 1600 tablet shown pixel for pixel makes text tiny from a normal distance. AndroidFinder
therefore gives the tablet's display Retina-style modes: macOS draws everything larger, renders it at
twice the size, and the result is scaled to the tablet's exact resolution.

| Choice | Looks like (2560 × 1600 tablet) | |
|---|---|---|
| Largest (250 %) | 1024 × 640 | the biggest text, slightly softer |
| **Large, sharpest (200 %)** | 1280 × 800 | the default: exactly two pixels per point, like a Retina Mac |
| Medium (160 %) | 1600 × 1000 | |
| Small (133 %) | 1920 × 1200 | |
| Smallest, most space (100 %) | 2560 × 1600 | the native resolution, the smallest text |

Change it in the menu bar icon › **Settings… › Text size**, or in **System Settings › Displays**. It
applies immediately and is remembered.

## How it works

```mermaid
flowchart LR
    subgraph mac ["Mac: menu bar app"]
        direction TB
        VD["Virtual display"] --> CAP["ScreenCaptureKit capture"]
        CAP --> ENC["VideoToolbox HEVC / H.264<br>or SVT-AV1"]
        INJ["Input injection"]
    end
    subgraph tab ["Tablet: AndroidFinder app"]
        direction TB
        DEC["MediaCodec decoder"] --> GL["OpenGL renderer"]
        TOUCH["Touch and pen"]
    end
    ENC -- "video, pointer, sound" --> DEC
    TOUCH -- "input events" --> INJ
```

* The Mac app creates a virtual display (`CGVirtualDisplay`) at the size the tablet asks for, captures
  exactly that display with ScreenCaptureKit and encodes it in hardware.
* Frames travel over a single connection, a USB accessory link or TCP over Wi-Fi, together with the
  pointer's position and shape and, if enabled, sound. The tablet acknowledges every frame it
  decodes, which lets the Mac keep latency low without flooding a slow decoder.
* Touch and pen events travel back and are injected into macOS as clicks, drags, scrolls and tablet
  events.

The complete wire format is documented in [PROTOCOL.md](PROTOCOL.md).

## Privacy

* No account, no sign-in, no analytics, no cloud relay. The two apps talk only to each other, over
  your cable or your local network.
* The only internet access is optional: the Mac app downloads `adb` from Google (`dl.google.com`)
  when you click **Download adb…**, and then checks for its updates once a day.
* Logs stay on your Mac, in `~/Library/Logs/AndroidFinder`.

## Troubleshooting

| Problem | What to do |
|---|---|
| macOS says it cannot verify AndroidFinder | System Settings › Privacy & Security › **Open Anyway** (needed once). |
| The tablet shows no picture | Allow **Screen Recording** for AndroidFinder, then quit and reopen it from the menu bar icon. |
| Touch does nothing | Allow **Accessibility** for AndroidFinder, then quit and reopen it. |
| The tablet is not found over Wi-Fi | Both devices must be on the same network, with AndroidFinder open on the tablet. Networks that isolate devices from each other (guest or public Wi-Fi) block it; use a cable. |
| Text is too small or too big | Settings… › **Text size**. |
| Something else | Menu bar icon › **Show Log Files**: one log per launch, the newest has the latest date in its name. Crash reports are in `~/Library/Logs/DiagnosticReports` (files starting with `AndroidFinder`). |

Quit AndroidFinder from its menu bar icon rather than force-quitting it: a normal quit removes the
virtual display at once.

## Building from source

**Mac app**: Xcode command line tools and CMake (`brew install cmake`).

```sh
mac/packaging/make-dmg.sh     # builds mac/dist/AndroidFinder-<version>.dmg
mac/packaging/install.sh      # or: build and install to ~/Applications on this Mac
```

`make-dmg.sh` builds the SVT-AV1 encoder for the oldest supported macOS, creates a local self-signed
signing identity on first use (so macOS keeps the app's permissions across rebuilds), compiles the
app, and packages it in a styled disk image: the background is drawn by `dmg-background.swift` and
the window layout is written by [dmgbuild](https://github.com/dmgbuild/dmgbuild), installed
automatically into `mac/.build`. There is no Xcode project: `mac/build.sh` calls `swiftc` directly.

**Tablet app**: JDK 17, the Android SDK and Gradle 8.

```sh
gradle -p android assembleDebug   # android/app/build/outputs/apk/debug/app-debug.apk
gradle -p android testDebugUnitTest
```

## Continuous integration and releases

| Workflow | Runs | Does |
|---|---|---|
| [Build](.github/workflows/build.yml) | on every push and pull request | compiles the Mac app and the Android app, runs the Android unit tests |
| [Release](.github/workflows/release.yml) | by hand: Actions › Release › Run workflow | builds the signed disk image and APK and publishes them as release `v<version>` |

The version comes from `CFBundleShortVersionString` in `mac/Resources/Info.plist`; an existing release
is never replaced. Signing keys exist only as encrypted repository secrets:
`mac/packaging/release-signing.sh` creates them once, outside the repository, and uploads them.

## Repository layout

| Path | Contents |
|---|---|
| `mac/Sources` | the Mac app in Swift: virtual display, capture, encoders, transport, input, menu bar UI |
| `mac/packaging` | disk image, local install and uninstall, signing scripts |
| `android/app` | the tablet app in Java: decoder, renderer, input, USB and Wi-Fi links |
| `PROTOCOL.md` | the wire protocol between the two apps |
| `docs` | measurement notes and a ScreenCaptureKit report for Apple |
| `.github/workflows` | the Build and Release workflows |

## Limitations

* **Apple silicon only.** Intel Macs are not supported.
* **Not notarized.** Without a paid Apple Developer ID, the first launch needs Open Anyway.
* **Pen pressure and tilt are approximate.** macOS offers no public way to create a virtual pen
  tablet, so they are sent as tablet event fields that some apps use and others ignore. Position and
  clicks are exact.
* The virtual display relies on `CGVirtualDisplay`, a private macOS API, so a future macOS update
  could change its behaviour.
