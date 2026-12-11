#!/usr/bin/env bash
# Publish a core that CI built (core.yml, from build.yml / testflight.yml / release.yml or a
# build.yml export_core run) as a dolphin-core-<sha> release, then point Tools/core/core-pin.json
# at it. Commit the pin yourself after building the app against it (make core CORE_ARGS=--strict).
#
#   Tools/core/publish_core.sh <run-id> [title]
#
# The run's head commit is the core's source commit. Needs gh with write access to the repository.
set -euo pipefail
run_id=${1:?usage: publish_core.sh <run-id> [title]}
repo=$(python3 Tools/core/fetch_core.py --pin repo)
sha=$(gh run view "$run_id" -R "$repo" --json headSha -q .headSha)
title=${2:-"Dolphin core built from ${sha:0:10}"}
tag="dolphin-core-${sha:0:10}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

artifacts=$(gh api "repos/$repo/actions/runs/$run_id/artifacts" \
  --jq '[.artifacts[] | select(.name | startswith("PVlibDolphin-core-")) | .name] | .[]')
[[ $(wc -l <<<"$artifacts") -eq 1 && -n "$artifacts" ]] || { echo "error: run $run_id has no single PVlibDolphin-core-* artifact" >&2; exit 1; }
gh run download "$run_id" -R "$repo" -n "$artifacts" -D "$work"
(cd "$work" && shasum -a 256 PVlibDolphin.dSYMs.zip PVlibDolphin.xcframework.zip > SHA256SUMS)

gh release create "$tag" -R "$repo" --prerelease --target "$sha" --title "$title" \
  --notes "Five arm64 PVlibDolphin frameworks (iOS, iOS Simulator, tvOS, tvOS Simulator, Mac Catalyst) and their dSYMs, built from $sha by run https://github.com/$repo/actions/runs/$run_id." \
  "$work/PVlibDolphin.xcframework.zip" "$work/PVlibDolphin.dSYMs.zip" "$work/SHA256SUMS"

python3 - "$tag" "$sha" "$work/SHA256SUMS" <<'PY'
import json, sys
from pathlib import Path
tag, sha, sums = sys.argv[1:]
digests = {name: digest for digest, name in (line.split() for line in Path(sums).read_text().splitlines())}
path = Path('Tools/core/core-pin.json')
pin = json.loads(path.read_text())
pin.update(tag=tag, source_commit=sha)
pin['xcframework']['sha256'] = digests[pin['xcframework']['asset']]
pin['dsyms']['sha256'] = digests[pin['dsyms']['asset']]
path.write_text(json.dumps(pin, indent=2) + '\n')
PY
echo "Published $tag and updated Tools/core/core-pin.json. Next: make core CORE_ARGS=--strict, build, commit the pin."
