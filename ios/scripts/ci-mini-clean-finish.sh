#!/usr/bin/env bash
# Self-hosted Mac only, run with `if: always()` after ci-selfhosted-cleanup.sh where that exists.
#   ci-mini-clean-finish.sh
# Removes this job's fresh TMPDIR ($MINI_CLEAN_TMPDIR) and fresh DerivedData ($MINI_CLEAN_DD)
# made by ci-mini-preamble.sh. Each path is removed only if it sits directly under the expected
# root and carries the mini- job prefix, so nothing else is touched. Never fails the job. -Fry
set -uo pipefail

remove_if_ours() {
  local label=$1 path=${2:-} root=${3:-} prefix=$4
  [ -n "$path" ] || { echo "MINI-CLEAN $label: nothing recorded"; return 0; }
  root="${root%/}"
  case "$path" in
    "$root/$prefix"*) ;;
    *) echo "MINI-CLEAN $label: not removing unexpected path $path"; return 0 ;;
  esac
  case "${path#"$root"/}" in
    */*) echo "MINI-CLEAN $label: not removing nested path $path"; return 0 ;;
  esac
  rm -rf "$path" && echo "MINI-CLEAN $label: removed $path"
  return 0
}

remove_if_ours TMPDIR "${MINI_CLEAN_TMPDIR:-}" "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" "mini-"
remove_if_ours DerivedData "${MINI_CLEAN_DD:-}" "${HOME:-/nonexistent}/ci-dd" ""
# (DerivedData dirs are JOB.RUN_ID-RUN_ATTEMPT-XXXXXX; only the recorded path is removed.)
exit 0
