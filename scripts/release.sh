#!/usr/bin/env bash
# Builds a Dover release. Run on a macOS host: only a Mac can link the macOS .app, and it also
# cross-compiles the Windows artifacts (see build.zig's SDK handling). Builds every distributable
# artifact for <version> under dist/ and prints their hashes. Dover ships as a direct download, so
# nothing here goes to a package manager.
#
# A clean semver (1.0.1) builds the release app id app.usedover.dover (a -suffix would build the dev
# id, so it is rejected here, see below).
#
# <build> is the release's build number, the same on every platform (footer, About, Android
# versionCode, Apple CFBundleVersion). It is YYYYMMDDNN: the release date in Jakarta time and the
# day's release count, 2026121501 for the first release on 15 December 2026. Leave it out and the
# next one is worked out from today's date and the tags. It must be higher than every earlier
# release's; each tag records its build ("release <version> build <n>"), and the check reads them.
#
# The default is a dry run: build, hashes and dist/v1/stable/version.json, no pushes. Pass --publish
# to also bump build.zig.zon, commit 'release <version>', tag v<version> and push.
#
#   scripts/release.sh <version> [<build>] [--publish]
set -euo pipefail

USAGE="usage: release.sh <version> [<build>] [--publish]"
VERSION="${1:-}"
BUILD=""
PUBLISH=0
if [ "${2:-}" = "--publish" ]; then
  PUBLISH=1; [ -z "${3:-}" ] || { echo "$USAGE"; exit 2; }
else
  BUILD="${2:-}"
  if [ "${3:-}" = "--publish" ]; then PUBLISH=1; elif [ -n "${3:-}" ]; then echo "$USAGE"; exit 2; fi
fi
case "$VERSION" in ""|--publish) echo "$USAGE"; exit 2 ;; esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "release: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "must run on macOS (the .app can only be linked on a Mac)"
command -v zig >/dev/null || die "zig not found"
# Clean semver only: a real release must build the app.usedover.dover app id. A -prerelease suffix
# would build app.usedover.dover.dev (see build.zig), which won't upgrade an installed release.
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be a clean semver like 1.0.1 (no -suffix); got '$VERSION'"

# The check below reads the tags, so it must see every release's, not only the ones fetched before.
if ! git -C "$ROOT" fetch -q --tags origin; then
  [ "$PUBLISH" -eq 0 ] || die "couldn't fetch tags from origin; the build number check needs them"
  echo "release: couldn't fetch tags from origin; checking the build against local tags only" >&2
fi
# The build number only goes up: Android refuses an update whose versionCode is not higher.
LAST_BUILD="$(git -C "$ROOT" for-each-ref refs/tags --format='%(contents:subject)' \
  | sed -n 's/^release .* build \([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"

# YYYYMMDDNN in Jakarta time, so the date doesn't depend on the machine's time zone.
TODAY="$(TZ=Asia/Jakarta date +%Y%m%d)"
if [ -z "$BUILD" ]; then
  N=1
  if [ -n "$LAST_BUILD" ] && [ "${LAST_BUILD:0:8}" = "$TODAY" ]; then N=$((10#${LAST_BUILD:8:2} + 1)); fi
  [ "$N" -le 99 ] || die "today already has 99 releases"
  BUILD="$TODAY$(printf '%02d' "$N")"
fi
[[ "$BUILD" =~ ^20[0-9]{2}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])(0[1-9]|[1-9][0-9])$ ]] \
  || die "build must be YYYYMMDDNN, like ${TODAY}01; got '$BUILD'"
# Google Play's largest versionCode.
[ "$BUILD" -le 2100000000 ] || die "build $BUILD is past 2100000000, Play's largest versionCode"
[ -z "$LAST_BUILD" ] || [ "$BUILD" -gt "$LAST_BUILD" ] || die "build $BUILD is not above the last release's ($LAST_BUILD)"
echo "release: $VERSION build $BUILD"

TAG="v$VERSION"

# Publish preconditions, checked up front so the long build doesn't run before an avoidable failure.
if [ "$PUBLISH" -eq 1 ]; then
  # The release makes a clean 'release <version>' commit that must contain only the zon bump, so the
  # dover tree has to be clean first (dist/ and zig-pkg are gitignored and don't count).
  [ -z "$(git -C "$ROOT" status --porcelain)" ] || die "dover working tree not clean; commit or stash first"
  ! git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1 || die "tag $TAG already exists"
  # A release tag sits on main; the release workflow refuses any other.
  [ "$(git -C "$ROOT" symbolic-ref -q --short HEAD)" = main ] || die "release from main; switch to main first"
  git -C "$ROOT" fetch -q origin main || die "cannot fetch origin main"
  [ "$(git -C "$ROOT" rev-parse HEAD)" = "$(git -C "$ROOT" rev-parse origin/main)" ] \
    || die "local main differs from origin/main; pull or push first"
fi
OUT="$ROOT/dist"

# Filenames dist.sh emits for this version (STEM = dover-<version>-<os>-<arch>).
MAC_ARM_DMG="dover-$VERSION-macos-aarch64.dmg"; MAC_ARM_ZIP="dover-$VERSION-macos-aarch64.zip"
MAC_X64_DMG="dover-$VERSION-macos-x86_64.dmg";  MAC_X64_ZIP="dover-$VERSION-macos-x86_64.zip"
WIN_ARM_ZIP="dover-$VERSION-windows-aarch64.zip"; WIN_ARM_EXE="dover-$VERSION-windows-aarch64-setup.exe"
WIN_X64_ZIP="dover-$VERSION-windows-x86_64.zip";  WIN_X64_EXE="dover-$VERSION-windows-x86_64-setup.exe"

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# A clean -Dversion builds the release app id.
echo "release: building Dover $VERSION (release channel -> app.usedover.dover)"
rm -rf "$OUT"
for t in aarch64-macos.12.0 x86_64-macos.12.0 aarch64-windows x86_64-windows; do
  echo "  build $t"
  zig build dist -Dtarget="$t" -Dversion="$VERSION" -Dbuild="$BUILD" >/dev/null
done

ARTIFACTS=("$MAC_ARM_DMG" "$MAC_ARM_ZIP" "$MAC_X64_DMG" "$MAC_X64_ZIP"
           "$WIN_ARM_ZIP" "$WIN_ARM_EXE" "$WIN_X64_ZIP" "$WIN_X64_EXE")
for f in "${ARTIFACTS[@]}"; do
  [ -f "$OUT/$f" ] || die "expected artifact missing: dist/$f"
done

# What the site and the apps read to learn the current release, uploaded next to the update feed's
# manifest: <base>/v1/stable/version.json beside <base>/v1/stable/manifest.json.
mkdir -p "$OUT/v1/stable"
printf '{"version":"%s","build":%s,"date":"%s","channel":"stable"}\n' \
  "$VERSION" "$BUILD" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$OUT/v1/stable/version.json"

echo
echo "release: artifacts + hashes"
for f in "${ARTIFACTS[@]}"; do
  printf '  %-44s %s\n' "$f" "$(sha "$OUT/$f")"
done

if [ "$PUBLISH" -eq 0 ]; then
  echo
  echo "release: DRY RUN, nothing pushed. Re-run with --publish to release $TAG."
  echo "  on publish, dover build.zig.zon -> $VERSION, commit 'release $VERSION', tag $TAG, push."
  exit 0
fi

# The tree was checked clean above, so this commit carries only the version bump. Afterwards main
# holds a clean semver and local `zig build` defaults to the release app id; a -dev suffix
# ($VERSION-dev) returns local builds to the dev id.
echo
echo "release: bumping dover to $VERSION"
perl -0pi -e 's/\.version = "[^"]*"/.version = "'"$VERSION"'"/' "$ROOT/build.zig.zon"
grep -q "\.version = \"$VERSION\"" "$ROOT/build.zig.zon" || die "failed to bump build.zig.zon version"
git -C "$ROOT" add build.zig.zon
git -C "$ROOT" commit -q -m "release $VERSION"
git -C "$ROOT" tag -a "$TAG" -m "release $VERSION build $BUILD"
git -C "$ROOT" push -q
git -C "$ROOT" push -q origin "$TAG"
echo "  dover: committed 'release $VERSION', tagged $TAG, pushed"

echo
echo "release: done. The artifacts for $TAG are in dist/."
