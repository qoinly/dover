#!/usr/bin/env bash
# CI (macOS): sign, notarize and staple one arch's .dmg. The mac-dmg job made it, without secrets,
# around the app ci-mac-sign.sh had already signed and stapled. Nothing here mounts it: codesign,
# notarytool, stapler and spctl read the image file as it is.
# Signs only the file mac-dmg-verify checked: DMG_SHA256 is the sha256 it found.
# Reads SIGN_ID (ci-mac-keychain.sh), API_KEY (base64 .p8), API_KEY_ID and API_ISSUER.
# With MAC_SIGNING=adhoc the .dmg stays unsigned: only its sha256 is checked.
#   ci-mac-dmg-sign.sh <stem>     (dover-<version>-macos-<arch>)
set -euo pipefail

STEM="${1:?stem}"
DMG="dist/$STEM.dmg"
[ -f "$DMG" ] && [ ! -L "$DMG" ] || { echo "ci: $DMG is missing" >&2; exit 1; }
[ -n "${DMG_SHA256:-}" ] && [ "$(shasum -a 256 "$DMG" | cut -d' ' -f1)" = "$DMG_SHA256" ] \
  || { echo "ci: $DMG is not the .dmg mac-dmg-verify checked" >&2; exit 1; }
if [ "${MAC_SIGNING:-}" = adhoc ]; then exit 0; fi
[ -n "${SIGN_ID:-}" ] || { echo "ci: SIGN_ID is not set" >&2; exit 1; }
[ -n "${API_KEY:-}" ] && [ -n "${API_KEY_ID:-}" ] && [ -n "${API_ISSUER:-}" ] || { echo "ci: notary API key secrets are not set" >&2; exit 1; }

KEY="$RUNNER_TEMP/notary.p8"
trap ': > "$KEY"' EXIT
printf '%s' "$API_KEY" | base64 --decode > "$KEY"

codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
xcrun notarytool submit "$DMG" --key "$KEY" --key-id "$API_KEY_ID" --issuer "$API_ISSUER" --wait --timeout 30m
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
