#!/usr/bin/env bash
# CI: print VERSION=<semver> and BUILD=<n> for the release tag <tag> (v2.1.0), for $GITHUB_ENV.
# The build number is read from the annotated tag scripts/release.sh writes ("release <v> build <n>"),
# and the version must be the one build.zig.zon carries at the tagged commit.
#   ci-release-env.sh <tag>
set -euo pipefail

TAG="${1:?tag}"
VERSION="${TAG#v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ci: $TAG is not a clean release tag" >&2; exit 1; }

# actions/checkout may leave the tag lightweight or missing; fetch the annotated tag object itself.
# The checkout keeps no credentials, so a private repository is read with GH_TOKEN for this one
# fetch, passed in the environment rather than on the command line.
if [ -n "${GH_TOKEN:-}" ]; then
  AUTH="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
    GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $AUTH" \
    git fetch -q --force origin "refs/tags/$TAG:refs/tags/$TAG"
  unset AUTH
else
  git fetch -q --force origin "refs/tags/$TAG:refs/tags/$TAG"
fi
[ "$(git cat-file -t "$TAG")" = tag ] || { echo "ci: $TAG is not an annotated tag" >&2; exit 1; }
# A tag moved after the run started would give this job another commit's build number.
if [ -n "${GITHUB_SHA:-}" ] && [ "$(git rev-parse "$TAG^{commit}")" != "$GITHUB_SHA" ]; then
  echo "ci: $TAG no longer points at $GITHUB_SHA, the commit this run builds" >&2; exit 1
fi
SUBJECT="$(git for-each-ref "refs/tags/$TAG" --format='%(contents:subject)')"
BUILD="$(printf '%s\n' "$SUBJECT" | sed -n "s/^release $VERSION build \([1-9][0-9]*\)\$/\1/p")"
[ -n "$BUILD" ] || { echo "ci: $TAG says '$SUBJECT', not 'release $VERSION build <n>'" >&2; exit 1; }

ZON_VERSION="$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)"
[ "$ZON_VERSION" = "$VERSION" ] || { echo "ci: build.zig.zon says $ZON_VERSION, the tag $VERSION" >&2; exit 1; }

echo "VERSION=$VERSION"
echo "BUILD=$BUILD"
