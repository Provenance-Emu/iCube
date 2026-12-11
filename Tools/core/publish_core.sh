#!/usr/bin/env bash
# Publish a core that CI built (core.yml, from build.yml / testflight.yml / release.yml or a
# build.yml export_core run) as a dolphin-core-<sha> release, then point Tools/core/core-pin.json
# at it. Commit the pin yourself after building the app against it (make core CORE_ARGS=--strict).
#
#   Tools/core/publish_core.sh <run-id> [title]
#
# <run-id> is any CI run on the core sources to publish, including one that reused an earlier
# run's build: the core is looked up by the name core.yml gives it, the digest of the run head's
# core inputs (fetch_core.py --build-name). That name proves the build came from exactly the
# inputs at the run's head commit, which becomes the pin's source_commit, even for a pull
# request run that built a merge checkout. Runs from forks are refused, and so are artifacts
# that a fork's run uploaded. Needs gh with write access to the repository.
set -euo pipefail
run_id=${1:?usage: publish_core.sh <run-id> [title]}
repo=$(python3 Tools/core/fetch_core.py --pin repo)

read -r sha run_repo head_repo < <(gh api "repos/$repo/actions/runs/$run_id" \
  --jq '"\(.head_sha) \(.repository.id) \(.head_repository.id)"')
if [[ "$run_repo" != "$head_repo" ]]; then
  echo "error: run $run_id is from a fork (head repository $head_repo); publish only this repository's runs" >&2
  exit 1
fi
git cat-file -e "$sha^{commit}" 2>/dev/null || git fetch --quiet origin "$sha"
name=$(python3 Tools/core/fetch_core.py --build-name "$sha")

# The newest unexpired build with that name from a run of this repository's own branches.
read -r artifact_id producer < <(gh api "repos/$repo/actions/artifacts?name=$name&per_page=20" \
  --jq '[.artifacts[] | select((.expired | not) and .workflow_run.repository_id == .workflow_run.head_repository_id)][0] | "\(.id // "") \(.workflow_run.id // "")"')
if [[ -z "$artifact_id" ]]; then
  echo "error: no unexpired $name from this repository: the core inputs at ${sha:0:10} were not built" \
       "by CI (run $run_id built a different checkout, or the build expired)" >&2
  exit 1
fi
[[ "$producer" == "$run_id" ]] || echo "Run $run_id reused $name from run $producer; publishing that build."

title=${2:-"Dolphin core built from ${sha:0:10}"}
tag="dolphin-core-${sha:0:10}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

gh run download "$producer" -R "$repo" -n "$name" -D "$work"
(cd "$work" && shasum -a 256 PVlibDolphin.dSYMs.zip PVlibDolphin.xcframework.zip > SHA256SUMS)

gh release create "$tag" -R "$repo" --prerelease --target "$sha" --title "$title" \
  --notes "Five arm64 PVlibDolphin frameworks (iOS, iOS Simulator, tvOS, tvOS Simulator, Mac Catalyst) and their dSYMs, built from the core inputs at $sha ($name) by run https://github.com/$repo/actions/runs/$producer." \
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
