#!/usr/bin/env bash
# CI: put the pinned, published Dolphin core (Tools/core/core-pin.json) into build/xcframework and
# its dSYMs beside it, both checked against the sha256 in the pin. The app embeds this core.
set -euo pipefail
fetch="python3 Tools/core/fetch_core.py"
tag=$($fetch --pin tag)
if ! git diff --quiet "$tag" -- Source/Core Source/iOS/Library Externals CMake CMakeLists.txt BuildiOSXCFramework.py; then
  echo "::warning::Core sources differ from $tag. This app embeds the published core. Build and verify a new core release and update the pin to ship core changes."
fi
# --strict replaces anything else in build/xcframework and checks every unpacked file by sha256.
$fetch --strict
dir=$(mktemp -d "$RUNNER_TEMP/dolphin-release.XXXXXX")
symbols=$($fetch --download dsyms)
ditto -x -k "$symbols" "$dir"
echo "DOL_RELEASE_SYMBOLS=$dir/PVlibDolphin.dSYMs" >> "$GITHUB_ENV"
