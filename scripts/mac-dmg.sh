#!/usr/bin/env bash
# Make Dover's .dmg: a window that shows Dover.app beside an Applications link, over art that asks
# to drag one onto the other (build/macos/dmg). dmgbuild writes the window's layout without driving
# Finder. scripts/dist.sh runs it for every macOS package, and CI runs it again around the signed
# app in a job without secrets (release.yml).
#   mac-dmg.sh <Dover.app> <out.dmg> <dover.icns>
set -euo pipefail

APP="${1:?app}"; DMG="${2:?dmg}"; ICNS="${3:?icns}"
TPL="${DOVER_ROOT:-.}/build/macos/dmg"
[ -d "$APP" ] && [ ! -L "$APP" ] || { echo "mac-dmg: $APP is not an app folder" >&2; exit 1; }
[ ! -e "$DMG" ] || { echo "mac-dmg: $DMG already exists" >&2; exit 1; }
python3 -m dmgbuild -s "$TPL/settings.py" -D app="$APP" -D bg="$TPL/background.png" -D icon="$ICNS" Dover "$DMG" >/dev/null
