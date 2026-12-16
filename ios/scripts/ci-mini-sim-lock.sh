#!/usr/bin/env bash
# Self-hosted Mac only. Mini-wide simulator lock, so two mini jobs that overlap (several runner
# instances on the mini) never pick, boot, erase or shut down the same simulator (Runtime mode
# and Studio both use "iPhone 16e").
#   ci-mini-sim-lock.sh acquire   take the lock (waits, bounded); re-entrant for the same job
#   ci-mini-sim-lock.sh release   drop the lock if this job holds it
#   ci-mini-sim-lock.sh holds     exit 0 only if this job holds the lock right now
#   ci-mini-sim-lock.sh status    print who holds it
#
# The lock is taken at the start of the simulator pick step, before any simulator is selected
# or booted (Runtime mode boots "iPhone 16e" in its pick step), and held through the job's
# always() cleanup, which releases it, also when the job fails.
#
# The lock is /usr/bin/lockf (macOS) on $HOME/ci-mini-sim.lock. lockf holds the lock only while
# its command runs, so "acquire" starts a detached holder:
#   /usr/bin/lockf -k -s -t 0 $HOME/ci-mini-sim.lock <holder>
# The holder records its own pid, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_JOB and the pid of
# the job's runner process (the Runner.Worker ancestor, or MINI_SIM_LOCK_JOB_PID) in
# $HOME/ci-mini-sim.lock.owner. It keeps running until it sees the matching release request.
# There is no time cap: the hold is tied to the job's lifetime, because the holder also exits
# when the recorded runner process is gone (job finished, cancelled or killed hard). If no
# runner process was found, it holds until release. Because the kernel drops a lockf lock when
# the holder exits or dies, a lock whose holder pid is dead is never held: the next job takes
# it and logs the stale owner.
# A second job waits, printing who holds the lock about every 30 s, up to
# MINI_SIM_LOCK_WAIT_SECONDS (default 1500), and never past that deadline; then it fails with
# RUNNER INFRA. -Fry
set -uo pipefail

CMD=${1:-}
: "${HOME:?HOME must be set}"
LOCKF=${MINI_LOCKF:-/usr/bin/lockf}
LOCK="$HOME/ci-mini-sim.lock"
OWNER="$HOME/ci-mini-sim.lock.owner"
RELEASE="$HOME/ci-mini-sim.lock.release"
WAIT_SECONDS=${MINI_SIM_LOCK_WAIT_SECONDS:-1500}
RUN_ID=${GITHUB_RUN_ID:-0}
ATTEMPT=${GITHUB_RUN_ATTEMPT:-0}
JOB=${GITHUB_JOB:-unknown}

infra() {
  echo "::error::RUNNER INFRA: $* This is not a code failure."
  exit 1
}

owner_field() { sed -n "s/^$1=//p" "$OWNER" 2>/dev/null | head -n 1; }

owner_desc() {
  if [ -s "$OWNER" ]; then
    echo "pid=$(owner_field pid) run=$(owner_field run) attempt=$(owner_field attempt) job=$(owner_field job)"
  else
    echo "unknown owner"
  fi
}

pid_alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }

# The lock is held by a live holder of this job (same run, attempt and job).
held_by_this_job() {
  [ -s "$OWNER" ] || return 1
  pid_alive "$(owner_field pid)" || return 1
  [ "$(owner_field run)" = "$RUN_ID" ] && [ "$(owner_field attempt)" = "$ATTEMPT" ] && [ "$(owner_field job)" = "$JOB" ]
}

# Pid of the runner process that runs this job: the nearest ancestor named Runner.Worker.
runner_pid() {
  if [ -n "${MINI_SIM_LOCK_JOB_PID:-}" ]; then echo "$MINI_SIM_LOCK_JOB_PID"; return 0; fi
  local p=$PPID cmd
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
    cmd=$(ps -o command= -p "$p" 2>/dev/null || true)
    case "$cmd" in
      *Runner.Worker*) echo "$p"; return 0 ;;
    esac
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  done
  echo ""
}

if [ "$CMD" = "--hold" ]; then
  # Runs under lockf, which holds the lock for as long as this process lives.
  token=$2
  jobpid=${3:-}
  printf 'pid=%s\ntoken=%s\nrun=%s\nattempt=%s\njob=%s\njobpid=%s\n' "$$" "$token" "$RUN_ID" "$ATTEMPT" "$JOB" "$jobpid" > "$OWNER.tmp.$$" \
    && mv -f "$OWNER.tmp.$$" "$OWNER"
  while :; do
    if [ -f "$RELEASE" ] && [ "$(cat "$RELEASE" 2>/dev/null)" = "$token" ]; then
      rm -f "$RELEASE"
      break
    fi
    if [ -n "$jobpid" ] && ! pid_alive "$jobpid"; then
      break
    fi
    sleep 1
  done
  if [ "$(owner_field token)" = "$token" ]; then rm -f "$OWNER"; fi
  exit 0
fi

deadline_passed() { [ "$SECONDS" -ge "$deadline" ]; }

case "$CMD" in
  acquire)
    [ -x "$LOCKF" ] || infra "$LOCKF is missing, so the mini simulator lock cannot be taken; stopping before any simulator is picked."
    if held_by_this_job; then
      echo "MINI-LOCK this job already holds the mini simulator lock (holder pid $(owner_field pid), run $RUN_ID attempt $ATTEMPT job $JOB)"
      exit 0
    fi
    token="$RUN_ID-$ATTEMPT-$$-${RANDOM}${RANDOM}"
    jobpid=$(runner_pid)
    deadline=$((SECONDS + WAIT_SECONDS))
    last_log=-100
    announced_stale=0
    while :; do
      before=$(owner_field token)
      nohup "$LOCKF" -k -s -t 0 "$LOCK" bash "$0" --hold "$token" "$jobpid" > /dev/null 2>&1 < /dev/null &
      lf=$!
      got=0
      i=0
      while [ "$i" -lt 30 ]; do
        if [ "$(owner_field token)" = "$token" ]; then got=1; break; fi
        kill -0 "$lf" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      if [ "$got" = 1 ]; then
        if [ "$SECONDS" -gt "$deadline" ]; then
          # Got it only after the deadline: give it straight back and fail.
          MINI_SIM_LOCK_TOKEN="$token" "$0" release > /dev/null 2>&1 || true
          infra "took the mini simulator lock only after the ${WAIT_SECONDS}s deadline; stopping before any simulator is picked."
        fi
        if [ -n "$before" ] && [ "$before" != "$token" ]; then
          echo "MINI-LOCK took over a stale simulator lock (previous holder had exited)"
        fi
        echo "MINI-LOCK acquired mini simulator lock $LOCK (holder pid $(owner_field pid), run $RUN_ID attempt $ATTEMPT job $JOB, runner pid ${jobpid:-none})"
        if [ -n "${GITHUB_ENV:-}" ]; then
          echo "MINI_SIM_LOCK_TOKEN=$token" >> "$GITHUB_ENV"
        fi
        exit 0
      fi
      # Not ours. If our lockf is still starting, don't leave a late holder behind past the deadline.
      if deadline_passed; then
        kill "$lf" 2>/dev/null || true
        wait "$lf" 2>/dev/null
        if [ "$(owner_field token)" = "$token" ]; then
          MINI_SIM_LOCK_TOKEN="$token" "$0" release > /dev/null 2>&1 || true
        fi
        infra "timed out after ${WAIT_SECONDS}s waiting for the mini simulator lock held by $(owner_desc); stopping before any simulator is picked."
      fi
      wait "$lf" 2>/dev/null
      if [ "$announced_stale" = 0 ] && [ -s "$OWNER" ] && ! pid_alive "$(owner_field pid)"; then
        echo "MINI-LOCK stale simulator lock from $(owner_desc): holder pid is gone, so the lock is free"
        announced_stale=1
      fi
      if [ "$((SECONDS - last_log))" -ge 30 ]; then
        echo "MINI-LOCK waiting for the mini simulator lock held by $(owner_desc) (waited ${SECONDS}s of ${WAIT_SECONDS}s)"
        last_log=$SECONDS
      fi
      remaining=$((deadline - SECONDS))
      if [ "$remaining" -le 0 ]; then
        infra "timed out after ${WAIT_SECONDS}s waiting for the mini simulator lock held by $(owner_desc); stopping before any simulator is picked."
      fi
      if [ "$remaining" -lt 2 ]; then sleep "$remaining"; else sleep 2; fi
    done
    ;;
  release)
    token=${MINI_SIM_LOCK_TOKEN:-}
    if [ ! -s "$OWNER" ]; then
      echo "MINI-LOCK no mini simulator lock held"
      exit 0
    fi
    held_token=$(owner_field token)
    if [ -n "$token" ]; then
      if [ "$token" != "$held_token" ]; then
        echo "MINI-LOCK mini simulator lock is held by another job ($(owner_desc)); not releasing it"
        exit 0
      fi
    else
      # No token recorded (the pick step did not finish): release only if this job holds it.
      # Jobs of the same run share run id and attempt, so the job name must match too.
      if [ "$(owner_field run)" != "$RUN_ID" ] || [ "$(owner_field attempt)" != "$ATTEMPT" ] || [ "$(owner_field job)" != "$JOB" ]; then
        echo "MINI-LOCK mini simulator lock is held by another job ($(owner_desc)); not releasing it"
        exit 0
      fi
      token=$held_token
    fi
    hp=$(owner_field pid)
    if ! pid_alive "$hp"; then
      echo "MINI-LOCK holder pid ${hp:-?} is gone; the lock is already free"
      rm -f "$OWNER"
      exit 0
    fi
    printf '%s\n' "$token" > "$RELEASE"
    for _ in $(seq 1 100); do
      pid_alive "$hp" || break
      sleep 0.1
    done
    if pid_alive "$hp"; then
      echo "MINI-LOCK holder pid $hp did not exit; stopping it"
      kill "$hp" 2>/dev/null || true
    fi
    echo "MINI-LOCK released mini simulator lock (run $RUN_ID attempt $ATTEMPT)"
    exit 0
    ;;
  holds)
    if held_by_this_job; then
      if [ -n "${MINI_SIM_LOCK_TOKEN:-}" ] && [ "$MINI_SIM_LOCK_TOKEN" != "$(owner_field token)" ]; then
        echo "MINI-LOCK this job does not hold the mini simulator lock (held by $(owner_desc))"
        exit 1
      fi
      echo "MINI-LOCK this job holds the mini simulator lock"
      exit 0
    fi
    echo "MINI-LOCK this job does not hold the mini simulator lock ($(owner_desc))"
    exit 1
    ;;
  status)
    if [ -s "$OWNER" ]; then
      if pid_alive "$(owner_field pid)"; then echo "MINI-LOCK held by $(owner_desc)"; else echo "MINI-LOCK stale: $(owner_desc)"; fi
    else
      echo "MINI-LOCK free"
    fi
    exit 0
    ;;
  *)
    echo "usage: ci-mini-sim-lock.sh acquire|release|holds|status" >&2
    exit 2
    ;;
esac
