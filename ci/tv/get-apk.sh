#!/usr/bin/env bash
# Fetch BOWZR.apk from a release of this repository (published or draft) and verify its SHA-256.
#   get-apk.sh TAG [EXPECTED_SHA256]     (no expected hash: use the release's SHA256SUMS asset)
set -euo pipefail
TAG="$1"; WANT="${2:-}"; R="$GITHUB_REPOSITORY"
mkdir -p apk
# Drafts (unpublished CI candidates) are only listed for tokens with write access; this covers both.
REL=$(gh api "repos/$R/releases?per_page=50" --jq ".[] | select(.tag_name==\"$TAG\") | .id" | head -1)
[ -n "$REL" ] || { echo "No release with tag $TAG"; exit 1; }
asset() { gh api "repos/$R/releases/$REL/assets" --jq ".[] | select(.name==\"$1\") | .id"; }
APK_ID=$(asset BOWZR.apk); [ -n "$APK_ID" ] || { echo "Release $TAG has no BOWZR.apk"; exit 1; }
gh api -H "Accept: application/octet-stream" "repos/$R/releases/assets/$APK_ID" > apk/BOWZR.apk
if [ -z "$WANT" ]; then
  SUM_ID=$(asset SHA256SUMS); [ -n "$SUM_ID" ] || { echo "No expected hash given and no SHA256SUMS in $TAG"; exit 1; }
  WANT=$(gh api -H "Accept: application/octet-stream" "repos/$R/releases/assets/$SUM_ID" | grep -i "BOWZR.apk" | cut -c1-64)
fi
GOT=$(sha256sum apk/BOWZR.apk | cut -c1-64)
echo "tag $TAG  size $(stat -c %s apk/BOWZR.apk)  sha256 $GOT"
[ "${GOT,,}" = "${WANT,,}" ] || { echo "CHECKSUM MISMATCH: expected $WANT"; exit 1; }
mkdir -p out; echo "apk: $TAG · $(stat -c %s apk/BOWZR.apk) bytes · sha256 $GOT (verified)" > out/results.txt
