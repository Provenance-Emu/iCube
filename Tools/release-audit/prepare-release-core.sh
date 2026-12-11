#!/usr/bin/env bash
# CI: put the Dolphin core the app embeds into build/xcframework, and its dSYMs in
# $DOL_RELEASE_SYMBOLS (<sdk>.dSYM, which check_device_core.py and the Sentry uploads read).
#
# - DOL_CORE_ARTIFACT_DIR set: the core core.yml built from this checkout's sources, because they
#   are newer than the pin (PVlibDolphin.xcframework.zip + PVlibDolphin.dSYMs.zip).
# - Otherwise: the pinned release (Tools/core/core-pin.json), checked against its sha256. If the
#   core sources are newer than the pin, this fails instead of shipping the older core.
set -euo pipefail
fetch="python3 Tools/core/fetch_core.py"
dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dolphin-release.XXXXXX")
if [[ -n "${DOL_CORE_ARTIFACT_DIR:-}" ]]; then
  echo "::notice::Core sources are newer than $($fetch --pin tag); this build embeds the core built from them in CI. Publish it and bump Tools/core/core-pin.json to make it the pin."
  $fetch --install-archive "$DOL_CORE_ARTIFACT_DIR/PVlibDolphin.xcframework.zip"
  symbols="$DOL_CORE_ARTIFACT_DIR/PVlibDolphin.dSYMs.zip"
  source=ci-build
else
  if [[ "$($fetch --freshness)" != fresh ]]; then
    echo "::error::Core sources are newer than $($fetch --pin tag), and no core built from them was supplied (DOL_CORE_ARTIFACT_DIR). The workflow must take its core from core.yml."
    exit 1
  fi
  # --strict reinstalls from the verified zip, replacing anything else in build/xcframework.
  $fetch --strict
  symbols=$($fetch --download dsyms)
  source=pin
fi
ditto -x -k "$symbols" "$dir"
echo "DOL_RELEASE_SYMBOLS=$dir/PVlibDolphin.dSYMs" >> "$GITHUB_ENV"
echo "DOL_CORE_SOURCE=$source" >> "$GITHUB_ENV"
echo "DOL_CORE_DSYMS_ZIP=$symbols" >> "$GITHUB_ENV"
