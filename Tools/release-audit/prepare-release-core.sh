#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d "$RUNNER_TEMP/dolphin-release.XXXXXX")
tag=dolphin-core-7be9c96ee1
if ! git diff --quiet "$tag" -- Source/Core Source/iOS/Library Externals CMake CMakeLists.txt BuildiOSXCFramework.py; then
  echo "::warning::Core sources differ from $tag. This app embeds the published core. Build and verify a new core release and update the pin to ship core changes."
fi
git diff --exit-code "$tag" -- build/xcframework
gh release download "$tag" -R "$GITHUB_REPOSITORY" -p PVlibDolphin.dSYMs.zip -D "$dir"
cd "$dir"
echo '0fc0fdf94e33fec028af2086115cbb6fb01889dc2a80e371359562f56f4ba42b  PVlibDolphin.dSYMs.zip' | shasum -a 256 -c -
ditto -x -k PVlibDolphin.dSYMs.zip .
echo "DOL_RELEASE_SYMBOLS=$dir/PVlibDolphin.dSYMs" >> "$GITHUB_ENV"
