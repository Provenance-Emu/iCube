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

dest="${TUIST_INSTALL_DIR:-$HOME/.cache/icube-tuist}/$TUIST_VERSION"
if [[ -x "$dest/tuist" ]]; then
  echo "$dest/tuist"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 3 -o "$work/tuist.zip" \
  "https://github.com/tuist/tuist/releases/download/$TUIST_VERSION/tuist.zip"
actual=$(shasum -a 256 "$work/tuist.zip" | cut -d' ' -f1)
if [[ "$actual" != "$TUIST_SHA256" ]]; then
  echo "error: tuist.zip $TUIST_VERSION has sha256 $actual, expected $TUIST_SHA256" >&2
  exit 1
fi
mkdir -p "$work/unpacked"
unzip -q "$work/tuist.zip" -d "$work/unpacked"
mkdir -p "$(dirname "$dest")"
rm -rf "$dest"
mv "$work/unpacked" "$dest"
echo "$dest/tuist"
