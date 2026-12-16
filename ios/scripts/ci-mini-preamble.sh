#!/usr/bin/env bash
# CI runner preamble (mini sign bar: runner name, PR head SHA, Xcode and simulator runtime
# visible in the log). Runs as the first step after checkout in every job that can land on the
# self-hosted mini, and is harmless on GitHub-hosted runners.
#
#   ci-mini-preamble.sh [JOB]
#
# 1. Always prints one labelled line:
#      MINI-PREAMBLE runner=… env=… job=… head=… xcode=… runtime=…
#    runner  = $RUNNER_NAME
#    env     = RUNNER_ENV (runner.environment, passed by the workflow)
#    head    = PR_HEAD_SHA (github.event.pull_request.head.sha), else $GITHUB_SHA
#    xcode   = `xcodebuild -version`, both lines joined with a space
#    runtime = available iOS simulator runtimes from `xcrun simctl list runtimes`
#    Missing tools print "unavailable". Printing never fails the job.
# 2. Only when RUNNER_ENV is self-hosted (clean start per job):
#    - fresh per-job TMPDIR: mktemp -d under $RUNNER_TEMP (or the current TMPDIR), exported
#      through $GITHUB_ENV. A subdirectory is fine on macOS 26.4, where the temp root itself
#      refuses backup exclusion (sunlnk).
#    - fresh per-job DerivedData: a new directory under $HOME/ci-dd named
#      JOB.RUN_ID-RUN_ATTEMPT-XXXXXX. Every xcodebuild call in these jobs passes
#      -derivedDataPath "$DERIVED_DATA", so:
#        * JOB runtime-mode / studio-screenshots: the existing prep step
#          (ci-selfhosted-prep.sh JOB) links $DERIVED_DATA to this directory when it finds
#          $MINI_FRESH_DD (it still wipes $HOME/ci-dd/JOB first, as before);
#        * JOB device-build: exports $MINI_FRESH_DD the same way; its self-hosted prep step runs
#          ci-selfhosted-prep.sh device-build, which links the workspace-relative $DERIVED_DATA
#          (ios/build/DerivedData-device) to the fresh directory. DERIVED_DATA is not exported:
#          the job-level DERIVED_DATA in ios.yml would override a $GITHUB_ENV value;
#        * JOB core-tests: `swift test` builds into ios/AeroDJCore/.build, which is removed here.
#    - records the directories in $MINI_CLEAN_TMPDIR / $MINI_CLEAN_DD so the always() cleanup
#      step (ci-mini-clean-finish.sh) can remove them.
#    Simulators are made fresh later, once the job has picked them (ci-mini-fresh-sims.sh).
# A self-hosted clean start that cannot create its directories fails with RUNNER INFRA. -Fry
set -uo pipefail

JOB=${1:-${GITHUB_JOB:-unknown}}

one_line() { tr '\n\r' '  ' | tr -s ' ' | sed 's/^ //; s/ $//'; }

runner="${RUNNER_NAME:-unknown}"
env_name="${RUNNER_ENV:-unknown}"
head="${PR_HEAD_SHA:-}"
[ -n "$head" ] || head="${GITHUB_SHA:-unknown}"

if command -v xcodebuild >/dev/null 2>&1 && xcode_out=$(xcodebuild -version 2>/dev/null) && [ -n "$xcode_out" ]; then
  xcode=$(printf '%s' "$xcode_out" | one_line)
else
  xcode=unavailable
fi

if command -v xcrun >/dev/null 2>&1 && rt_out=$(xcrun simctl list runtimes 2>/dev/null); then
  runtime=$(printf '%s\n' "$rt_out" | grep -E '^iOS ' | one_line)
  [ -n "$runtime" ] || runtime=none
else
  runtime=unavailable
fi

echo "MINI-PREAMBLE runner=$runner env=$env_name job=$JOB head=$head xcode=$xcode runtime=$runtime"

if [ "$env_name" != "self-hosted" ]; then
  exit 0
fi

infra() {
  echo "::error::RUNNER INFRA: $* This is not a code failure. Ask the owner (via Orion) to check the mini; do not change product code."
  exit 1
}

set_env() {
  if [ -n "${GITHUB_ENV:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_ENV" || infra "could not write $1 to GITHUB_ENV."
  else
    echo "(GITHUB_ENV unset; not exporting $1)"
  fi
  echo "MINI-CLEAN $1=$2"
}

# Fresh per-job TMPDIR.
tmp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
tmp_root="${tmp_root%/}"
[ -d "$tmp_root" ] || infra "temp root $tmp_root does not exist."
fresh_tmp=$(mktemp -d "$tmp_root/mini-${JOB}.XXXXXX") || infra "could not create a fresh TMPDIR under $tmp_root."
set_env TMPDIR "$fresh_tmp"
set_env MINI_CLEAN_TMPDIR "$fresh_tmp"

# Fresh per-job DerivedData.
case "$JOB" in
  runtime-mode|studio-screenshots)
    : "${HOME:?HOME must be set}"
    mkdir -p "$HOME/ci-dd" || infra "could not create $HOME/ci-dd."
    fresh_dd=$(mktemp -d "$HOME/ci-dd/${JOB}.${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-0}.XXXXXX") \
      || infra "could not create a fresh DerivedData directory under $HOME/ci-dd."
    set_env MINI_FRESH_DD "$fresh_dd"
    set_env MINI_CLEAN_DD "$fresh_dd"
    ;;
  device-build)
    : "${HOME:?HOME must be set}"
    mkdir -p "$HOME/ci-dd" || infra "could not create $HOME/ci-dd."
    fresh_dd=$(mktemp -d "$HOME/ci-dd/${JOB}.${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-0}.XXXXXX") \
      || infra "could not create a fresh DerivedData directory under $HOME/ci-dd."
    set_env MINI_FRESH_DD "$fresh_dd"
    set_env MINI_CLEAN_DD "$fresh_dd"
    # The P0 diagnostic build uses a fixed $RUNNER_TEMP/DerivedDataP0Diag; drop a leftover copy.
    if [ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP/DerivedDataP0Diag" ]; then
      rm -rf "${RUNNER_TEMP:?}/DerivedDataP0Diag" && echo "MINI-CLEAN removed leftover DerivedDataP0Diag"
    fi
    ;;
  core-tests)
    if [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE/ios/AeroDJCore/.build" ]; then
      rm -rf "${GITHUB_WORKSPACE:?}/ios/AeroDJCore/.build" || infra "could not remove a leftover ios/AeroDJCore/.build."
      echo "MINI-CLEAN removed leftover ios/AeroDJCore/.build (swift test build dir)"
    else
      echo "MINI-CLEAN no leftover ios/AeroDJCore/.build (swift test build dir)"
    fi
    ;;
  *)
    echo "MINI-CLEAN no DerivedData for job $JOB"
    ;;
esac
exit 0
