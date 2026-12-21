#!/usr/bin/env bash
# Runs on ubuntu-latest in the "Mini preflight watchdog" job of mini-preflight.yml.
# Waits for the "Mini preflight (informational)" job of THIS run. If it has not completed within
# WAIT_SECONDS (queued on an offline or busy mini, or hung), cancels the whole run so it is not
# left queued for GitHub's 24 h limit. GITHUB_TOKEN cannot cancel a single job, only a run
# (`actions: write`), which is why the preflight lives in its own workflow. A failed cancel is
# reported as a warning; it affects only this run, never ios.yml. -Atlas
set -uo pipefail

WAIT=${WAIT_SECONDS:-240}
POLL=${POLL_SECONDS:-10}
JOB_NAME=${PREFLIGHT_JOB_NAME:-Mini preflight (informational)}
deadline=$((SECONDS + WAIT))

while :; do
  if out=$(gh api --paginate "repos/${GH_REPO:?}/actions/runs/${RUN_ID:?}/attempts/${RUN_ATTEMPT:-1}/jobs" 2>/dev/null); then
    status=$(printf '%s' "$out" | jq -rs --arg n "$JOB_NAME" '[.[].jobs[]? | select(.name == $n) | .status] | first // "missing"')
    if [ "$status" = "completed" ]; then
      echo "Preflight finished; nothing to cancel."
      exit 0
    fi
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "Preflight did not finish in ${WAIT}s: cancelling run $RUN_ID."
    if ! gh run cancel "$RUN_ID"; then
      echo "::warning::Could not cancel run $RUN_ID; it stays queued until GitHub's 24 h limit."
    fi
    exit 0
  fi
  sleep "$POLL"
done
