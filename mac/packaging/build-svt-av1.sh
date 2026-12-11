#!/bin/bash
# Build SVT-AV1 (the AV1 encoder bundled in AndroidFinder.app) from source for an older macOS.
#
#   packaging/build-svt-av1.sh <prefix>
#     -> <prefix>/lib/libSvtAv1Enc.4.dylib and <prefix>/include/svt-av1/
#
# Why: Homebrew's bottle is built for the macOS it was installed on, so an app that bundles it does
# not load on older systems. This builds the same release for MACOSX_DEPLOYMENT_TARGET (default
# 14.0, the app's LSMinimumSystemVersion). A finished build for the same version and target is kept.
set -euo pipefail

PREFIX="${1:?usage: $0 <install-prefix>}"
SVT_VERSION="v4.3.0"
TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
STAMP="$PREFIX/.built-for"

if [ -f "$PREFIX/lib/libSvtAv1Enc.4.dylib" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$SVT_VERSION macOS $TARGET" ]; then
    echo "SVT-AV1 $SVT_VERSION for macOS $TARGET: already built in $PREFIX"
    exit 0
fi
command -v cmake >/dev/null || { echo "error: cmake is required (brew install cmake)" >&2; exit 1; }

SRC="$(mktemp -d)"
trap 'rm -rf "$SRC"' EXIT
rm -rf "$PREFIX"
echo "== SVT-AV1 $SVT_VERSION for macOS $TARGET -> $PREFIX =="
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$SVT_VERSION" https://gitlab.com/AOMediaCodec/SVT-AV1.git "$SRC/svt"
cmake -S "$SRC/svt" -B "$SRC/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$TARGET" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DBUILD_SHARED_LIBS=ON \
    -DBUILD_APPS=OFF \
    -DBUILD_TESTING=OFF >/dev/null
cmake --build "$SRC/build" -j "$(sysctl -n hw.ncpu)" >/dev/null
cmake --install "$SRC/build" >/dev/null
printf '%s\n' "$SVT_VERSION macOS $TARGET" > "$STAMP"
echo "built $PREFIX/lib/libSvtAv1Enc.4.dylib"
