#!/usr/bin/env bash
# Package a distributable release artifact for the target OS. Invoked by `zig build dist`, which
# builds a ReleaseSmall binary and passes it here. Support files (desktop entry, Info.plist,
# NSIS script) live under build/<os>/ and are templated with @VERSION@/@SHORT_VERSION@/@BUILD@/
# @ARCH@/@EXEC@/@APP_ID@.
# Every output filename carries the platform name: dover-<version>-<os>-<arch>.<ext>.
#   dist.sh <version> <os> <arch> <binary-path>
set -euo pipefail

VERSION="${1:?version}"; OS="${2:?os}"; ARCH="${3:?arch}"; BIN="${4:?binary}"
ROOT="${DOVER_ROOT:-.}"
OUT="$ROOT/dist"
TPL="$ROOT/build"
STEM="dover-$VERSION-$OS-$ARCH"
# The app id: the macOS CFBundleIdentifier, the Linux desktop entry's name and the Windows
# installer's registry key. build.zig picks app.usedover.dover for a release or
# app.usedover.dover.dev for dev and test builds. The default matches build.zig's dev default.
APP_ID="${DOVER_APP_ID:-app.usedover.dover.dev}"
# The app icons follow the app id: the dev id takes the dev set (assets/icon/README.md).
case "$APP_ID" in *.dev) CHANNEL=dev ;; *) CHANNEL=release ;; esac
ICONS="$ROOT/assets/icon/$CHANNEL"
ICON="$ICONS/linux/dover-256.png"
# The build number (-Dbuild): a release must carry one; a dev package reports 1 so it installs.
BUILD="${DOVER_BUILD:-0}"
if [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$BUILD" = 0 ]; then
  echo "dist: $VERSION is a release: pass its build number, -Dbuild=<n>" >&2; exit 1
fi
[ "$BUILD" = 0 ] && BUILD=1
# Apple's short version: the version cut to its dot-separated integers (build.zig checks the shape).
SHORT_VERSION="${DOVER_SHORT_VERSION:-${VERSION%%[-+]*}}"
mkdir -p "$OUT"
echo "dist: dover $VERSION for $OS/$ARCH (ReleaseSmall)"

# Fill @VERSION@/@BUILD@/@ARCH@/@EXEC@/@APP_ID@ in a template read from stdin.
subst() { sed -e "s/@VERSION@/$VERSION/g" -e "s/@SHORT_VERSION@/$SHORT_VERSION/g" -e "s/@BUILD@/$BUILD/g" -e "s/@ARCH@/$1/g" -e "s|@EXEC@|$2|g" -e "s/@APP_ID@/$APP_ID/g"; }

# Copy the license and third-party notices into a package directory. The bundled fonts and
# libraries are under licenses that require them in every copy; scripts/notices.txt lists them.
notices() { while IFS= read -r f; do if [ -n "$f" ]; then cp -R "$ROOT/$f" "$1/"; fi; done < "$ROOT/scripts/notices.txt"; }

case "$OS" in
linux)
  case "$ARCH" in x86_64) DARCH=amd64 ;; aarch64) DARCH=arm64 ;; *) DARCH="$ARCH" ;; esac

  # The tarball: dover runs straight from the folder, and install.sh adds it to the app launcher
  # with the desktop entry, the icons in every size and the AppStream metadata under share/.
  # The desktop entry's file name is the app id, and its icon is named the same way.
  case "$CHANNEL" in dev) LINK=dover-dev ;; *) LINK=dover ;; esac
  STAGE="$OUT/$STEM"; rm -rf "$STAGE"; mkdir -p "$STAGE"
  install -m755 "$BIN" "$STAGE/dover"
  subst "$DARCH" "dover" < "$TPL/linux/install.sh" | sed "s/@LINK@/$LINK/g" > "$STAGE/install.sh"
  chmod 755 "$STAGE/install.sh"
  mkdir -p "$STAGE/share/applications" "$STAGE/share/metainfo"
  subst "$DARCH" "dover" < "$TPL/linux/dover.desktop" > "$STAGE/share/applications/$APP_ID.desktop"
  TODAY="$(date -u +%Y-%m-%d)"
  subst "$DARCH" "dover" < "$TPL/linux/dover.metainfo.xml" | sed "s/@DATE@/$TODAY/" > "$STAGE/share/metainfo/$APP_ID.metainfo.xml"
  for s in 16 24 32 48 64 128 256 512; do
    mkdir -p "$STAGE/share/icons/hicolor/${s}x${s}/apps"
    install -m644 "$ICONS/linux/dover-$s.png" "$STAGE/share/icons/hicolor/${s}x${s}/apps/$APP_ID.png"
  done
  cp "$ROOT/README.md" "$STAGE/"
  notices "$STAGE"
  # No extended attributes and no AppleDouble "._" twins: a package made on a Mac would carry its
  # Finder metadata otherwise, and the twin of the top folder hides the binary from the updater.
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$OUT" -czf "$OUT/$STEM.tar.gz" "$STEM"
  rm -rf "$STAGE"
  echo "  -> dist/$STEM.tar.gz"

  # AppImage, when appimagetool is installed.
  if command -v appimagetool >/dev/null 2>&1; then
    APPDIR="$OUT/AppDir"; rm -rf "$APPDIR"; mkdir -p "$APPDIR/usr/bin"
    install -m755 "$BIN" "$APPDIR/usr/bin/dover"
    install -m644 "$ICON" "$APPDIR/$APP_ID.png"
    mkdir -p "$APPDIR/usr/share/doc/dover" && notices "$APPDIR/usr/share/doc/dover"
    subst "$DARCH" "dover" < "$TPL/linux/dover.desktop" > "$APPDIR/$APP_ID.desktop"
    mkdir -p "$APPDIR/usr/share/metainfo"
    subst "$DARCH" "dover" < "$TPL/linux/dover.metainfo.xml" | sed "s/@DATE@/$TODAY/" > "$APPDIR/usr/share/metainfo/$APP_ID.appdata.xml"
    printf '#!/bin/sh\nexec "$(dirname "$0")/usr/bin/dover" "$@"\n' > "$APPDIR/AppRun"
    chmod +x "$APPDIR/AppRun"
    ARCH="$ARCH" appimagetool "$APPDIR" "$OUT/$STEM.AppImage" >/dev/null 2>&1 && echo "  -> dist/$STEM.AppImage"
    rm -rf "$APPDIR"
  else
    echo "  (appimagetool absent; skipped AppImage)"
  fi
  ;;

windows)
  # The zip and the installer carry the same staged folder: dover.exe and the notices.
  STAGE="$OUT/$STEM"; rm -rf "$STAGE"; mkdir -p "$STAGE"
  cp "$BIN" "$STAGE/dover.exe"
  notices "$STAGE"
  # Two downloads, both per-arch: a portable zip (dover.exe at the root), always built, and the
  # NSIS -setup.exe installer, which needs makensis.
  rm -f "$OUT/$STEM.zip"
  ( cd "$STAGE" && zip -qr "../$STEM.zip" . )
  echo "  -> dist/$STEM.zip (portable)"
  if command -v shasum >/dev/null 2>&1; then
    echo "     sha256: $(shasum -a 256 "$OUT/$STEM.zip" | cut -d' ' -f1)"
  elif command -v sha256sum >/dev/null 2>&1; then
    echo "     sha256: $(sha256sum "$OUT/$STEM.zip" | cut -d' ' -f1)"
  fi
  if command -v makensis >/dev/null 2>&1; then
    makensis -DSTAGE="$STAGE" -DOUTFILE="$OUT/$STEM-setup.exe" -DVERSION="$VERSION" \
      -DSHORT_VERSION="$SHORT_VERSION" -DAPPID="$APP_ID" -DICON="$ICONS/windows/dover.ico" \
      "$TPL/windows/dover.nsi" >/dev/null
    echo "  -> dist/$STEM-setup.exe (installer, unsigned until there is a code signing certificate)"
  else
    case "$APP_ID" in
      *.dev) echo "  (makensis absent; installer skipped, the zip is still built)" ;;
      *) echo "dist: a release needs the installer, and makensis is missing" >&2; exit 1 ;;
    esac
  fi
  rm -rf "$STAGE"
  ;;

macos)
  APP="$OUT/Dover.app"; rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  install -m755 "$BIN" "$APP/Contents/MacOS/dover"
  notices "$APP/Contents/Resources"
  subst "$ARCH" "" < "$TPL/macos/Info.plist" > "$APP/Contents/Info.plist"
  install -m644 "$ICONS/macos/dover.icns" "$APP/Contents/Resources/dover.icns"
  # Codesign identity: DOVER_SIGN_ID (a Developer ID), else "-", ad-hoc with no cert.
  # An unsigned arm64 app doesn't launch at all, so ad-hoc is the minimum; Gatekeeper still asks
  # on first run (right-click, Open). Notarization needs a real Developer ID.
  SIGN_ID="${DOVER_SIGN_ID:--}"
  # A Developer ID signature carries the hardened runtime and a secure timestamp, which notarization
  # requires, and a failure stops the package: a release is never shipped half-signed.
  if [ "$SIGN_ID" != "-" ]; then
    codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$APP"
    echo "  signed ($SIGN_ID, hardened runtime)"
  elif command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "$APP" 2>/dev/null && echo "  signed (ad-hoc)"
  fi
  # Zip of the signed Dover.app, for the in-app updater (the website offers only the .dmg). ditto
  # (not zip) preserves the bundle's symlinks and the code signature.
  if command -v ditto >/dev/null 2>&1; then
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/$STEM.zip"
    echo "  -> dist/$STEM.zip (Dover.app)"
    command -v shasum >/dev/null 2>&1 && echo "     sha256: $(shasum -a 256 "$OUT/$STEM.zip" | cut -d' ' -f1)"
  fi
  # The signed Dover.app stays beside the archive so it can be opened or checked directly. A build
  # for another arch replaces it, so the arch-tagged .dmg is the per-arch artifact.
  # The .dmg opens on a window that shows Dover.app beside an Applications link, over art that
  # asks to drag one onto the other (scripts/mac-dmg.sh). Without dmgbuild a dev .dmg still
  # carries the link.
  if command -v hdiutil >/dev/null 2>&1; then
    if python3 -c "import dmgbuild" >/dev/null 2>&1; then
      rm -f "$OUT/$STEM.dmg"
      DOVER_ROOT="$ROOT" bash "$ROOT/scripts/mac-dmg.sh" "$APP" "$OUT/$STEM.dmg" "$ICONS/macos/dover.icns"
      echo "  -> dist/$STEM.dmg (+ dist/Dover.app)"
    elif [ "$CHANNEL" = release ]; then
      echo "dist: a release .dmg needs dmgbuild: pip install --require-hashes -r build/macos/dmg/requirements.txt" >&2
      exit 1
    else
      DMG_STAGE="$(mktemp -d)"  # left to the system's temp cleanup
      ditto "$APP" "$DMG_STAGE/Dover.app"
      ln -s /Applications "$DMG_STAGE/Applications"
      hdiutil create -quiet -volname Dover -srcfolder "$DMG_STAGE" -ov -format ULMO "$OUT/$STEM.dmg"
      echo "  -> dist/$STEM.dmg (+ dist/Dover.app; dmgbuild absent: no window art)"
    fi
    # sign: codesign --deep -s "Developer ID Application: ..." then notarytool (runs on macOS)
  else
    ( cd "$OUT" && tar -czf "$STEM-app.tar.gz" Dover.app ) && echo "  -> dist/$STEM-app.tar.gz (+ dist/Dover.app; hdiutil absent; .dmg + codesign on macOS/CI)"
  fi
  ;;

*)
  echo "  unknown OS '$OS'"; exit 1 ;;
esac
