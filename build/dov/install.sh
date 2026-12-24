#!/bin/sh
# Install dov, Dover's command-line collection runner, on macOS or Linux. usedover.app serves this
# file as /dov/install.sh:
#
#   curl -fsSL https://usedover.app/dov/install.sh | sh
#
# It reads the signed release list the app's updater reads, picks this machine's dov archive and
# checks its size and SHA-256 against the list. On Linux it also checks the list's signature with
# the release keys built into Dover (OpenSSL 3 does the Ed25519 check). On macOS, whose OpenSSL
# can't, it checks instead that dov itself is signed with our Developer ID.
#
# dov goes to ~/.dov/bin, or $DOV_INSTALL/bin, and that folder is added to PATH in your shell's
# startup file, unless --no-modify-path is given. In GitHub Actions it is added to $GITHUB_PATH.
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
# The Apple Developer team that signs dov for macOS. "adhoc" while releases are signed ad hoc:
# then only the signature's seal over dov is checked, not who made it.
TEAM_ID="@TEAM_ID@"

say() { printf '%s\n' "$*"; }
die() { printf 'dov install: %s\n' "$*" >&2; exit 1; }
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

# The signature file is DVUP | version 1 | key id (32) | Ed25519 signature (64) | ML-DSA-65 (3309).
# The Ed25519 half signs len(ctx) | ctx | len(channel) | channel | the manifest's bytes.
verify_list() { # verify_list <manifest.json> <manifest.sig> <work dir>
  has openssl || die "needs openssl to check the release signature"
  # pkeyutl -rawin, which Ed25519 needs, came in OpenSSL 3.
  case "$(openssl version 2>/dev/null)" in
    "OpenSSL "[3-9].*|"OpenSSL "[1-9][0-9]*) ;;
    *) die "needs OpenSSL 3 or later to check the release signature, and this system has $(openssl version 2>/dev/null). Download dov from https://usedover.app/download instead" ;;
  esac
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

# The requirement codesign checks: a Developer ID certificate that Apple issued, for our team.
verify_mac_binary() { # verify_mac_binary <dov>
  if [ "$TEAM_ID" = adhoc ]; then
    codesign --verify --strict "$1" 2>/dev/null || die "dov's code signature does not verify"
    return 0
  fi
  printf '%s' "$TEAM_ID" | grep -Eq '^[A-Z0-9]{10}$' || die "this copy of the script doesn't name the team that signs dov"
  req="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_ID\""
  codesign --verify --strict -R="$req" "$1" 2>/dev/null || die "dov is not signed with Dover's Developer ID"
}

# Adds a line to put <dir> on PATH to the startup file of the shell in $SHELL, once.
add_to_path() { # add_to_path <dir>
  case "${SHELL##*/}" in
    zsh) rc="${ZDOTDIR:-$HOME}/.zshrc"; line="export PATH=\"$1:\$PATH\"" ;;
    bash) if [ "$(uname -s)" = Darwin ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi
          line="export PATH=\"$1:\$PATH\"" ;;
    fish) rc="$HOME/.config/fish/config.fish"; line="fish_add_path \"$1\"" ;;
    *) rc="$HOME/.profile"; line="export PATH=\"$1:\$PATH\"" ;;
  esac
  added_to="$rc"
  if [ -f "$rc" ] && grep -Fq "$1" "$rc"; then return 0; fi
  mkdir -p "$(dirname "$rc")"
  printf '\n# dov\n%s\n' "$line" >> "$rc"
  say "Added $1 to PATH in $rc. Open a new terminal, or run: $line"
}

main() {
  modify_path=1
  added_to=""
  for arg in "$@"; do
    case "$arg" in
      --no-modify-path) modify_path=0 ;;
      *) die "unknown option $arg" ;;
    esac
  done

  case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) die "this installs dov on macOS and Linux; for Windows see https://usedover.app/download" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) die "no dov build for $(uname -m); see https://usedover.app/download" ;;
  esac
  # A Mac on Apple silicon reports x86_64 to a shell running under Rosetta.
  if [ "$os" = macos ] && [ "$arch" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then arch=aarch64; fi
  platform="$os-$arch"
  has tar || die "needs tar"

  tmp=$(mktemp -d 2>/dev/null) || die "can't make a temporary folder"
  [ -n "$tmp" ] && [ -d "$tmp" ] || die "can't make a temporary folder"
  trap 'rm -rf -- "$tmp"' EXIT
  trap 'exit 130' INT TERM

  fetch "$FEED/v1/$CHANNEL/manifest.json" "$tmp/manifest.json" || die "can't reach $FEED"
  if [ "$os" = linux ]; then
    fetch "$FEED/v1/$CHANNEL/manifest.sig" "$tmp/manifest.sig" || die "can't reach $FEED"
    verify_list "$tmp/manifest.json" "$tmp/manifest.sig" "$tmp"
  fi

  flat=$(tr -d ' \t\r\n' < "$tmp/manifest.json")
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  expires=$(printf '%s' "$flat" | sed -n 's/.*"expires":"\([^"]*\)".*/\1/p')
  [ -n "$expires" ] && [ "$now" != "$expires" ] && [ "$(printf '%s\n%s\n' "$now" "$expires" | LC_ALL=C sort | head -n 1)" = "$now" ] \
    || die "the release list has expired; try again later"
  cli=$(printf '%s' "$flat" | sed -n 's/.*"cli":{\(\("[^"]*":{[^}]*},\{0,1\}\)*\)}.*/\1/p')
  entry=$(printf '%s' "$cli" | sed -n "s/.*\"$platform\":{\([^}]*\)}.*/\1/p")
  [ -n "$entry" ] || die "no dov build for $platform in the current release"
  path=$(printf '%s' "$entry" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
  size=$(printf '%s' "$entry" | sed -n 's/.*"size":\([0-9]*\).*/\1/p')
  want=$(printf '%s' "$entry" | sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p')
  case "$path" in /v1/artifacts/*/dov-*-"$platform".tar.gz) ;; *) die "unexpected download path in the release list" ;; esac
  case "$path" in *..*) die "unexpected download path in the release list" ;; esac
  [ -n "$size" ] && [ "${#want}" = 64 ] || die "the release list is missing the size or checksum"

  file=${path##*/}
  say "Downloading $file"
  fetch "$FEED$path" "$tmp/$file" "$size" || die "the download failed"
  [ "$(wc -c < "$tmp/$file" | tr -d ' ')" = "$size" ] || die "the download has the wrong size"
  [ "$(sha256 "$tmp/$file")" = "$want" ] || die "the download's checksum does not match"

  mkdir "$tmp/x"
  tar -xzf "$tmp/$file" -C "$tmp/x" --no-same-owner
  bin="$tmp/x/${file%.tar.gz}/dov"
  [ -f "$bin" ] && [ ! -L "$bin" ] || die "the download holds no dov"
  if [ "$os" = macos ]; then verify_mac_binary "$bin"; fi

  [ -n "${HOME:-}" ] || [ -n "${DOV_INSTALL:-}" ] || die "HOME is not set"
  root="${DOV_INSTALL:-$HOME/.dov}"
  # The folder goes into a line in your shell's startup file; these characters would run there.
  case "$root" in *[\"\`\$\\]*) die "$root has a character that can't go in a PATH line" ;; esac
  dest="$root/bin"
  mkdir -p "$dest"
  cp -f "$bin" "$dest/dov.new"
  chmod 755 "$dest/dov.new"
  mv -f "$dest/dov.new" "$dest/dov"
  say "dov is installed: $dest/dov ($("$dest/dov" --version 2>&1))"

  if [ -n "${GITHUB_PATH:-}" ]; then
    printf '%s\n' "$dest" >> "$GITHUB_PATH"
  elif [ "$modify_path" = 1 ]; then
    case ":$PATH:" in *":$dest:"*) ;; *) add_to_path "$dest" ;; esac
  fi
  if [ -n "$added_to" ]; then
    say "Run dov --help to start. To remove it, delete $root and the dov lines in $added_to."
  else
    say "Run dov --help to start. To remove it, delete $root."
  fi
}

main "$@"
