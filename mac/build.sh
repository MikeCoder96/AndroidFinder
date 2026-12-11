#!/bin/bash
# Build AndroidFinder for macOS: ./AndroidFinder.app
#   Contents/MacOS/AndroidFinder     no arguments (or --gui): the menu-bar app; with CLI arguments a
#   Contents/Info.plist              single engine run in the terminal (tests, diagnostics)
#   Contents/Resources/AppIcon.icns
#   Contents/Frameworks/libSvtAv1Enc.4.dylib
# No Xcode project, no entitlements, no private frameworks.
set -euo pipefail
cd "$(dirname "$0")"

APP="AndroidFinder.app"
BIN_NAME="AndroidFinder"

echo "== toolchain =="
echo "swiftc: $(xcrun --find swiftc)"
swiftc --version

echo
echo "== bundle layout =="
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp Resources/Info.plist "$APP/Contents/Info.plist"
echo "wrote $APP/Contents/Info.plist (CFBundleIdentifier $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist"))"

# SVT-AV1 (the software AV1 encoder). Linked from Homebrew at build time and copied
# into Contents/Frameworks so the installed app does not depend on Homebrew at run time.
# SVT_PREFIX overrides the location: packaging/make-dmg.sh points it at a copy built for the oldest
# supported macOS, because Homebrew's bottle only loads on the macOS it was installed on.
SVT_PREFIX="${SVT_PREFIX:-$(brew --prefix svt-av1 2>/dev/null || echo /opt/homebrew/opt/svt-av1)}"
SVT_DYLIB="$SVT_PREFIX/lib/libSvtAv1Enc.4.dylib"
if [ ! -f "$SVT_DYLIB" ] || [ ! -f "$SVT_PREFIX/include/svt-av1/EbSvtAv1Enc.h" ]; then
  echo "error: SVT-AV1 not found at $SVT_PREFIX (brew install svt-av1)" >&2
  exit 1
fi
cp -f "$SVT_DYLIB" "$APP/Contents/Frameworks/libSvtAv1Enc.4.dylib"
chmod u+w "$APP/Contents/Frameworks/libSvtAv1Enc.4.dylib"
install_name_tool -id @rpath/libSvtAv1Enc.4.dylib "$APP/Contents/Frameworks/libSvtAv1Enc.4.dylib"

# The oldest macOS the app runs on, from Info.plist (without -target swiftc targets this Mac's macOS).
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"

echo
echo "== building Sources/*.swift -> $APP/Contents/MacOS/$BIN_NAME (macOS $MIN_MACOS+) =="
set -x
xcrun swiftc \
  -O \
  -target "arm64-apple-macos$MIN_MACOS" \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=minimal \
  -import-objc-header Sources/SVTBridge.h \
  -I "$SVT_PREFIX/include" \
  -L "$APP/Contents/Frameworks" -lSvtAv1Enc.4 \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework Foundation \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  -framework ScreenCaptureKit \
  -framework ApplicationServices \
  -framework AppKit \
  -framework Network \
  -framework IOKit \
  -framework IOUSBHost \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework ServiceManagement \
  -framework Security \
  -framework CryptoKit \
  -o "$APP/Contents/MacOS/$BIN_NAME" \
  Sources/Logger.swift \
  Sources/Socket.swift \
  Sources/AccessoryLink.swift \
  Sources/Transport.swift \
  Sources/VirtualDisplay.swift \
  Sources/AV1Encoder.swift \
  Sources/VTEncoder.swift \
  Sources/StreamHost.swift \
  Sources/DeviceManager.swift \
  Sources/SystemMonitor.swift \
  Sources/TabletSpeaker.swift \
  Sources/DisplayPacer.swift \
  Sources/Injector.swift \
  Sources/AdbTools.swift \
  Sources/GUISupport.swift \
  Sources/GUI.swift \
  Sources/Main.swift
set +x

# App icon. Trivial to generate with AppKit offscreen rendering + iconutil; non-fatal if either tool
# is unavailable, because the app runs fine without a custom icon.
echo
echo "== app icon =="
ICON_TMP="$(mktemp -d)"
ICONSET="$ICON_TMP/AppIcon.iconset"
cat > "$ICON_TMP/make_icon.swift" <<'SWIFT'
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func drawIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let rect = NSRect(x: 0, y: 0, width: s, height: s)

    // Rounded background with a subtle vertical gradient.
    let bg = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.06, dy: s * 0.06),
                          xRadius: s * 0.20, yRadius: s * 0.20)
    let grad = NSGradient(colors: [NSColor(calibratedRed: 0.13, green: 0.16, blue: 0.22, alpha: 1),
                                   NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.10, alpha: 1)])!
    grad.draw(in: bg, angle: -90)

    // A display glyph with a stand, mirroring the menu-bar template.
    NSColor.white.set()
    let body = NSBezierPath(roundedRect: NSRect(x: s * 0.20, y: s * 0.40, width: s * 0.60, height: s * 0.42),
                            xRadius: s * 0.06, yRadius: s * 0.06)
    body.lineWidth = s * 0.045
    body.stroke()
    let stem = NSBezierPath()
    stem.move(to: NSPoint(x: s * 0.50, y: s * 0.40))
    stem.line(to: NSPoint(x: s * 0.50, y: s * 0.26))
    stem.lineWidth = s * 0.045
    stem.stroke()
    let base = NSBezierPath(roundedRect: NSRect(x: s * 0.33, y: s * 0.19, width: s * 0.34, height: s * 0.06),
                            xRadius: s * 0.03, yRadius: s * 0.03)
    base.fill()
    // Status LED.
    let led = NSBezierPath(ovalIn: NSRect(x: s * 0.63, y: s * 0.47, width: s * 0.16, height: s * 0.16))
    NSColor(calibratedRed: 0.36, green: 0.78, blue: 0.98, alpha: 1).setFill()
    led.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let variants: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"), (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"), (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"), (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]
for (size, name) in variants {
    guard let data = drawIcon(size: size) else { continue }
    try? data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
}
SWIFT
if xcrun swift "$ICON_TMP/make_icon.swift" "$ICONSET" \
   && iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"; then
  echo "icon: $APP/Contents/Resources/AppIcon.icns"
else
  echo "icon: generation skipped (app runs without a custom icon)"
fi
rm -rf "$ICON_TMP"

# Signing identity: the local certificate from packaging/signing-identity.sh when it exists. macOS
# binds Screen Recording / Accessibility to the signature; with a certificate that identity is
# "bundle id + certificate" and survives rebuilds. Ad-hoc (no certificate) is the fallback, but
# then every rebuild is a new app to macOS and the permissions must be granted again.
SIGN_ID="AndroidFinder Local Signing"
if ! security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
  echo "note: no \"$SIGN_ID\" certificate (run packaging/signing-identity.sh); signing ad-hoc"
  SIGN_ID="-"
fi
echo
echo "== codesign (identity: $SIGN_ID) =="
# Finder metadata / resource forks (e.g. picked up when the folder is copied between Macs) make
# codesign refuse the bundle ("resource fork, Finder information, or similar detritus not allowed").
xattr -cr "$APP"
set -x
codesign --force --deep --sign "$SIGN_ID" "$APP"
set +x
codesign -dr - "$APP" 2>&1 | tail -1 || true
# Keep only the INSTALLED copy registered with Launch Services: a second bundle with the same id
# (this build output) can make System Settings resolve the app to the wrong copy.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -u "$PWD/$APP" >/dev/null 2>&1 || true

echo
echo "== built =="
echo
find "$APP" -type f | sort
