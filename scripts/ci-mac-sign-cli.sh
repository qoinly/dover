#!/usr/bin/env bash
# CI (macOS): sign one arch's dov with the Developer ID and the hardened runtime, notarize it and
# pack it again, so the install script on usedover.app can check it was signed by us. A bare
# binary can't carry a stapled ticket; Gatekeeper looks the notarization up online instead.
# Runs in the cli-publish job, which never runs zig: its input is dist/<stem>.tar.gz from binaries.
# Reads SIGN_ID (ci-mac-keychain.sh), API_KEY (base64 .p8), API_KEY_ID and API_ISSUER.
# With MAC_SIGNING=adhoc dov is signed ad hoc instead and not notarized; no secret is read.
#   ci-mac-sign-cli.sh <stem>     (dov-<version>-macos-<arch>)
set -euo pipefail

STEM="${1:?stem}"
TGZ="dist/$STEM.tar.gz"
[ -f "$TGZ" ] && [ ! -L "$TGZ" ] || { echo "ci: $TGZ is missing" >&2; exit 1; }
ADHOC=0
if [ "${MAC_SIGNING:-}" = adhoc ]; then ADHOC=1; fi
if [ "$ADHOC" = 0 ]; then
  [ -n "${SIGN_ID:-}" ] || { echo "ci: SIGN_ID is not set" >&2; exit 1; }
  [ -n "${API_KEY:-}" ] && [ -n "${API_KEY_ID:-}" ] && [ -n "${API_ISSUER:-}" ] || { echo "ci: notary API key secrets are not set" >&2; exit 1; }
  KEY="$RUNNER_TEMP/notary.p8"
  trap ': > "$KEY"' EXIT
  printf '%s' "$API_KEY" | base64 --decode > "$KEY"
fi

# The archive comes from a job that runs build code: unpack it only when it holds exactly the
# folder, dov and the license notices, nothing that could land elsewhere.
while IFS= read -r entry; do
  case "$entry" in
    "$STEM/"|"$STEM/dov"|"$STEM/LICENSE"|"$STEM/THIRD_PARTY_NOTICES.md"|"$STEM/licenses/"|"$STEM/licenses/"*.txt) ;;
    *) echo "ci: $TGZ holds an unexpected entry: $entry" >&2; exit 1 ;;
  esac
  case "$entry" in *..*) echo "ci: $TGZ holds an unexpected entry: $entry" >&2; exit 1 ;; esac
done < <(tar -tzf "$TGZ")
# And each a plain file or a folder: no symlink or hard link.
KINDS="$(tar -tvzf "$TGZ" | cut -c1 | LC_ALL=C sort -u | tr -d '\n')"
case "$KINDS" in -d|d|-) ;; *) echo "ci: $TGZ holds a link or something other than files and folders" >&2; exit 1 ;; esac
WORK="$RUNNER_TEMP/cli-$STEM"
mkdir "$WORK"
tar -xzf "$TGZ" -C "$WORK"
BIN="$WORK/$STEM/dov"
[ -f "$BIN" ] && [ ! -L "$BIN" ] || { echo "ci: $TGZ holds no $STEM/dov" >&2; exit 1; }

if [ "$ADHOC" = 1 ]; then
  echo "::warning::MAC_SIGNING is adhoc: $STEM/dov is signed ad hoc and not notarized"
  codesign --force --sign - "$BIN"
  codesign --verify --strict "$BIN"
  COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TGZ.new" -C "$WORK" "$STEM"
  mv -f "$TGZ.new" "$TGZ"
  exit 0
fi

codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$BIN"
codesign --verify --strict "$BIN"
codesign -dv "$BIN" 2>&1 | grep -q 'flags=0x10000(runtime)' || { echo "ci: dov lacks the hardened runtime" >&2; exit 1; }

ditto -c -k "$BIN" "$WORK/notarize.zip"
# With nothing to staple, the submission's status is the only check that notarization passed.
RESULT="$(xcrun notarytool submit "$WORK/notarize.zip" --key "$KEY" --key-id "$API_KEY_ID" --issuer "$API_ISSUER" --wait --timeout 30m --output-format json)"
printf '%s\n' "$RESULT"
printf '%s' "$RESULT" | grep -Eq '"status" *: *"Accepted"' || { echo "ci: notarization of $STEM/dov was not accepted" >&2; exit 1; }

COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TGZ.new" -C "$WORK" "$STEM"
mv -f "$TGZ.new" "$TGZ"
