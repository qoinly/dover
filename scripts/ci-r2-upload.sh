#!/usr/bin/env bash
# CI: upload one platform's Community release, or its dov runner (cli), to the public R2 bucket
# dover-updates, and that platform's part of the community or cli draft for `sign-update assemble`.
# A version is published once the signed list of either channel names it or a later version, or
# once v1/locks/<version> exists (written before `sign-update assemble`, so nothing changes while
# the list is signed). Its artifacts never change after that: an object already there stops the
# job. Before that they are a draft, and a rerun of the release replaces them, so a fix to the
# release jobs needs no new version; each replaced object is purged from the CDN. A prerelease on
# the beta list (2.1.0-beta.1) counts as published for every version, which only turns replacing off.
# Reads VERSION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY (a token scoped to the bucket) and
# R2_ENDPOINT from the environment; replacing a draft also needs CF_ZONE_ID and CF_PURGE_TOKEN (a
# token that can only purge the zone's cache).
#   ci-r2-upload.sh <platform> <ext> [cli]     (linux-x86_64 tar.gz | macos-aarch64 zip)
set -euo pipefail

PLATFORM="${1:?platform}"; EXT="${2:?ext}"; KIND="${3:-community}"
case "$KIND" in community|cli) ;; *) echo "ci: the third argument is cli or nothing" >&2; exit 1 ;; esac
: "${VERSION:?}" "${R2_ENDPOINT:?R2_ENDPOINT is not set}" "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}"
case "$R2_ENDPOINT" in https://.*) echo "ci: R2_ACCOUNT_ID is not set" >&2; exit 1 ;; esac
export AWS_DEFAULT_REGION=auto
BUCKET=dover-updates
if [ "$KIND" = cli ]; then STEM="dov-$VERSION-$PLATFORM"; else STEM="dover-$VERSION-$PLATFORM"; fi
UPDATE="$STEM.$EXT"
FILES=("$UPDATE")
if [ "$KIND" = community ]; then
  case "$PLATFORM" in
    macos-*) FILES+=("$STEM.dmg") ;;
    # Windows has no in-app install: the feed names the installer, and the app sends people to it.
    windows-*) UPDATE="$STEM-setup.exe"; FILES=("$UPDATE" "$STEM.zip") ;;
  esac
fi

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
size() { wc -c < "$1" | tr -d ' '; }
s3() { aws --endpoint-url "$R2_ENDPOINT" "$@"; }

for f in "${FILES[@]}"; do
  [ -f "dist/$f" ] || { echo "ci: dist/$f is missing" >&2; exit 1; }
done

# 0 when a is later than b, both plain X.Y.Z.
later() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<< "$1"; IFS=. read -r b1 b2 b3 <<< "$2"
  [ "$a1" -ne "$b1" ] && { [ "$a1" -gt "$b1" ]; return; }
  [ "$a2" -ne "$b2" ] && { [ "$a2" -gt "$b2" ]; return; }
  [ "$a3" -gt "$b3" ]
}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ci: $VERSION is not X.Y.Z" >&2; exit 1; }

# Any answer but "no such list" counts as published, so a failed read never opens a replace.
PUBLISHED=0
LIST="$(mktemp)"
for ch in stable beta; do
  if OUT="$(s3 s3api get-object --bucket "$BUCKET" --key "v1/$ch/manifest.json" "$LIST" 2>&1)"; then
    LIVE="$(jq -r '.version // empty' "$LIST")"
    if [[ ! "$LIVE" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || ! later "$VERSION" "$LIVE"; then PUBLISHED=1; fi
  else
    case "$OUT" in *NoSuchKey*|*"Not Found"*) ;; *) PUBLISHED=1 ;; esac
  fi
done
rm -f "$LIST"
if OUT="$(s3 s3api head-object --bucket "$BUCKET" --key "v1/locks/$VERSION" 2>&1)"; then
  PUBLISHED=1
else
  case "$OUT" in *"Not Found"*|*NoSuchKey*|*"(404)"*) ;; *) PUBLISHED=1 ;; esac
fi
if [ "$PUBLISHED" -eq 1 ]; then
  # If-None-Match: * writes only when no object has the key, in the one request, so neither a failed
  # check nor a race can replace a published artifact. R2 answers 412 when one exists.
  GUARD=(--if-none-match '*')
else
  GUARD=()
  echo "ci: $VERSION is not on a signed list yet; its uploads replace any earlier draft"
fi

# Drafts this run replaces; the CDN may hold the old bytes, so they are purged after the upload.
REPLACED=()
if [ "$PUBLISHED" -eq 0 ]; then
  for f in "${FILES[@]}"; do
    if OUT="$(s3 s3api head-object --bucket "$BUCKET" --key "v1/artifacts/$VERSION/$f" 2>&1)"; then
      REPLACED+=("https://updates.usedover.app/v1/artifacts/$VERSION/$f")
    else
      case "$OUT" in *"Not Found"*|*NoSuchKey*|*"(404)"*) ;; *) printf 'ci: checking %s failed:\n%s\n' "$f" "$OUT" >&2; exit 1 ;; esac
    fi
  done
  if [ "${#REPLACED[@]}" -gt 0 ]; then
    : "${CF_ZONE_ID:?replacing a draft purges the CDN: set the CF_ZONE_ID variable}"
    : "${CF_PURGE_TOKEN:?replacing a draft purges the CDN: set the CF_PURGE_TOKEN secret}"
  fi
fi

for f in "${FILES[@]}"; do
  if ! OUT="$(s3 s3api put-object --bucket "$BUCKET" --key "v1/artifacts/$VERSION/$f" --body "dist/$f" \
      ${GUARD[@]+"${GUARD[@]}"} --content-type application/octet-stream \
      --cache-control "public, max-age=31536000, immutable" 2>&1)"; then
    case "$OUT" in
      *PreconditionFailed*|*412*) echo "ci: v1/artifacts/$VERSION/$f is already published; a release never replaces one" >&2 ;;
      *) printf 'ci: uploading %s failed:\n%s\n' "$f" "$OUT" >&2 ;;
    esac
    exit 1
  fi
  echo "uploaded v1/artifacts/$VERSION/$f  $(size "dist/$f") bytes  sha256 $(sha "dist/$f")"
done

if [ "${#REPLACED[@]}" -gt 0 ]; then
  BODY="$(jq -nc '{files: $ARGS.positional}' --args "${REPLACED[@]}")"
  ANSWER="$(curl -fsS -X POST "https://api.cloudflare.com/client/v4/zones/$CF_ZONE_ID/purge_cache" \
    -H @<(printf 'Authorization: Bearer %s\n' "$CF_PURGE_TOKEN") -H "Content-Type: application/json" \
    --data "$BODY")" \
    || { echo "ci: purging the replaced drafts from the CDN failed" >&2; exit 1; }
  [ "$(printf '%s' "$ANSWER" | jq -r .success)" = true ] \
    || { echo "ci: the CDN refused the purge: $(printf '%s' "$ANSWER" | jq -c .errors)" >&2; exit 1; }
  echo "purged ${#REPLACED[@]} replaced draft(s) from the CDN"
fi

MIN_OS=""
case "$PLATFORM" in macos-*) MIN_OS=', "min_os": "12.0"' ;; esac
PART="dist/$KIND-$PLATFORM.json"
printf '{ "%s": { "url": "/v1/artifacts/%s/%s", "size": %s, "sha256": "%s"%s } }\n' \
  "$PLATFORM" "$VERSION" "$UPDATE" "$(size "dist/$UPDATE")" "$(sha "dist/$UPDATE")" "$MIN_OS" > "$PART"
s3 s3 cp --only-show-errors --cache-control "no-store" "$PART" "s3://$BUCKET/v1/drafts/$VERSION/$KIND-$PLATFORM.json"
cat "$PART"
