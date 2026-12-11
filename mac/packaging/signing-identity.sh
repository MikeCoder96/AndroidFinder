#!/bin/bash
# Create (once) a local code-signing identity for AndroidFinder in the login keychain.
#
# Why: macOS privacy permissions (Screen Recording, Accessibility) are bound to the app's code
# signature. An ad-hoc signature is just the binary's hash, so every rebuild looks like a new app:
# the old grant silently stops applying and System Settings shows nothing usable. Signed with a
# stable certificate, the app's identity is "this bundle id + this certificate", which survives
# rebuilds, so the permissions are granted once.
#
# The certificate is self-signed, valid only for code signing, stays on this Mac, and is used only
# by build.sh. Remove it with:  security delete-identity -c "AndroidFinder Local Signing"
set -euo pipefail

NAME="AndroidFinder Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

# Any keychain in the search list counts: release builds import the shared identity into a
# temporary keychain (see mac/packaging/release-signing.sh and .github/workflows/release.yml).
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "signing identity: \"$NAME\" already present"
    exit 0
fi

# macOS `security import` reads LibreSSL-style PKCS#12; OpenSSL 3+ needs -legacy for that.
OPENSSL=/usr/bin/openssl
LEGACY=""
if ! "$OPENSSL" version 2>/dev/null | grep -q LibreSSL; then
    OPENSSL="$(command -v openssl)"
    LEGACY="-legacy"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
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
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1
P12_PASS="androidfinder-local"
"$OPENSSL" pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -name "$NAME" -out "$TMP/id.p12" -passout "pass:$P12_PASS"
# -T: let codesign use the private key without a keychain prompt on every build.
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null
echo "signing identity: created \"$NAME\" in the login keychain"
