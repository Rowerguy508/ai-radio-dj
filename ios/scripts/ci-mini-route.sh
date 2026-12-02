#!/usr/bin/env bash
# Runs on ubuntu-latest in the "Mini route" job of ios.yml. Decides whether the gated macOS jobs
# may use the self-hosted Mac (claudio-mini) or must run on macos-latest. Writes mini=up|down|off
# to $GITHUB_OUTPUT: `down` means use macos-latest, `off` means the mini is not in play at all
# (variable off, fork PR, push), `up` means the mini passed its preflight.
#
# It reads the verdict of the "Mini preflight" job of this same run through the Actions jobs
# API (needs only `actions: read`; the runners API needs an admin token that GITHUB_TOKEN
# cannot get). The preflight job never fails, so:
#   - it completed with the "healthy" step run      -> up
#   - it completed with the "unhealthy" step run,
#     failed, or was cancelled                       -> down (prep checks failed)
#   - it has not completed within WAIT_SECONDS
#     (queued: mini offline or busy; or hung)        -> down
#   - the API itself keeps erroring                  -> down
# A mini that is merely busy for longer than WAIT_SECONDS is also sent to macos-latest. That
# is the cost of not having an offline signal; the job left queued on the mini finishes
# harmlessly when the mini returns. -Atlas
set -uo pipefail

: "${GITHUB_OUTPUT:?}"
ELIGIBLE=${MINI_ELIGIBLE:-false}
WAIT=${WAIT_SECONDS:-300}
POLL=${POLL_SECONDS:-10}
JOB_NAME=${PREFLIGHT_JOB_NAME:-Mini preflight (informational)}
OK_STEP=${OK_STEP_NAME:-Verdict - mini healthy}

emit() {
  echo "mini=$1" >> "$GITHUB_OUTPUT"
  echo "Mini route: $1 ($2)"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "Mini route: **$1** - $2" >> "$GITHUB_STEP_SUMMARY"
  fi
}

if [ "$ELIGIBLE" != "true" ]; then
  emit off "mini not eligible for this event"
  exit 0
fi

deadline=$((SECONDS + WAIT))
errors=0
while :; do
  if jobs_json=$(gh api --paginate "repos/${GH_REPO:?}/actions/runs/${RUN_ID:?}/attempts/${RUN_ATTEMPT:-1}/jobs" 2>/dev/null); then
    errors=0
    # --paginate emits one JSON document per page; jq -s merges them.
    job=$(printf '%s' "$jobs_json" | jq -cs --arg n "$JOB_NAME" '[.[].jobs[]? | select(.name == $n)] | first // empty')
    if [ -n "$job" ]; then
      status=$(printf '%s' "$job" | jq -r .status)
      if [ "$status" = "completed" ]; then
        conclusion=$(printf '%s' "$job" | jq -r '.conclusion // "unknown"')
        ok_step=$(printf '%s' "$job" | jq -r --arg s "$OK_STEP" '[.steps[]? | select(.name == $s) | .conclusion] | first // "missing"')
        if [ "$conclusion" = "success" ] && [ "$ok_step" = "success" ]; then
          emit up "preflight healthy"
        else
          emit down "preflight completed: job $conclusion, healthy step $ok_step (prep checks failed)"
        fi
        exit 0
      fi
    fi
  else
    errors=$((errors + 1))
    if [ "$errors" -ge 5 ]; then
      emit down "jobs API unreadable 5 times in a row"
      exit 0
    fi
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    emit down "preflight did not finish in ${WAIT}s (mini offline, busy or hung)"
    exit 0
  fi
  sleep "$POLL"
done
