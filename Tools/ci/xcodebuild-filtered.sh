#!/usr/bin/env bash
# Run an xcodebuild command with its full output in a raw log and a short version in the job log.
#
#   Tools/ci/xcodebuild-filtered.sh <raw-log> <command> [args...]
#
# GitHub truncates a job log that grows too large, and a full archive build does. The console
# gets xcbeautify (errors and warnings, as GitHub annotations); the raw log keeps every line and
# is appended to, so several builds can share one file for the failure-artifact upload.
#
# xcbeautify is installed by a workflow step that holds no secrets; this script never installs
# anything, because it runs inside signing steps. Without xcbeautify, or with
# XCODEBUILD_FORMATTER=grep (the TestFlight signing steps), it filters with grep instead.
#
# xcbeautify drops Run Script phase output, and a failing Run Script phase prints no `error:`
# line. So when the command fails this prints, from the raw log: every `error:` diagnostic (located or standalone),
# the "The following build commands failed" block, and the last 100 lines.
set -uo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <raw-log> <command> [args...]" >&2
  exit 2
fi
log=$1
shift
mkdir -p "$(dirname "$log")"

if [ "${XCODEBUILD_FORMATTER:-}" != grep ] && command -v xcbeautify >/dev/null 2>&1; then
  formatter=(xcbeautify --quiet --renderer github-actions)
else
  echo "::warning::xcbeautify unavailable; showing only error, warning and result lines"
  formatter=(grep -E --line-buffered '(^|: )(fatal )?(error|warning):|\*\* .* (SUCCEEDED|FAILED) \*\*|^Testing failed|^Test Suite .* (passed|failed)')
fi

start_line=$(( $( [ -f "$log" ] && wc -l <"$log" || echo 0 ) + 1 ))
# If the formatter dies, drain the rest so tee and the build never hit a broken pipe.
"$@" 2>&1 | tee -a "$log" | { "${formatter[@]}" || true; cat >/dev/null; }
statuses=("${PIPESTATUS[@]}")
status=${statuses[0]}
if [ "${statuses[1]}" -ne 0 ]; then
  echo "::error::could not write the raw log $log (tee exited ${statuses[1]})"
  [ "$status" -eq 0 ] && status=${statuses[1]}
fi

if [ "${statuses[0]}" -ne 0 ]; then
  this_run() { tail -n "+$start_line" "$log"; }  # stream it: a failed archive's log is large
  echo "::group::Errors from the raw log"
  this_run | grep -E '(^|: )(fatal )?error:' | sort -u | head -200 || true
  echo "::endgroup::"
  echo "::group::Failed build commands"
  this_run | sed -n '/The following build commands failed/,/^$/p' || true
  echo "::endgroup::"
  echo "::group::Last 100 raw lines"
  this_run | tail -n 100
  echo "::endgroup::"
  echo "::error::$1 exited with status ${statuses[0]}; the full raw log is uploaded as an artifact"
fi
exit "$status"
