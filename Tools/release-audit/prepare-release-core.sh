#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d "$RUNNER_TEMP/dolphin-release.XXXXXX")
tag=dolphin-core-b3f36b87a6
if ! git diff --quiet "$tag" -- Source/Core Source/iOS/Library Externals CMake CMakeLists.txt BuildiOSXCFramework.py; then
  echo "::warning::Core sources differ from $tag. This app embeds the published core. Build and verify a new core release and update the pin to ship core changes."
fi
git diff --exit-code "$tag" -- build/xcframework
gh release download "$tag" -R "$GITHUB_REPOSITORY" -p PVlibDolphin.dSYMs.zip -D "$dir"
cd "$dir"
echo 'b1d42206c2e9791156b8715a8ab89f4419f70b3019c0110d0ec40f7b5a6d65bf  PVlibDolphin.dSYMs.zip' | shasum -a 256 -c -
ditto -x -k PVlibDolphin.dSYMs.zip .
echo "DOL_RELEASE_SYMBOLS=$dir/PVlibDolphin.dSYMs" >> "$GITHUB_ENV"
