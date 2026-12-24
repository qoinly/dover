#!/bin/sh
# Install Dover from this folder so it shows up in the app launcher.
#
#   ./install.sh                 for you only, under ~/.local (no root needed)
#   sudo ./install.sh --system   for everyone on this computer, under /usr/local
#   ./install.sh --uninstall     remove it again (add --system for a system install)
#
# Dover itself goes to <prefix>/lib/@APP_ID@/, with a `@LINK@` command in <prefix>/bin.
# Your collections, settings and keys are not touched by either step.
set -eu

ID="@APP_ID@"
LINK="@LINK@"
HERE=$(cd "$(dirname "$0")" && pwd)
SIZES="16 24 32 48 64 128 256 512"

mode=install
scope=user
for arg in "$@"; do
  case "$arg" in
    --system) scope=system ;;
    --uninstall) mode=uninstall ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install.sh: unknown option $arg (try --help)" >&2; exit 2 ;;
  esac
done

if [ "$scope" = system ]; then
  PREFIX=/usr/local
  if [ "$(id -u)" != 0 ]; then
    echo "A system install writes to $PREFIX. Run it again with sudo." >&2
    exit 1
  fi
else
  if [ "$(id -u)" = 0 ]; then
    echo "Running as root installs for root only. Use --system to install for everyone." >&2
    exit 1
  fi
  [ -n "${HOME:-}" ] || { echo "install.sh: HOME is not set" >&2; exit 1; }
  PREFIX="$HOME/.local"
fi

APPDIR="$PREFIX/lib/$ID"
MANIFEST="$APPDIR/installed-files"

refresh() {
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q "$PREFIX/share/applications" 2>/dev/null || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t "$PREFIX/share/icons/hicolor" 2>/dev/null || true
  fi
}

# Remove the files a manifest lists, one by one and only inside the prefix, except those also
# listed in the second file (the new install's, on an upgrade).
remove_listed() { # remove_listed <manifest> [<keep>]
  while IFS= read -r f; do
    case "$f" in
      "$PREFIX"/*) ;;
      *) continue ;;
    esac
    case "$f" in *..*) continue ;; esac
    if [ -n "${2:-}" ] && grep -Fxq -- "$f" "$2"; then continue; fi
    if [ -f "$f" ] || [ -L "$f" ]; then rm -f -- "$f"; fi
  done < "$1"
}

if [ "$mode" = uninstall ]; then
  if [ ! -f "$MANIFEST" ]; then
    echo "Dover is not installed under $PREFIX."
    exit 0
  fi
  remove_listed "$MANIFEST"
  rm -f -- "$MANIFEST"
  rmdir "$APPDIR/licenses" "$APPDIR" 2>/dev/null || true
  refresh
  echo "Dover is removed from $PREFIX."
  exit 0
fi

[ -x "$HERE/dover" ] && [ -d "$HERE/share" ] || { echo "install.sh: run it from the unpacked Dover folder" >&2; exit 1; }
# The launcher entry names this path; these characters would need escaping there.
case "$APPDIR" in
  *[\"\`\$\\%\|\&]*) echo "install.sh: $APPDIR has a character the launcher entry cannot hold" >&2; exit 1 ;;
esac
# Never take over a command of the same name that is not ours.
cmd="$PREFIX/bin/$LINK"
if { [ -e "$cmd" ] || [ -L "$cmd" ]; } && [ "$(readlink "$cmd" 2>/dev/null)" != "$APPDIR/dover" ]; then
  echo "install.sh: $cmd already exists and is not Dover's. Move it away, then run this again." >&2
  exit 1
fi

mkdir -p "$APPDIR" "$PREFIX/bin" "$PREFIX/share/applications" "$PREFIX/share/metainfo"
tmp="$MANIFEST.new"
: > "$tmp"
put() { # put <mode> <from> <to>
  mkdir -p "$(dirname "$3")"
  cp -f "$2" "$3.new" && chmod "$1" "$3.new" && mv -f "$3.new" "$3"
  echo "$3" >> "$tmp"
}

put 755 "$HERE/dover" "$APPDIR/dover"
# A copy of this script stays with it, so it can be removed after this folder is gone.
put 755 "$HERE/install.sh" "$APPDIR/install.sh"
for f in LICENSE THIRD_PARTY_NOTICES.md README.md; do
  if [ -f "$HERE/$f" ]; then put 644 "$HERE/$f" "$APPDIR/$f"; fi
done
if [ -d "$HERE/licenses" ]; then
  for f in "$HERE"/licenses/*; do
    if [ -f "$f" ]; then put 644 "$f" "$APPDIR/licenses/$(basename "$f")"; fi
  done
fi

ln -sf "$APPDIR/dover" "$cmd"
echo "$cmd" >> "$tmp"

for s in $SIZES; do
  src="$HERE/share/icons/hicolor/${s}x${s}/apps/$ID.png"
  if [ -f "$src" ]; then put 644 "$src" "$PREFIX/share/icons/hicolor/${s}x${s}/apps/$ID.png"; fi
done
put 644 "$HERE/share/metainfo/$ID.metainfo.xml" "$PREFIX/share/metainfo/$ID.metainfo.xml"

# The launcher entry points at the installed copy, not at this folder.
desk="$PREFIX/share/applications/$ID.desktop"
sed "s|^Exec=.*|Exec=\"$APPDIR/dover\"|" "$HERE/share/applications/$ID.desktop" > "$desk.new"
chmod 644 "$desk.new" && mv -f "$desk.new" "$desk"
echo "$desk" >> "$tmp"

# An upgrade: what the earlier version installed and this one does not is removed.
if [ -f "$MANIFEST" ]; then remove_listed "$MANIFEST" "$tmp"; fi
mv -f "$tmp" "$MANIFEST"
refresh

echo "Dover is installed. Open it from your app launcher, or run \`$LINK\` in a terminal."
if [ "$scope" = user ]; then
  case ":$PATH:" in
    *":$PREFIX/bin:"*) ;;
    *) echo "To run \`$LINK\` from a terminal, add $PREFIX/bin to your PATH." ;;
  esac
fi
if [ "$scope" = system ]; then
  echo "Remove it any time with: sudo $APPDIR/install.sh --uninstall --system"
else
  echo "Remove it any time with: $APPDIR/install.sh --uninstall"
fi
