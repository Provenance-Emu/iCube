#!/usr/bin/env bash
# Run an xcodebuild command with its full output in a raw log and a short version in the job log.
#
#   Tools/ci/xcodebuild-filtered.sh <raw-log> <command> [args...]
#
# GitHub truncates a job log that grows too large, and a full archive build does. The console
# gets xcbeautify (errors and warnings, as GitHub annotations); the raw log keeps every line and
# is appended to, so several builds can share one file for the failure-artifact upload.
#
# xcbeautify drops Run Script phase output, and a failing Run Script phase prints no `error:`
# line. So when the command fails this prints, from the raw log: every `: error:` diagnostic,
# the "The following build commands failed" block, and the last 100 lines.
set -uo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <raw-log> <command> [args...]" >&2
  exit 2
fi
log=$1
shift
mkdir -p "$(dirname "$log")"

if ! command -v xcbeautify >/dev/null 2>&1 && command -v brew >/dev/null 2>&1; then
  brew install xcbeautify >/dev/null 2>&1 || true
fi
if command -v xcbeautify >/dev/null 2>&1; then
  formatter=(xcbeautify --quiet --renderer github-actions)
else
  echo "::warning::xcbeautify unavailable; showing only error, warning and result lines"
  formatter=(grep -E --line-buffered ': (fatal )?(error|warning):|\*\* .* (SUCCEEDED|FAILED) \*\*|^Testing failed|^Test Suite .* (passed|failed)')
fi

start_line=$(( $( [ -f "$log" ] && wc -l <"$log" || echo 0 ) + 1 ))
"$@" 2>&1 | tee -a "$log" | "${formatter[@]}"
status=${PIPESTATUS[0]}

if [ "$status" -ne 0 ]; then
  this_run=$(tail -n "+$start_line" "$log")
  echo "::group::Errors from the raw log"
  grep -E ': (fatal )?error:' <<<"$this_run" | sort -u | head -200 || true
  echo "::endgroup::"
  echo "::group::Failed build commands"
  sed -n '/The following build commands failed/,/^$/p' <<<"$this_run" || true
  echo "::endgroup::"
  echo "::group::Last 100 raw lines"
  tail -n 100 <<<"$this_run"
  echo "::endgroup::"
  echo "::error::$1 exited with status $status; the full raw log is uploaded as an artifact"
fi
exit "$status"
