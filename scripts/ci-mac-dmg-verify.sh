#!/usr/bin/env bash
# CI (macOS): check that one arch's unsigned .dmg holds Dover's window and exactly the app
# ci-mac-sign.sh signed, then print the .dmg's sha256 so mac-dmg-publish signs that file and no
# other. Runs in a job with no secrets, which is the only place the .dmg is mounted, from the
# repository's checkout: the art and the icon are checked against its own files.
#   ci-mac-dmg-verify.sh <signed zip> <dmg> <icns>
set -euo pipefail

ZIP="${1:?signed zip}"; DMG="${2:?dmg}"; ICNS="${3:?icns}"
[ -f "$DMG" ] && [ ! -L "$DMG" ] || { echo "ci: $DMG is missing" >&2; exit 1; }
[ -f "$ZIP" ] && [ ! -L "$ZIP" ] || { echo "ci: $ZIP is missing" >&2; exit 1; }
STEM="$(basename "$DMG" .dmg)"
SIGNED="$RUNNER_TEMP/$STEM-signed"; MNT="$RUNNER_TEMP/$STEM-mnt"
mkdir "$SIGNED" "$MNT"
ditto -x -k "$ZIP" "$SIGNED"

# One line per path: its kind and mode, and its contents' hash or its link's target.
listing() (
  cd "$1"
  find . | LC_ALL=C sort | while IFS= read -r p; do
    m="$(stat -f %p "$p")"
    if [ -L "$p" ]; then echo "L $m $p $(readlink "$p")"
    elif [ -d "$p" ]; then echo "D $m $p"
    elif [ -f "$p" ]; then echo "F $m $p $(shasum -a 256 < "$p" | cut -d' ' -f1)"
    else echo "? $m $p"
    fi
  done
)

hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG"
trap 'hdiutil detach -quiet "$MNT" || true' EXIT
[ "$(ls -A "$MNT" | LC_ALL=C sort | tr '\n' ' ')" = ".DS_Store .VolumeIcon.icns .background.tiff Applications Dover.app " ] \
  || { echo "ci: $DMG holds something other than Dover's window" >&2; exit 1; }
[ "$(readlink "$MNT/Applications")" = /Applications ] || { echo "ci: the .dmg's Applications link is wrong" >&2; exit 1; }
for f in .DS_Store .background.tiff .VolumeIcon.icns; do
  [ -f "$MNT/$f" ] && [ ! -L "$MNT/$f" ] || { echo "ci: the .dmg's $f is not a plain file" >&2; exit 1; }
done
# dmgbuild makes the art with tiffutil, the same way every time, and copies the icon as it is.
tiffutil -cathidpicheck build/macos/dmg/background.png build/macos/dmg/background@2x.png -out "$RUNNER_TEMP/$STEM-bg.tiff" 2>/dev/null
cmp -s "$RUNNER_TEMP/$STEM-bg.tiff" "$MNT/.background.tiff" || { echo "ci: the .dmg's art is not build/macos/dmg's" >&2; exit 1; }
cmp -s "$ICNS" "$MNT/.VolumeIcon.icns" || { echo "ci: the .dmg's volume icon is not $ICNS" >&2; exit 1; }
[ -d "$MNT/Dover.app" ] && [ ! -L "$MNT/Dover.app" ] || { echo "ci: the .dmg's Dover.app is not a folder" >&2; exit 1; }
[ "$(listing "$SIGNED/Dover.app")" = "$(listing "$MNT/Dover.app")" ] \
  || { echo "ci: Dover.app in $DMG is not the signed app" >&2; exit 1; }

shasum -a 256 "$DMG" | cut -d' ' -f1
