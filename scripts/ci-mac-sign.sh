#!/usr/bin/env bash
# CI (macOS): sign one arch's app with the Developer ID, notarize it, staple it and zip it.
# Runs in the publish job, which never runs zig: its input is the unsigned update zip the build job
# made (dist/<stem>.zip, a ditto zip of the ad-hoc Dover.app).
#   1. Dover.app, unpacked from it: Developer ID, hardened runtime, timestamp; notarized as a zip,
#      then stapled.
#   2. The update .zip is made again from the stapled app. The mac-dmg job puts that app in the
#      .dmg without secrets, and ci-mac-dmg-sign.sh signs the .dmg, so this job never mounts an
#      image another job made.
# Reads SIGN_ID (ci-mac-keychain.sh), API_KEY (base64 .p8), API_KEY_ID and API_ISSUER.
# With MAC_SIGNING=adhoc, until the Developer ID is ready, the app is signed ad hoc instead and
# nothing is notarized; no secret is read.
#   ci-mac-sign.sh <stem>     (dover-<version>-macos-<arch>)
set -euo pipefail

STEM="${1:?stem}"
ZIP="dist/$STEM.zip"; APP="dist/Dover.app"
[ -f "$ZIP" ] || { echo "ci: dist/$STEM.zip is missing" >&2; exit 1; }
[ ! -e "$APP" ] || { echo "ci: dist/ already holds Dover.app" >&2; exit 1; }

if [ "${MAC_SIGNING:-}" = adhoc ]; then
  echo "::warning::MAC_SIGNING is adhoc: $STEM is signed ad hoc and not notarized"
  ditto -x -k "$ZIP" dist
  [ -d "$APP" ] || { echo "ci: $STEM.zip holds no Dover.app" >&2; exit 1; }
  codesign --force --deep --sign - "$APP"
  codesign --verify --strict --deep "$APP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  exit 0
fi

[ -n "${SIGN_ID:-}" ] || { echo "ci: SIGN_ID is not set" >&2; exit 1; }
[ -n "${API_KEY:-}" ] && [ -n "${API_KEY_ID:-}" ] && [ -n "${API_ISSUER:-}" ] || { echo "ci: notary API key secrets are not set" >&2; exit 1; }

KEY="$RUNNER_TEMP/notary.p8"
trap ': > "$KEY"' EXIT
printf '%s' "$API_KEY" | base64 --decode > "$KEY"
notarize() { xcrun notarytool submit "$1" --key "$KEY" --key-id "$API_KEY_ID" --issuer "$API_ISSUER" --wait --timeout 30m; }

ditto -x -k "$ZIP" dist
[ -d "$APP" ] || { echo "ci: $STEM.zip holds no Dover.app" >&2; exit 1; }
codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$APP"
codesign --verify --strict --deep "$APP"
codesign -dv "$APP" 2>&1 | grep -q 'flags=0x10000(runtime)' || { echo "ci: Dover.app lacks the hardened runtime" >&2; exit 1; }

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP.notarize"
notarize "$ZIP.notarize"
xcrun stapler staple "$APP"

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

spctl --assess --type execute --verbose "$APP"
