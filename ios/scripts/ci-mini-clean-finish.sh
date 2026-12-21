#!/usr/bin/env bash
# Self-hosted Mac only, run with `if: always()` after ci-selfhosted-cleanup.sh where that exists.
#   ci-mini-clean-finish.sh
# Removes this job's fresh TMPDIR ($MINI_CLEAN_TMPDIR) and fresh DerivedData ($MINI_CLEAN_DD)
# made by ci-mini-preamble.sh. The TMPDIR is removed only if it sits directly under the temp
# root and carries the mini- prefix. The DerivedData is removed only if it sits directly under
# $HOME/ci-dd and its name is exactly what the preamble creates,
# JOB.RUN_ID-RUN_ATTEMPT.XXXXXX (JOB lowercase letters, digits or '-'; RUN_ID and RUN_ATTEMPT
# digits; XXXXXX six letters or digits), and, when GITHUB_RUN_ID / GITHUB_RUN_ATTEMPT are set,
# carries this run's id and attempt. So $HOME/ci-dd itself, a shared per-job directory such as
# $HOME/ci-dd/device-build, another run's fresh directory and anything else are never removed.
# Also releases the mini-wide simulator lock this job holds (ci-mini-sim-lock.sh), if any.
# Never fails the job. -Fry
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

remove_fresh_dd() {
  local path=${1:-} root="${HOME:-/nonexistent}/ci-dd" base run_id attempt
  root="${root%/}"
  [ -n "$path" ] || { echo "MINI-CLEAN DerivedData: nothing recorded"; return 0; }
  case "$path" in
    "$root"/?*) ;;
    *) echo "MINI-CLEAN DerivedData: not removing unexpected path $path"; return 0 ;;
  esac
  base="${path#"$root"/}"
  case "$base" in
    */*) echo "MINI-CLEAN DerivedData: not removing nested path $path"; return 0 ;;
  esac
  if ! [[ "$base" =~ ^[a-z0-9-]+\.([0-9]+)-([0-9]+)\.[A-Za-z0-9]{6}$ ]]; then
    echo "MINI-CLEAN DerivedData: not removing $path (not a JOB.RUN_ID-RUN_ATTEMPT.XXXXXX fresh dir)"
    return 0
  fi
  run_id="${BASH_REMATCH[1]}"
  attempt="${BASH_REMATCH[2]}"
  if [ -n "${GITHUB_RUN_ID:-}" ] && [ "$run_id" != "$GITHUB_RUN_ID" ]; then
    echo "MINI-CLEAN DerivedData: not removing $path (run id $run_id is not this run $GITHUB_RUN_ID)"
    return 0
  fi
  if [ -n "${GITHUB_RUN_ATTEMPT:-}" ] && [ "$attempt" != "$GITHUB_RUN_ATTEMPT" ]; then
    echo "MINI-CLEAN DerivedData: not removing $path (attempt $attempt is not this attempt $GITHUB_RUN_ATTEMPT)"
    return 0
  fi
  if [ -L "$path" ]; then
    echo "MINI-CLEAN DerivedData: not removing symlink $path"
    return 0
  fi
  [ -d "$path" ] || { echo "MINI-CLEAN DerivedData: $path already gone"; return 0; }
  rm -rf "$path" && echo "MINI-CLEAN DerivedData: removed $path"
  return 0
}

# Releases the mini-wide simulator lock if this job holds it (taken by ci-mini-fresh-sims.sh).
# Runs under if: always(), so a failed or cancelled job releases it too. Never fails the job.
"$(dirname "$0")/ci-mini-sim-lock.sh" release || true

remove_if_ours TMPDIR "${MINI_CLEAN_TMPDIR:-}" "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" "mini-"
remove_fresh_dd "${MINI_CLEAN_DD:-}"
exit 0
