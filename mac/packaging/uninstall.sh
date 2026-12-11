#!/bin/bash
#
# AndroidFinder - per-user uninstaller. No sudo, ever.
#
#   packaging/uninstall.sh
#
# Removes what packaging/install.sh (current and older versions) added, and nothing else:
#   1. boots the LaunchAgent older versions installed out of the GUI session
#   2. deletes ~/Library/LaunchAgents/com.androidfinder.mac.plist
#   3. deletes ~/Applications/AndroidFinder.app (its "Start at Login" item goes with it)
#
# It deliberately leaves ~/Library/Logs/AndroidFinder/ in place (those logs are
# the only record of what the app did), and it never touches anything outside
# $HOME. It also does not kill a running copy - quit it from its menu bar icon.
#
# Finally it prints how to revoke the Screen Recording and Accessibility grants in
# System Settings; removing the app does not remove those TCC entries, because
# macOS keeps them until you take the app out of the list yourself.
#
set -euo pipefail

LABEL="com.androidfinder.mac"
BUNDLE_NAME="AndroidFinder"
APP_NAME="${BUNDLE_NAME}.app"

for arg in "$@"; do
    case "$arg" in
        -h|--help)
            sed -n '2,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e 's/^set -euo.*//'
            exit 0 ;;
        *) printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
USER_HOME="${HOME:-}"
DOMAIN="gui/$(id -u)"
APP_DEST="${USER_HOME}/Applications/${APP_NAME}"
EXEC_DEST="${APP_DEST}/Contents/MacOS/${BUNDLE_NAME}"
AGENTS_DIR="${USER_HOME}/Library/LaunchAgents"
PLIST_DEST="${AGENTS_DIR}/${LABEL}.plist"
LOG_DIR="${USER_HOME}/Library/Logs/${BUNDLE_NAME}"
CDHASH_FILE="${LOG_DIR}/installed-cdhash.txt"

STEP=0
step() { STEP=$((STEP + 1)); printf '\n== %d. %s ==\n' "$STEP" "$1"; }
say()  { printf '   %s\n' "$1"; }
ok()   { printf '   ok: %s\n' "$1"; }
fail() { printf '\nERROR: %s\n' "$1" >&2; exit 1; }

agent_loaded() { launchctl print "${DOMAIN}/${LABEL}" >/dev/null 2>&1; }
agent_pid() {
    launchctl print "${DOMAIN}/${LABEL}" 2>/dev/null \
        | sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\)$/\1/p' | head -1
}

if [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
    fail "refusing to run as root / under sudo. This uninstaller only touches your own home; run it as yourself."
fi
[ -n "$USER_HOME" ] || fail "HOME is not set."
case "$USER_HOME" in
    /*) ;;
    *) fail "HOME is not absolute (${USER_HOME}); refusing to guess." ;;
esac
[ "$APP_DEST" = "${USER_HOME}/Applications/${APP_NAME}" ] \
    || fail "internal error: unexpected app path ${APP_DEST}"
[ "$PLIST_DEST" = "${USER_HOME}/Library/LaunchAgents/${LABEL}.plist" ] \
    || fail "internal error: unexpected agent path ${PLIST_DEST}"

printf 'AndroidFinder uninstaller\n'
say "home: ${USER_HOME}"

# -- read the identity we are about to delete, for the TCC instructions --------
BUNDLE_ID="$LABEL"
if [ -f "$APP_DEST/Contents/Info.plist" ]; then
    BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$APP_DEST/Contents/Info.plist" 2>/dev/null || true)"
    [ -n "$BUNDLE_ID" ] || BUNDLE_ID="$LABEL"
fi

# ------------------------------------------------------------- 1. stop it -----
step "stop and unload the LaunchAgent (${DOMAIN}/${LABEL})"
if agent_loaded; then
    pid="$(agent_pid)"
    say "loaded${pid:+ (pid ${pid})} - booting out"
    launchctl bootout "${DOMAIN}/${LABEL}" >/dev/null 2>&1 \
        || launchctl bootout "${DOMAIN}" "$PLIST_DEST" >/dev/null 2>&1 \
        || true
    tries=0
    while agent_loaded; do
        tries=$((tries + 1))
        [ "$tries" -gt 50 ] && fail "agent still loaded after 5s; run: launchctl bootout ${DOMAIN}/${LABEL}"
        sleep 0.1
    done
    ok "unloaded (launchd stopped the app it had started)"
else
    say "not loaded - nothing to stop"
fi
if pgrep -f "${EXEC_DEST}" >/dev/null 2>&1; then
    say "note: an app instance is still running but is not managed by launchd; quit it from its menu bar icon."
fi

# -------------------------------------------------------- 2. remove the plist -
step "remove the LaunchAgent plist"
if [ -f "$PLIST_DEST" ]; then
    rm -f -- "$PLIST_DEST"
    ok "deleted ${PLIST_DEST}"
else
    say "not present: ${PLIST_DEST}"
fi
# Nothing else was ever put in the LaunchAgents directory, so it is not removed.

# ---------------------------------------------------------- 3. remove the app -
step "remove the app bundle"
if [ -d "$APP_DEST" ]; then
    rm -rf -- "$APP_DEST"
    ok "deleted ${APP_DEST}"
elif [ -e "$APP_DEST" ]; then
    fail "${APP_DEST} exists but is not a directory; refusing to delete it."
else
    say "not present: ${APP_DEST}"
fi

# ---------------------------------------------------------------- 4. logs -----
step "logs (left alone on purpose)"
if [ -d "$LOG_DIR" ]; then
    say "kept: ${LOG_DIR}"
    say "      stdout.log / stderr.log are the only record of what the app did, so"
    say "      this script does not delete them. Delete them yourself when finished:"
    say "        rm -rf ${LOG_DIR}"
    [ -f "$CDHASH_FILE" ] && say "      (installed-cdhash.txt there records the code identity that was installed)"
else
    say "no log directory at ${LOG_DIR}"
fi

# ----------------------------------------------------------------- 5. TCC -----
step "revoke the privacy grants (System Settings; this script cannot do it)"
cat <<EOF
   Deleting the app does not delete its permissions. macOS keeps TCC entries until
   you remove the app from the list, so do this in both panes:

     1. System Settings > Privacy & Security > Screen & System Audio Recording
        (older macOS calls this pane "Screen Recording")
     2. System Settings > Privacy & Security > Accessibility

        Select "AndroidFinder" in each list and press the minus button.
        If you only toggle it off, the stale entry stays behind and the next build
        (which has a different code identity) may look like it is already decided.

   Optional, from a terminal, to reset the records for this bundle id instead:
        tccutil reset ScreenCapture ${BUNDLE_ID}
        tccutil reset Accessibility ${BUNDLE_ID}
   (tccutil writes only; it cannot show the current state. If the app was
   terminated while a grant was pending, a reset also clears that pending request.)
EOF

# ------------------------------------------------------------- 6. verify ------
step "verify"
if agent_loaded; then
    say "WARNING: the agent is still loaded"
else
    ok "launchd no longer knows about ${LABEL}"
fi
[ -e "$PLIST_DEST" ] && say "WARNING: ${PLIST_DEST} still exists" || ok "plist gone"
[ -e "$APP_DEST" ] && say "WARNING: ${APP_DEST} still exists" || ok "app gone"

printf '\nRemoved: the installed app, the LaunchAgent plist and the loaded job.\n'
printf 'Untouched: your repo, ~/Library/Logs/%s/, and every TCC grant.\n' "$BUNDLE_NAME"
