#!/bin/bash
#
# AndroidFinder - per-user installer for this Mac. No sudo, ever.
#
#   packaging/install.sh
#
# What it does, in order:
#   1. builds the app bundle (./build.sh), signed with the local certificate
#   2. quits a running copy and removes the LaunchAgent older versions installed
#   3. installs the bundle to  ~/Applications/AndroidFinder.app
#
# Start at login is the app's own setting (menu bar icon > Start at Login), off by default.
# To share the app with other Macs, use packaging/make-dmg.sh instead.
#
# Safe to re-run: the installed bundle is replaced wholesale.
#
set -euo pipefail

BUNDLE_ID="com.androidfinder.mac"
APP_NAME="AndroidFinder.app"

for arg in "$@"; do
    case "$arg" in
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e 's/^set -euo.*//'; exit 0 ;;
        *) printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SELF_DIR}/.." && pwd -P)"
BUILT_APP="${REPO_ROOT}/${APP_NAME}"
APP_DEST="${HOME:?}/Applications/${APP_NAME}"
DOMAIN="gui/$(id -u)"
AGENTS_DIR="${HOME}/Library/LaunchAgents"

STEP=0
step() { STEP=$((STEP + 1)); printf '\n== %d. %s ==\n' "$STEP" "$1"; }
say()  { printf '   %s\n' "$1"; }
ok()   { printf '   ok: %s\n' "$1"; }
fail() { printf '\nERROR: %s\n' "$1" >&2; exit 1; }

if [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
    fail "refusing to run as root / under sudo. This installer only writes inside your own home; run it as yourself."
fi

printf 'AndroidFinder installer\n'
say "repo:       ${REPO_ROOT}"
say "app target: ${APP_DEST}"

# ---------------------------------------------------------------- 1. build ----
step "build the app bundle"
# A stable signing certificate keeps the Screen Recording / Accessibility grants valid across
# rebuilds (see signing-identity.sh). Created once; a no-op afterwards.
"${SELF_DIR}/signing-identity.sh" || say "warning: could not create the signing identity; the build signs ad-hoc"
say "this compiles the Swift sources; it takes a minute or so"
( cd -- "$REPO_ROOT" && ./build.sh ) || fail "build.sh failed - nothing was installed, the previous install (if any) is untouched."
[ -x "$BUILT_APP/Contents/MacOS/AndroidFinder" ] || fail "build.sh did not produce ${BUILT_APP}"
ok "built ${BUILT_APP}"

# ----------------------------------------------------- 2. stop the old copy ---
step "quit a running copy and remove old LaunchAgents"
# Earlier versions started the app from a LaunchAgent (and before that as "SuperDisplay Host").
# Start at login is now the app's own login item, so the agents go.
for label in "$BUNDLE_ID" com.kelocube.superdisplay.host; do
    if launchctl print "${DOMAIN}/${label}" >/dev/null 2>&1; then
        launchctl bootout "${DOMAIN}/${label}" >/dev/null 2>&1 || true
        say "stopped the ${label} LaunchAgent"
    fi
    if [ -f "${AGENTS_DIR}/${label}.plist" ]; then
        rm -f -- "${AGENTS_DIR}/${label}.plist"
        say "removed ${AGENTS_DIR}/${label}.plist"
    fi
done
if [ -d "${HOME}/Applications/SuperDisplayHost.app" ]; then
    rm -rf -- "${HOME}/Applications/SuperDisplayHost.app"
    say "removed ${HOME}/Applications/SuperDisplayHost.app"
fi
# Quit (never SIGKILL: that leaves the virtual display behind).
if pgrep -x AndroidFinder >/dev/null 2>&1; then
    osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
    tries=0
    while pgrep -x AndroidFinder >/dev/null 2>&1; do
        tries=$((tries + 1))
        [ "$tries" -gt 50 ] && fail "AndroidFinder is still running after 5s; quit it from its menu bar icon and re-run."
        sleep 0.1
    done
    ok "running copy quit"
else
    say "not running"
fi

# -------------------------------------------------------- 3. install bundle --
step "install the bundle -> ${APP_DEST}"
mkdir -p "${HOME}/Applications"
rm -rf -- "$APP_DEST"
# ditto, not cp: it preserves the bundle layout and the code signature seal exactly.
ditto --noqtn "$BUILT_APP" "$APP_DEST"
codesign --verify --deep --strict "$APP_DEST" >/dev/null 2>&1 \
    || fail "the installed bundle's code signature does not verify - macOS would refuse to run it."
# Keep only the installed copy registered with Launch Services, so System Settings and the login item
# resolve to it rather than to the build output.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP_DEST" >/dev/null 2>&1 || true
ok "installed and signature verifies"

step "next"
cat <<EOF
   Open it:  open "${APP_DEST}"   (or double-click it in Finder)

   Grant both permissions to AndroidFinder (never to Terminal), then quit and reopen it:
     System Settings > Privacy & Security > Screen & System Audio Recording
     System Settings > Privacy & Security > Accessibility

   Start at login: menu bar icon > Start at Login (off by default).
   To remove it again: ${SELF_DIR}/uninstall.sh
EOF
