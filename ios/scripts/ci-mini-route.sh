#!/usr/bin/env bash
# Runs on ubuntu-latest in the "Mini route" job of ios.yml. Decides whether the gated macOS jobs
# may use the self-hosted Mac (claudio-mini) or must run on macos-latest. Writes mini=up|down|off
# to $GITHUB_OUTPUT: `down` means use macos-latest, `off` means the mini is not in play at all
# (variable off, fork PR, push), `up` means the mini passed its preflight.
#
# The preflight is NOT a job of ios.yml. It is the "Mini preflight" workflow
# (mini-preflight.yml), run by the same pull_request event, whose watchdog cancels that run if
# the mini does not answer. This script finds that run by head SHA and reads its verdict through
# the Actions API (`actions: write`; the runners API needs an admin token GITHUB_TOKEN lacks):
#   - run found and its preflight job completed with the "healthy" step run -> up
#   - preflight completed unhealthy / failed / cancelled (the watchdog cancelled it because the
#     mini was offline, busy or hung) / run completed without a verdict      -> down
#   - nothing usable within WAIT_SECONDS, or the API keeps erroring            -> down
# On a re-run of ios.yml (RUN_ATTEMPT > 1) a preflight run older than this attempt is stale:
# it is re-run once and its new result is used. A mini that is merely busy for longer than the
# watchdog's wait is also sent to macos-latest. -Atlas
set -uo pipefail

: "${GITHUB_OUTPUT:?}"
ELIGIBLE=${MINI_ELIGIBLE:-false}
WAIT=${WAIT_SECONDS:-300}
POLL=${POLL_SECONDS:-10}
WORKFLOW=${PREFLIGHT_WORKFLOW:-mini-preflight.yml}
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

: "${GH_REPO:?}" "${RUN_ID:?}" "${HEAD_SHA:?}"
ATTEMPT=${RUN_ATTEMPT:-1}
deadline=$((SECONDS + WAIT))
errors=0
rerun_done=false
this_started=""
if [ "$ATTEMPT" -gt 1 ]; then
  this_started=$(gh api "repos/$GH_REPO/actions/runs/$RUN_ID" -q .run_started_at 2>/dev/null || true)
fi

while :; do
  if runs=$(gh api "repos/$GH_REPO/actions/workflows/$WORKFLOW/runs?head_sha=$HEAD_SHA&event=pull_request&per_page=5" 2>/dev/null); then
    errors=0
    prun=$(printf '%s' "$runs" | jq -c '[.workflow_runs[]?] | sort_by(.created_at) | last // empty')
    if [ -n "$prun" ]; then
      pid=$(printf '%s' "$prun" | jq -r .id)
      started=$(printf '%s' "$prun" | jq -r '.run_started_at // .created_at')
      stale=false
      if [ -n "$this_started" ] && [[ "$started" < "$this_started" ]]; then stale=true; fi
      if [ "$stale" = true ]; then
        # Re-run of ios.yml: do not trust an older verdict. Re-run the preflight once.
        if [ "$rerun_done" = false ]; then
          rerun_done=true
          gh api -X POST "repos/$GH_REPO/actions/runs/$pid/rerun" >/dev/null 2>&1 \
            || echo "::warning::Could not re-run the mini preflight; waiting for it anyway"
        fi
      else
        pstatus=$(printf '%s' "$prun" | jq -r .status)
        pconc=$(printf '%s' "$prun" | jq -r '.conclusion // "none"')
        if [ "$pstatus" = "completed" ] && [ "$pconc" = "cancelled" ]; then
          emit down "mini did not answer in time (preflight run $pid cancelled by its watchdog)"
          exit 0
        fi
        if jobs_json=$(gh api --paginate "repos/$GH_REPO/actions/runs/$pid/jobs?filter=latest" 2>/dev/null); then
          job=$(printf '%s' "$jobs_json" | jq -cs --arg n "$JOB_NAME" '[.[].jobs[]? | select(.name == $n)] | first // empty')
          if [ -n "$job" ] && [ "$(printf '%s' "$job" | jq -r .status)" = "completed" ]; then
            conclusion=$(printf '%s' "$job" | jq -r '.conclusion // "unknown"')
            ok_step=$(printf '%s' "$job" | jq -r --arg s "$OK_STEP" '[.steps[]? | select(.name == $s) | .conclusion] | first // "missing"')
            if [ "$conclusion" = "success" ] && [ "$ok_step" = "success" ]; then
              emit up "preflight run $pid healthy"
            else
              emit down "preflight run $pid: job $conclusion, healthy step $ok_step (prep checks failed)"
            fi
            exit 0
          fi
          if [ "$pstatus" = "completed" ]; then
            emit down "preflight run $pid completed with no verdict (job skipped or missing)"
            exit 0
          fi
        fi
      fi
    fi
  else
    errors=$((errors + 1))
    if [ "$errors" -ge 5 ]; then
      emit down "workflow runs API unreadable 5 times in a row"
      exit 0
    fi
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    emit down "no mini preflight verdict in ${WAIT}s (mini offline, busy or hung)"
    exit 0
  fi
  sleep "$POLL"
done
