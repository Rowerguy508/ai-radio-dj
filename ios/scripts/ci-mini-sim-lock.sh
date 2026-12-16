#!/usr/bin/env bash
# Self-hosted Mac only. Mini-wide simulator lock, so two mini jobs that overlap (several runner
# instances on the mini) never erase or use the same simulator (Runtime mode and Studio both
# pick "iPhone 16e" by name).
#   ci-mini-sim-lock.sh acquire   take the lock (waits, bounded), before any simulator erase
#   ci-mini-sim-lock.sh release   drop the lock if this job holds it
#   ci-mini-sim-lock.sh status    print who holds it
#
# The lock is /usr/bin/lockf (macOS) on $HOME/ci-mini-sim.lock. lockf holds the lock only while
# its command runs, so "acquire" starts a detached holder:
#   /usr/bin/lockf -k -s -t 0 $HOME/ci-mini-sim.lock <holder>
# The holder records its own pid, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT and GITHUB_JOB in
# $HOME/ci-mini-sim.lock.owner and keeps running until it sees the matching release request or
# until MINI_SIM_LOCK_MAX_HOLD_SECONDS (default 3600). Because the kernel drops a lockf lock
# when the holder exits or dies, a lock whose holder pid is dead is never held: the next job
# takes it and logs the stale owner.
# A second job waits, printing who holds the lock about every 30 s, up to
# MINI_SIM_LOCK_WAIT_SECONDS (default 1500), then fails with RUNNER INFRA instead of erasing.
# Release runs from ci-mini-clean-finish.sh (if: always()), so a failed job releases it too. -Fry
set -uo pipefail

CMD=${1:-}
: "${HOME:?HOME must be set}"
LOCKF=${MINI_LOCKF:-/usr/bin/lockf}
LOCK="$HOME/ci-mini-sim.lock"
OWNER="$HOME/ci-mini-sim.lock.owner"
RELEASE="$HOME/ci-mini-sim.lock.release"
WAIT_SECONDS=${MINI_SIM_LOCK_WAIT_SECONDS:-1500}
MAX_HOLD=${MINI_SIM_LOCK_MAX_HOLD_SECONDS:-3600}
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

if [ "$CMD" = "--hold" ]; then
  # Runs under lockf, which holds the lock for as long as this process lives.
  token=$2
  printf 'pid=%s\ntoken=%s\nrun=%s\nattempt=%s\njob=%s\n' "$$" "$token" "$RUN_ID" "$ATTEMPT" "$JOB" > "$OWNER.tmp.$$" \
    && mv -f "$OWNER.tmp.$$" "$OWNER"
  start=$SECONDS
  while :; do
    if [ -f "$RELEASE" ] && [ "$(cat "$RELEASE" 2>/dev/null)" = "$token" ]; then
      rm -f "$RELEASE"
      break
    fi
    if [ $((SECONDS - start)) -ge "$MAX_HOLD" ]; then
      break
    fi
    sleep 1
  done
  if [ "$(owner_field token)" = "$token" ]; then rm -f "$OWNER"; fi
  exit 0
fi

case "$CMD" in
  acquire)
    [ -x "$LOCKF" ] || infra "$LOCKF is missing, so the mini simulator lock cannot be taken; not erasing any simulator."
    token="$RUN_ID-$ATTEMPT-$$-${RANDOM}${RANDOM}"
    deadline=$((SECONDS + WAIT_SECONDS))
    last_log=-100
    announced_stale=0
    while :; do
      before=$(owner_field token)
      nohup "$LOCKF" -k -s -t 0 "$LOCK" bash "$0" --hold "$token" > /dev/null 2>&1 < /dev/null &
      lf=$!
      got=0
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        if [ "$(owner_field token)" = "$token" ]; then got=1; break; fi
        kill -0 "$lf" 2>/dev/null || break
        sleep 0.1
      done
      if [ "$got" = 1 ]; then
        if [ -n "$before" ] && [ "$before" != "$token" ]; then
          echo "MINI-LOCK took over a stale simulator lock (previous holder had exited)"
        fi
        echo "MINI-LOCK acquired mini simulator lock $LOCK (holder pid $(owner_field pid), run $RUN_ID attempt $ATTEMPT job $JOB)"
        if [ -n "${GITHUB_ENV:-}" ]; then
          echo "MINI_SIM_LOCK_TOKEN=$token" >> "$GITHUB_ENV"
        fi
        exit 0
      fi
      wait "$lf" 2>/dev/null
      if [ "$announced_stale" = 0 ] && [ -s "$OWNER" ] && ! pid_alive "$(owner_field pid)"; then
        echo "MINI-LOCK stale simulator lock from $(owner_desc): holder pid is gone, so the lock is free"
        announced_stale=1
      fi
      if [ "$SECONDS" -ge "$deadline" ]; then
        infra "timed out after ${WAIT_SECONDS}s waiting for the mini simulator lock held by $(owner_desc); not erasing any simulator."
      fi
      if [ $((SECONDS - last_log)) -ge 30 ]; then
        echo "MINI-LOCK waiting for the mini simulator lock held by $(owner_desc) (waited ${SECONDS}s of ${WAIT_SECONDS}s)"
        last_log=$SECONDS
      fi
      sleep 2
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
      # No token recorded (the fresh-sims step did not finish): release only if this run holds it.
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
  status)
    if [ -s "$OWNER" ]; then
      if pid_alive "$(owner_field pid)"; then echo "MINI-LOCK held by $(owner_desc)"; else echo "MINI-LOCK stale: $(owner_desc)"; fi
    else
      echo "MINI-LOCK free"
    fi
    exit 0
    ;;
  *)
    echo "usage: ci-mini-sim-lock.sh acquire|release|status" >&2
    exit 2
    ;;
esac
