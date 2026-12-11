#!/bin/bash
# Build a drag-to-install disk image for sharing AndroidFinder:
#
#   packaging/make-dmg.sh   ->   dist/AndroidFinder-<version>.dmg
#
# The image opens as a styled window, like most Mac apps' installers: AndroidFinder.app, an arrow onto
# a shortcut to /Applications, the first-launch hint, and "Read Me First.txt". The layout is written by
# dmgbuild (no Finder scripting, so it also works on CI runners); the background is drawn by
# dmg-background.swift. The app is built for the oldest macOS in Resources/Info.plist
# (LSMinimumSystemVersion), Apple silicon only.
#
# Signing: the local "AndroidFinder Local Signing" certificate (packaging/signing-identity.sh). It is
# not an Apple Developer ID, so on another Mac the first launch needs "Open Anyway" (see the read-me);
# but the identity is stable, so a friend's Screen Recording / Accessibility grants survive updates
# built on this Mac. Keep the certificate (login keychain) if you plan to ship updates.
set -euo pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
MAC_DIR="$(cd -- "$SELF_DIR/.." && pwd -P)"
APP="$MAC_DIR/AndroidFinder.app"
PLIST="$MAC_DIR/Resources/Info.plist"

fail() { printf '\nERROR: %s\n' "$1" >&2; exit 1; }

MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
DMG="$MAC_DIR/dist/AndroidFinder-$VERSION.dmg"

echo "== 1. SVT-AV1 for macOS $MIN_MACOS =="
SVT_PREFIX="$MAC_DIR/.build/svt-av1-macos$MIN_MACOS"
MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS" "$SELF_DIR/build-svt-av1.sh" "$SVT_PREFIX"

echo
echo "== 2. signing identity =="
"$SELF_DIR/signing-identity.sh"

echo
echo "== 3. build the app =="
SVT_PREFIX="$SVT_PREFIX" "$MAC_DIR/build.sh" >/dev/null 2>&1 || fail "build.sh failed; run it directly to see why"

echo
echo "== 4. check the bundle =="
# Every Mach-O in the bundle must load on the oldest supported macOS.
while IFS= read -r f; do
    file -b "$f" | grep -q Mach-O || continue
    minos="$(otool -l "$f" | awk '$1 == "minos" { print $2; exit }')"
    newest="$(printf '%s\n%s\n' "$minos" "$MIN_MACOS" | sort -V | tail -1)"
    [ "$newest" = "$MIN_MACOS" ] || fail "${f#"$APP"/} requires macOS $minos (> $MIN_MACOS)"
    echo "   ${f#"$APP"/}: macOS $minos+, $(lipo -archs "$f")"
done < <(find "$APP/Contents" -type f -perm -u+x)
codesign --verify --deep --strict "$APP" || fail "the app's signature does not verify"
echo "   signature: $(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"

echo
echo "== 5. disk image =="
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
xcrun swift "$SELF_DIR/dmg-background.swift" "$WORK"
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/background.tiff" >/dev/null 2>&1
# dmgbuild 1.6.5 is the newest that runs on the Python 3.9 built into macOS.
VENV="$MAC_DIR/.build/dmgbuild-venv"
if [ ! -x "$VENV/bin/dmgbuild" ]; then
    /usr/bin/python3 -m venv "$VENV"
    "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check "dmgbuild==1.6.5"
fi
mkdir -p "$(dirname "$DMG")"
rm -f "$DMG"
"$VENV/bin/dmgbuild" -s "$SELF_DIR/dmg-settings.py" \
    -D app="$APP" -D readme="$SELF_DIR/dmg-readme.txt" \
    -D background="$WORK/background.tiff" -D volume_icon="$APP/Contents/Resources/AppIcon.icns" \
    "AndroidFinder $VERSION" "$DMG" >/dev/null || fail "dmgbuild failed"
hdiutil verify -quiet "$DMG"
# The copy inside the image must still carry a valid signature.
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$WORK/mnt" "$DMG"
codesign --verify --deep --strict "$WORK/mnt/AndroidFinder.app" || { hdiutil detach -quiet "$WORK/mnt"; fail "the app in the image does not verify"; }
hdiutil detach -quiet "$WORK/mnt"
echo "   $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
