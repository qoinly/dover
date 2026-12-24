#!/bin/sh
# Install Dover on Linux or macOS in one line. usedover.app serves this file as /install.sh:
#
#   curl -fsSL https://usedover.app/install.sh | sh
#   curl -fsSL https://usedover.app/install.sh | sudo sh -s -- --system    (Linux, for all users)
#
# It reads the same release list the app's updater reads, downloads this machine's build of the
# current release and checks its size and SHA-256 against that list. It installs the current
# release even while that release is still rolling out to the app.
#
# Linux: the list's signature is checked with the release keys built into Dover, and the
# install.sh inside the tarball runs with the options given here.
#
# macOS: the list's signature is checked when an OpenSSL 3 openssl is on PATH. Stock macOS has
# only LibreSSL, which can't, and then the list is trusted as it comes over HTTPS, the same way
# as this script. The app's updater checks the signature on every update. Dover goes to
# /Applications, or to ~/Applications when this user can't write there; an older Dover there goes
# to the Trash first. Files downloaded here carry no quarantine flag, so macOS opens Dover
# without asking. The download is deleted at the end.
#
# Everything runs inside main, so a download cut short runs nothing.
set -eu

FEED="https://updates.usedover.app"
CHANNEL="stable"
CTX="dover-update-v1"
# The release keys, as in src/modules/update/keys.zig, whose tests check this list: key id, then
# its Ed25519 public key.
KEYS="
e908ae45a677b80e81b64b78ff9426fe1c25150c7fe12e2870a7670054e8f950 be286f753d097bba9c39305f83260d5ea8edb9ab86ce905b84a148e8ab165329
2e7f83d83727b01713a3c6721c2696ca67db1d9b74ed743ee31fa6b9d650abc6 fbf961f44f07e8a7ccc75bae7fed8c6fbf9e66a6dbe8169f1e1fb0f1fe55a62c
"
APP_ID="app.usedover.dover"
LEGACY_ID="io.qoinly.dover"
# The Apple Developer team that signs Dover for macOS. "adhoc" while releases are signed ad hoc:
# then only the signature's seal over the app is checked, not who made it.
TEAM_ID="@TEAM_ID@"
LIST_MAX=1048576

say() { printf '%s\n' "$*"; }
die() { printf 'dover install: %s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }

fetch() { # fetch <url> <file> [<most bytes>]
  if has curl; then curl -fsSL --proto '=https' --tlsv1.2 ${3:+--max-filesize "$3"} -o "$2" "$1"
  elif has wget; then wget -q --https-only --max-redirect=0 -O "$2" "$1"
  else die "needs curl or wget"; fi
}

sha256() {
  if has sha256sum; then sha256sum "$1" | cut -d' ' -f1
  elif has shasum; then shasum -a 256 "$1" | cut -d' ' -f1
  else die "needs sha256sum or shasum"; fi
}

hex() { od -An -v -tx1 | tr -d ' \n'; }

# Hex to bytes with POSIX printf, which reads octal escapes but not hex ones.
unhex() {
  printf "$(printf '%s' "$1" | sed 's/../& /g' | awk '{
    for (i = 1; i <= NF; i++)
      printf "\\%03o", (index("0123456789abcdef", substr($i, 1, 1)) - 1) * 16 + index("0123456789abcdef", substr($i, 2, 1)) - 1
  }')"
}

# True when openssl is OpenSSL 3 or later: pkeyutl -rawin, which Ed25519 needs, came in 3.
openssl3() {
  has openssl || return 1
  case "$(openssl version 2>/dev/null)" in
    "OpenSSL "[3-9].*|"OpenSSL "[1-9][0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

# The signature file is DVUP | version 1 | key id (32) | Ed25519 signature (64) | ML-DSA-65 (3309).
# The Ed25519 half signs len(ctx) | ctx | len(channel) | channel | the manifest's bytes.
verify() { # verify <manifest.json> <manifest.sig> <work dir>
  [ "$(wc -c < "$2" | tr -d ' ')" = 3410 ] || die "the release signature has the wrong size"
  [ "$(dd if="$2" bs=1 count=5 2>/dev/null | hex)" = "4456555001" ] || die "the release signature has the wrong format"
  id=$(dd if="$2" bs=1 skip=5 count=32 2>/dev/null | hex)
  pub=$(printf '%s\n' "$KEYS" | awk -v id="$id" '$1 == id { print $2 }')
  [ -n "$pub" ] || die "the release list is signed by a key this script doesn't know"
  dd if="$2" bs=1 skip=37 count=64 of="$3/ed.sig" 2>/dev/null
  { unhex "302a300506032b6570032100$pub"; } > "$3/pub.der"
  openssl pkey -pubin -inform DER -in "$3/pub.der" -out "$3/pub.pem" 2>/dev/null || die "openssl can't read an Ed25519 key"
  { unhex "$(printf '%02x' ${#CTX})"; printf '%s' "$CTX"; unhex "$(printf '%02x' ${#CHANNEL})"; printf '%s' "$CHANNEL"; cat "$1"; } > "$3/signed"
  openssl pkeyutl -verify -pubin -inkey "$3/pub.pem" -rawin -in "$3/signed" -sigfile "$3/ed.sig" >/dev/null 2>&1 \
    || die "the release list's signature does not verify"
}

# Reads the release list into flat, after checking it hasn't expired.
read_list() { # read_list <manifest.json>
  flat=$(tr -d ' \t\r\n' < "$1")
  expires=$(printf '%s' "$flat" | sed -n 's/.*"expires":"\([^"]*\)".*/\1/p')
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  [ -n "$expires" ] && [ "$now" != "$expires" ] && [ "$(printf '%s\n%s\n' "$now" "$expires" | LC_ALL=C sort | head -n 1)" = "$now" ] \
    || die "the release list has expired; try again later"
}

# Sets path, size and want from the list's community entry for <platform>.
read_entry() { # read_entry <platform> <name in messages>
  community=$(printf '%s' "$flat" | sed -n 's/.*"community":{\(\("[^"]*":{[^}]*},\{0,1\}\)*\)}.*/\1/p')
  entry=$(printf '%s' "$community" | sed -n "s/.*\"$1\":{\([^}]*\)}.*/\1/p")
  [ -n "$entry" ] || die "no $2 build in the current release"
  path=$(printf '%s' "$entry" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
  size=$(printf '%s' "$entry" | sed -n 's/.*"size":\([0-9]*\).*/\1/p')
  want=$(printf '%s' "$entry" | sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p')
  case "$path" in *..*) die "unexpected download path in the release list" ;; esac
  [ -n "$size" ] && [ "${#want}" = 64 ] || die "the release list is missing the size or checksum"
}

download() { # download <into dir>
  file=${path##*/}
  fetch "$FEED$path" "$1/$file" "$size" || die "the download failed"
  [ "$(wc -c < "$1/$file" | tr -d ' ')" = "$size" ] || die "the download has the wrong size"
  [ "$(sha256 "$1/$file")" = "$want" ] || die "the download's checksum does not match"
}

linux_main() {
  case "$(uname -m)" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) die "no Linux build for $(uname -m); see https://usedover.app/download" ;;
  esac
  has tar || die "needs tar"
  openssl3 || die "needs OpenSSL 3 or later to check the release signature, and this system has $(openssl version 2>/dev/null || echo none). Download the .tar.gz from https://usedover.app/download instead"

  fetch "$FEED/v1/$CHANNEL/manifest.json" "$tmp/manifest.json" "$LIST_MAX" || die "can't reach $FEED"
  fetch "$FEED/v1/$CHANNEL/manifest.sig" "$tmp/manifest.sig" 3410 || die "can't reach $FEED"
  verify "$tmp/manifest.json" "$tmp/manifest.sig" "$tmp"
  read_list "$tmp/manifest.json"
  read_entry "linux-$arch" "Linux $arch"
  case "$path" in /v1/artifacts/*/dover-*-linux-"$arch".tar.gz) ;; *) die "unexpected download path in the release list" ;; esac

  say "Downloading ${path##*/}"
  download "$tmp"
  mkdir "$tmp/x"
  tar -xzf "$tmp/$file" -C "$tmp/x" --no-same-owner
  dir="$tmp/x/${file%.tar.gz}"
  [ -f "$dir/install.sh" ] && [ ! -L "$dir/install.sh" ] || die "the download holds no install.sh"
  sh "$dir/install.sh" "$@"
}

plist() { # plist <Info.plist> <key>
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

# Prints lt, eq or gt for two x.y.z versions. Anything after a "-" is left out.
vercmp() {
  awk -v a="${1%%-*}" -v b="${2%%-*}" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      if (x[i] + 0 < y[i] + 0) { print "lt"; exit }
      if (x[i] + 0 > y[i] + 0) { print "gt"; exit }
    }
    print "eq"
  }'
}

verify_app() { # verify_app <Dover.app>
  codesign --verify --deep --strict "$1" 2>/dev/null || die "Dover's code signature does not verify"
  [ "$TEAM_ID" = adhoc ] && return 0
  printf '%s' "$TEAM_ID" | grep -Eq '^[A-Z0-9]{10}$' || die "this copy of the script doesn't name the team that signs Dover"
  req="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_ID\""
  codesign --verify --deep --strict -R="$req" "$1" 2>/dev/null || die "Dover is not signed with Dover's Developer ID"
}

# What sits at <Dover.app>: none, ours <version>, legacy or other.
occupant() { # occupant <Dover.app>
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then echo none; return 0; fi
  case "$(plist "$1/Contents/Info.plist" CFBundleIdentifier)" in
    "$APP_ID") echo "ours $(plist "$1/Contents/Info.plist" CFBundleShortVersionString)" ;;
    "$LEGACY_ID") echo legacy ;;
    *) echo other ;;
  esac
}

# True when a process was started from inside <Dover.app>. The path is matched as text, not a
# pattern, and passed through the environment so awk's own command line never matches it.
running() { # running <Dover.app>
  ps -axww -o command= | DOVER_EXE="$1/Contents/MacOS/" awk 'index($0, ENVIRON["DOVER_EXE"]) == 1 { found = 1 } END { exit !found }'
}

# Moves <path> to the current user's Trash, under a new name when the Trash holds one already.
to_trash() { # to_trash <path>
  trash="$HOME/.Trash"
  mkdir -p "$trash"
  name="${1##*/}"
  target="$trash/$name"
  if [ -e "$target" ]; then target="$trash/${name%.app} $(date +%Y-%m-%d-%H%M%S).app"; fi
  [ ! -e "$target" ] || die "can't find a free name in the Trash for $name"
  mv "$1" "$target" || die "can't move $1 to the Trash"
}

# Asks on the terminal, which `curl | sh` leaves free; no terminal counts as no.
confirm() { # confirm <question>
  { printf '%s [y/N] ' "$1" > /dev/tty; } 2>/dev/null || return 1
  { read -r answer < /dev/tty; } 2>/dev/null || return 1
  case "$answer" in y|Y|yes|Yes|YES) return 0 ;; *) return 1 ;; esac
}

mac_main() {
  replace_legacy=0
  for arg in "$@"; do
    case "$arg" in
      --replace-legacy) replace_legacy=1 ;;
      *) die "unknown option $arg" ;;
    esac
  done
  case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    arm64) arch=aarch64 ;;
    *) die "no macOS build for $(uname -m)" ;;
  esac
  # A Mac on Apple silicon reports x86_64 to a shell running under Rosetta.
  if [ "$arch" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then arch=aarch64; fi
  platform="macos-$arch"
  [ -n "${HOME:-}" ] || die "HOME is not set"

  fetch "$FEED/v1/$CHANNEL/manifest.json" "$tmp/manifest.json" "$LIST_MAX" || die "can't reach $FEED"
  if openssl3; then
    fetch "$FEED/v1/$CHANNEL/manifest.sig" "$tmp/manifest.sig" 3410 || die "can't reach $FEED"
    verify "$tmp/manifest.json" "$tmp/manifest.sig" "$tmp"
  fi
  read_list "$tmp/manifest.json"
  version=$(printf '%s' "$flat" | sed -n 's/.*"version":"\([0-9][0-9.]*\)".*/\1/p')
  case "$version" in [0-9]*.[0-9]*.[0-9]*) ;; *) die "the release list has no version" ;; esac
  read_entry "$platform" "macOS $arch"
  case "$path" in "/v1/artifacts/$version/dover-$version-$platform.zip") ;; *) die "unexpected download path in the release list" ;; esac
  min_os=$(printf '%s' "$entry" | sed -n 's/.*"min_os":"\([0-9.]*\)".*/\1/p')
  os=$(sw_vers -productVersion)
  if [ -n "$min_os" ] && [ "$(vercmp "$os.0" "$min_os.0")" = lt ]; then
    die "Dover $version needs macOS $min_os or later, and this Mac runs $os"
  fi

  if [ -w /Applications ]; then dir=/Applications; else dir="$HOME/Applications"; mkdir -p "$dir"; fi
  dest="$dir/Dover.app"
  found=$(occupant "$dest")
  case "$found" in
    none) ;;
    "ours "*)
      have=${found#ours }
      case "$(vercmp "$have" "$version")" in
        eq) say "Dover $version is installed already: $dest"; return 0 ;;
        gt) say "Dover $have, newer than this release, is installed already: $dest"; return 0 ;;
      esac ;;
    legacy)
      if [ "$replace_legacy" = 0 ] && ! confirm "Dover Legacy is in $dir under the same name. Move it to the Trash and install the new Dover? Its workspaces stay on this Mac."; then
        die "Dover Legacy stays in $dir. To replace it, run: curl -fsSL https://usedover.app/install.sh | sh -s -- --replace-legacy"
      fi ;;
    *) die "another app named Dover.app is in $dir. Rename or remove it, then run this again" ;;
  esac
  if [ "$found" != none ] && running "$dest"; then die "the Dover in $dir is open. Quit it, then run this again"; fi

  say "Downloading Dover $version for $platform"
  download "$tmp"
  mkdir "$tmp/x"
  ditto -x -k "$tmp/$file" "$tmp/x" || die "can't unpack the download"
  [ "$(ls -A "$tmp/x")" = Dover.app ] || die "the download holds something other than Dover.app"
  app="$tmp/x/Dover.app"
  [ -d "$app" ] && [ ! -L "$app" ] || die "the download holds no Dover.app"
  [ "$(plist "$app/Contents/Info.plist" CFBundleIdentifier)" = "$APP_ID" ] || die "the download is not Dover"
  [ "$(plist "$app/Contents/Info.plist" CFBundleShortVersionString)" = "$version" ] || die "the download is not Dover $version"
  verify_app "$app"

  # Copied next to its place first, so the old Dover leaves only once the new one is whole.
  stage=$(mktemp -d "$dir/.dover-install.XXXXXX") || die "can't write to $dir"
  ditto --noqtn "$app" "$stage/Dover.app" || die "can't copy Dover to $dir"
  # The download took a while: what sits in Applications now must still be what was checked.
  [ "$(occupant "$dest")" = "$found" ] || die "Dover in $dir changed during the download. Run this again"
  if [ "$found" != none ]; then
    running "$dest" && die "the Dover in $dir was opened during the download. Quit it, then run this again"
    to_trash "$dest"
    case "$found" in legacy) say "Dover Legacy is in the Trash" ;; *) say "Dover ${found#ours } is in the Trash" ;; esac
  fi
  [ ! -e "$dest" ] && [ ! -L "$dest" ] || die "something appeared at $dest. Run this again"
  mv "$stage/Dover.app" "$dest" || die "can't move Dover into $dir"
  rmdir "$stage"
  stage=""

  say "Dover $version is installed: $dest"
  say "Open it from Launchpad or Spotlight, or run: open \"$dest\""
}

main() {
  tmp=$(mktemp -d 2>/dev/null) || die "can't make a temporary folder"
  [ -n "$tmp" ] && [ -d "$tmp" ] || die "can't make a temporary folder"
  stage=""
  trap 'rm -rf -- "$tmp"; if [ -n "$stage" ]; then rm -rf -- "$stage"; fi' EXIT
  trap 'exit 130' INT TERM
  case "$(uname -s)" in
    Linux) linux_main "$@" ;;
    Darwin) mac_main "$@" ;;
    *) die "this installs Dover on Linux and macOS; for Windows see https://usedover.app/download" ;;
  esac
}

main "$@"
