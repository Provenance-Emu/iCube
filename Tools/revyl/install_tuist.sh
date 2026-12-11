#!/usr/bin/env bash
# Install the pinned Tuist release for Revyl's cloud build and print the path of its binary.
#
#   tuist=$(Tools/revyl/install_tuist.sh) && "$tuist" generate --no-open
#
# Downloads tuist.zip from the tuist/tuist GitHub release and refuses it unless its sha256 matches
# the value below, so the build never runs an unverified installer. Keep TUIST_VERSION in step with
# TUIST_VERSION in .github/workflows/tests.yml; the sha256 is the tuist.zip line of that release's
# SHASUMS256.txt.
set -euo pipefail

TUIST_VERSION=4.200.0
TUIST_SHA256=4a2feb9d95a22542023f8eea0f0bdec606a321c0f19da1739d1ad785bbcd78dc

# Only the verified zip is cached. Every run checks its sha256 again and unpacks it afresh, so a
# stale, damaged or edited install in the cache is never run, and a new sha256 for the same
# version is a different cache entry.
cache="${TUIST_INSTALL_DIR:-$HOME/.cache/icube-tuist}"
zip="$cache/tuist-$TUIST_VERSION-$TUIST_SHA256.zip"
dest="$cache/$TUIST_VERSION-${TUIST_SHA256:0:12}"
mkdir -p "$cache"

verified() { [[ -f "$1" && "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$TUIST_SHA256" ]]; }

if ! verified "$zip"; then
  download="$zip.download.$$"
  trap 'rm -f "$download"' EXIT
  curl -fsSL --retry 3 -o "$download" \
    "https://github.com/tuist/tuist/releases/download/$TUIST_VERSION/tuist.zip"
  if ! verified "$download"; then
    echo "error: tuist.zip $TUIST_VERSION has sha256 $(shasum -a 256 "$download" | cut -d' ' -f1), expected $TUIST_SHA256" >&2
    exit 1
  fi
  mv -f "$download" "$zip"
fi

unpacked=$(mktemp -d "$cache/.unpack.XXXXXX")
unzip -q "$zip" -d "$unpacked"
rm -rf "$dest"
mv "$unpacked" "$dest"
echo "$dest/tuist"
