#!/usr/bin/env bash
# CI (macOS): import the Developer ID Application certificate into a keychain of its own for this job,
# so codesign finds it without a prompt, and print SIGN_ID=<its identity> for $GITHUB_ENV.
# Reads P12 (base64) and P12_PASSWORD from the environment. The keychain lives in $RUNNER_TEMP,
# which the runner discards after the job.
set -euo pipefail

[ -n "${P12:-}" ] && [ -n "${P12_PASSWORD:-}" ] || { echo "ci: Developer ID certificate secrets are not set" >&2; exit 1; }
KC="$RUNNER_TEMP/release.keychain-db"
KC_PASS="$(openssl rand -hex 24)"
CERT="$RUNNER_TEMP/devid.p12"
trap ': > "$CERT"' EXIT

printf '%s' "$P12" | base64 --decode > "$CERT"
security create-keychain -p "$KC_PASS" "$KC"
security set-keychain-settings -lut 3600 "$KC"
security unlock-keychain -p "$KC_PASS" "$KC"
# -x: the private key can be used to sign but never exported from the keychain.
security import "$CERT" -k "$KC" -P "$P12_PASSWORD" -x -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null
security list-keychains -d user -s "$KC" $(security list-keychains -d user | tr -d '"')
ID="$(security find-identity -v -p codesigning "$KC" | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)"
[ -n "$ID" ] || { echo "ci: the certificate holds no Developer ID Application identity" >&2; exit 1; }
echo "SIGN_ID=$ID"
