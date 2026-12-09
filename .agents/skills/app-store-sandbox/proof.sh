#!/bin/sh
# The proof loop for any change that could break the App Store edition:
# Store regression tests, a real Store archive, its entitlements compared with
# Config/AppStore.entitlements, and direct-only markers absent from its binary.
# Run from anywhere; exits non-zero on the first failure.
set -eu
cd "$(dirname "$0")/../../.."

ARCHIVE=".build/Tokens on Track.xcarchive"
APP="$ARCHIVE/Products/Applications/Tokens on Track.app"

echo "== Store regression tests"
./test.sh --store

echo "== Store archive (log: .build/store-archive.log)"
rm -rf "$ARCHIVE"
if ! xcodebuild -project TokensOnTrack.xcodeproj -scheme 'Tokens on Track' \
    -configuration AppStore -destination 'generic/platform=macOS' \
    -derivedDataPath .build/store -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates archive > .build/store-archive.log 2>&1; then
    tail -30 .build/store-archive.log
    echo "FAIL: Store archive" >&2
    exit 1
fi

echo "== Entitlements"
codesign -d --entitlements - --xml "$APP" > .build/store-entitlements.plist 2>/dev/null
python3 - .build/store-entitlements.plist Config/AppStore.entitlements <<'PY'
import plistlib, sys
signed = plistlib.load(open(sys.argv[1], "rb"))
wanted = plistlib.load(open(sys.argv[2], "rb"))
signed_security = {k: v for k, v in signed.items() if k.startswith("com.apple.security.")}
if signed_security != wanted:
    print("FAIL: signed entitlements differ from Config/AppStore.entitlements")
    print("  signed: ", sorted(signed_security))
    print("  config: ", sorted(wanted))
    sys.exit(1)
for key in sorted(signed_security):
    print("  ", key)
PY

echo "== Direct-only code absent from the Store binary"
# Only strings of 16+ bytes can be found: Swift stores shorter literals
# (such as "/bin/ps") inline in the code, where strings(1) cannot see them.
BINARY="$APP/Contents/MacOS/AIUsage"
# Extracted on its own line so a failed strings(1) stops the script (set -e)
# instead of reading as "no markers found".
strings -a "$BINARY" > .build/store-strings.txt
if ! grep -q "RetrieveUserQuotaSummary" .build/store-strings.txt; then
    echo "FAIL: could not read strings from $BINARY" >&2
    exit 1
fi
status=0
for marker in \
    "apps.googleusercontent.com" \
    "daily-cloudcode-pa.googleapis.com" \
    "/Applications/Antigravity.app" \
    "ANTIGRAVITY_SERVER_CSRF_TOKEN"; do
    if grep -q -- "$marker" .build/store-strings.txt; then
        echo "FAIL: found '$marker' — direct-only code leaked into the Store build" >&2
        status=1
    fi
done
[ "$status" -eq 0 ] && echo "   none found"
exit "$status"
