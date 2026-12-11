#!/bin/bash
# One-time setup of the keys the GitHub "Release" workflow signs with. Run it on your Mac:
#
#   mac/packaging/release-signing.sh [<owner/repo>]      (default: the repository of this checkout)
#
# Creates, OUTSIDE the repository, in ~/Library/Application Support/AndroidFinder Signing (mode 700):
#   mac-signing.p12, mac-signing.password          the "AndroidFinder Local Signing" code-signing identity
#   android-release.jks, android-release.password  the Android app's release key
# installs the Mac identity in the login keychain (replacing an older one, so local builds and releases
# share one identity), and stores everything as repository secrets with gh. Nothing is printed, and
# nothing is written into the repository. The certificates carry only the name "AndroidFinder".
#
# Back that folder up. A release signed with a different key is a different app to macOS (Screen
# Recording / Accessibility must be granted again) and cannot update the installed Android app.
# Files that already exist are reused, so running it again only uploads the secrets again.
set -euo pipefail

DIR="$HOME/Library/Application Support/AndroidFinder Signing"
NAME="AndroidFinder Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
command -v gh >/dev/null || { echo "error: gh is required (brew install gh)" >&2; exit 1; }
command -v keytool >/dev/null || { echo "error: keytool is required (a JDK)" >&2; exit 1; }
REPO="${1:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"

umask 077
mkdir -p "$DIR"
chmod 700 "$DIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---- Mac: self-signed code-signing identity (same shape as signing-identity.sh)
if [ ! -f "$DIR/mac-signing.p12" ]; then
    cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1
    /usr/bin/openssl rand -hex 24 > "$DIR/mac-signing.password"
    /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
        -out "$DIR/mac-signing.p12" -passout "file:$DIR/mac-signing.password"
    echo "created the Mac signing identity"
fi
# The login keychain holds exactly this identity (an older "$NAME" is replaced).
P12_FINGERPRINT="$(/usr/bin/openssl pkcs12 -in "$DIR/mac-signing.p12" -nokeys -clcerts \
    -passin "file:$DIR/mac-signing.password" 2>/dev/null | /usr/bin/openssl x509 -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
if ! security find-certificate -a -Z -c "$NAME" "$KEYCHAIN" 2>/dev/null | grep -qi "SHA-1 hash: $P12_FINGERPRINT"; then
    for _ in 1 2 3 4 5; do
        security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1 || break
        security delete-identity -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1 \
            || security delete-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1 || break
    done
    security import "$DIR/mac-signing.p12" -k "$KEYCHAIN" -P "$(cat "$DIR/mac-signing.password")" \
        -T /usr/bin/codesign >/dev/null
    echo "installed the Mac signing identity in the login keychain"
fi

# ---- Android: release keystore
if [ ! -f "$DIR/android-release.jks" ]; then
    /usr/bin/openssl rand -hex 24 > "$DIR/android-release.password"
    keytool -genkeypair -keystore "$DIR/android-release.jks" -storetype PKCS12 -alias androidfinder \
        -keyalg RSA -keysize 3072 -validity 10000 -dname "CN=AndroidFinder" \
        -storepass:file "$DIR/android-release.password" >/dev/null 2>&1
    echo "created the Android release key"
fi

# ---- repository secrets (values go through stdin, never the command line)
base64 -i "$DIR/mac-signing.p12" | gh secret set MACOS_SIGNING_P12 -R "$REPO"
gh secret set MACOS_SIGNING_PASSWORD -R "$REPO" < "$DIR/mac-signing.password"
base64 -i "$DIR/android-release.jks" | gh secret set ANDROID_KEYSTORE -R "$REPO"
gh secret set ANDROID_KEYSTORE_PASSWORD -R "$REPO" < "$DIR/android-release.password"
echo "secrets stored in $REPO; keep a backup of: $DIR"
