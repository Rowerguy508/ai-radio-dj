#!/usr/bin/env bash
# Launch watchdog for the hosted Duo UI counted run.
#
# XCUIApplication.launch() is synchronous and cannot be interrupted from Swift. When the Duo
# simulator is degraded it can sit inside launch() until the per-test allowance (3 min), then
# XCTest reports "Application 'com.aerodj.app' does not have a process ID" and xcodebuild
# restarts the runner (#551 run 47362972559, job 145145237779: Terminate.swift:110 after an
# 81 s warm-up, 188 s with no output, allowance, restart). That is not the teardown hang that
# #733 bounds (terminateAtTeardown), and ui-launch-timeout-retry.sh cannot classify it because
# the restart cuts the test off before it prints a "failed" line.
#
# This script runs one xcodebuild command and watches its output. A launch is "stuck" when the
# last recorded step line ("t =  12.33s     Launch com.aerodj.app") is still the launch itself
# DUO_LAUNCH_HANG_SECONDS after it appeared. A healthy launch leaves that step within 1 s (median)
# or 15 s (p99) in 52 stored job logs (6,497 launches); the next step is "Setting up automation
# session", "Wait for ... to idle" or "Tear Down". Only 5 of them took over 60 s: 70.6 s and 106.1 s
# went on to a healthy "Setting up automation session"; 162.4 s, 176.5 s and 188.5 s were hangs
# (the last is #551 job 145145237779). 120 s sits 14 s above the slowest healthy launch and 42 s
# below the fastest hang. Then:
#   1. Recovery (up to DUO_LAUNCH_MAX_RECOVERIES times per job, counted in --state-file so the
#      ui-launch-timeout-retry.sh rerun shares the count): print a ::warning:: and an
#      AERODJ-LAUNCH-WATCHDOG marker line, and `simctl terminate` the app (bounded by perl alarm,
#      like the warm-up step). launch() then fails as an ordinary test failure and xcodebuild goes
#      on with the other tests; ui-launch-timeout-retry.sh sees the marker and reruns just that
#      test once, after rebooting the simulator.
#   2. Fail fast: when the launch is still stuck DUO_LAUNCH_KILL_GRACE_SECONDS after the kill, or
#      when a launch hangs again after the recoveries are used up, print ::error::, shut the
#      simulator down (so XCTest's connection dies), stop xcodebuild and exit 124. The marker
#      AERODJ-LAUNCH-WATCHDOG-FAILFAST tells the retry script not to rerun.
# It never changes the exit status of a command that was not stopped by the fail-fast, and it
# never touches the app unless a launch has been stuck for the full bound.
#
#   ui-launch-watchdog.sh --udid UDID [--state-file FILE] -- command...
#
# Variables (environment; the Duo step sets them):
#   DUO_LAUNCH_HANG_SECONDS         120  a launch step this old is stuck
#   DUO_LAUNCH_KILL_GRACE_SECONDS   30   wait this long after the kill before failing fast
#   DUO_LAUNCH_MAX_RECOVERIES       1    app kills allowed per job (the "retry once")
#   DUO_LAUNCH_POLL_SECONDS         2    how often the output is checked
#   DUO_LAUNCH_DIAG_SECONDS         20   bound on the launchctl list diagnostic
#   DUO_LAUNCH_SIMCTL_BOUND_SECONDS 60   bound on simctl terminate / shutdown
#   DUO_LAUNCH_KILL_WAIT_SECONDS    3    wait after SIGTERM before SIGKILL on fail-fast
#   DUO_LAUNCH_BUNDLE_ID            com.aerodj.app
#   DUO_LAUNCH_SIMCTL               "xcrun simctl" (tests substitute a fake)
# bash 3.2 compatible (the hosted macOS runner's /bin/bash).
set -uo pipefail

HANG=${DUO_LAUNCH_HANG_SECONDS:-120}
GRACE=${DUO_LAUNCH_KILL_GRACE_SECONDS:-30}
MAX_RECOVERIES=${DUO_LAUNCH_MAX_RECOVERIES:-1}
POLL=${DUO_LAUNCH_POLL_SECONDS:-2}
DIAG=${DUO_LAUNCH_DIAG_SECONDS:-20}
SIMCTL_BOUND=${DUO_LAUNCH_SIMCTL_BOUND_SECONDS:-60}
KILL_WAIT=${DUO_LAUNCH_KILL_WAIT_SECONDS:-3}
BUNDLE_ID=${DUO_LAUNCH_BUNDLE_ID:-com.aerodj.app}
read -r -a SIMCTL <<< "${DUO_LAUNCH_SIMCTL:-xcrun simctl}"
FAILFAST_STATUS=124

usage() {
  echo "usage: ui-launch-watchdog.sh --udid UDID [--state-file FILE] -- command..." >&2
  exit 2
}

udid=
state_file=
while [[ $# -gt 0 ]]; do
  case $1 in
    --udid) [[ $# -ge 2 ]] || usage; udid=$2; shift 2 ;;
    --state-file) [[ $# -ge 2 ]] || usage; state_file=$2; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[[ -n $udid && $# -gt 0 ]] || usage
for v in HANG GRACE MAX_RECOVERIES DIAG SIMCTL_BOUND KILL_WAIT; do
  case ${!v} in ''|*[!0-9]*) echo "::error::ui-launch-watchdog: $v must be a whole number, got '${!v}'" >&2; exit 2 ;; esac
done

work=$(mktemp -d)
wlog="$work/output.log"
: > "$wlog"
monitor_pid=
cmd_pid=
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  if [[ -n $monitor_pid ]]; then kill "$monitor_pid" 2>/dev/null; wait "$monitor_pid" 2>/dev/null; fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'if [[ -n $cmd_pid ]]; then kill -TERM "$cmd_pid" 2>/dev/null; fi; exit 143' INT TERM

now() { date +%s; }

# A bounded command, best effort: perl's alarm ends it, as around the warm-up simctl terminate.
bounded() {
  local seconds=$1
  shift
  perl -e 'alarm shift; exec @ARGV' "$seconds" "$@"
}

recoveries_used() {
  local n=0
  if [[ -n $state_file && -f $state_file ]]; then n=$(cat "$state_file" 2>/dev/null || echo 0); fi
  case $n in ''|*[!0-9]*) n=0 ;; esac
  echo "$n"
}

current_test() {
  grep -E "Test Case '-\[[^]]+\]' started" "$wlog" 2>/dev/null | tail -n 1 \
    | sed -e "s/^.*Test Case '-\[//" -e "s/\]' started.*$//"
}

# Last recorded step line with its byte offset, e.g. "48213:    t =     0.19s     Launch com.aerodj.app".
last_step() {
  grep -b -E '(^|[[:space:]])t = +[0-9]+\.[0-9]+s ' "$wlog" 2>/dev/null | tail -n 1 | tr -d '\r'
}

fail_fast() {
  local why=$1 test=$2
  echo "::error::Duo UI launch watchdog: ${why}. Failing fast instead of waiting for the test allowance (test: ${test:-unknown}). The simulator is shut down and xcodebuild stopped; see the log above for the last recorded step."
  echo "AERODJ-LAUNCH-WATCHDOG-FAILFAST: ${why}"
  : > "$work/failfast"
  bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" shutdown "$udid" >/dev/null 2>&1 || true
  if [[ -n $cmd_pid ]]; then
    pkill -TERM -P "$cmd_pid" 2>/dev/null
    kill -TERM "$cmd_pid" 2>/dev/null
    sleep "$KILL_WAIT"
    pkill -KILL -P "$cmd_pid" 2>/dev/null
    kill -KILL "$cmd_pid" 2>/dev/null
  fi
}

monitor() {
  local key='' since test used elapsed line killed_at=''
  since=$(now)
  while kill -0 "$cmd_pid" 2>/dev/null; do
    sleep "$POLL"
    line=$(last_step)
    [[ -n $line ]] || continue
    if [[ $line != "$key" ]]; then
      key=$line
      since=$(now)
      killed_at=''
      continue
    fi
    # Only a launch that has not moved on is a hang; "Setting up automation session", "Wait for
    # ... to idle" and the test's own steps can legitimately be quiet for a minute or more.
    case $line in
      *[[:space:]]"Launch $BUNDLE_ID") ;;
      *) continue ;;
    esac
    elapsed=$(( $(now) - since ))
    test=$(current_test)
    if [[ -n $killed_at ]]; then
      if (( $(now) - killed_at >= GRACE )); then
        fail_fast "launch still stuck $elapsed s after the app was killed (recovery used: $(recoveries_used) of $MAX_RECOVERIES)" "$test"
        return
      fi
      continue
    fi
    (( elapsed >= HANG )) || continue
    used=$(recoveries_used)
    if (( used >= MAX_RECOVERIES )); then
      fail_fast "launch stuck $elapsed s (limit $HANG s) and the $used allowed recovery was already used" "$test"
      return
    fi
    if [[ -n $state_file ]]; then echo $((used + 1)) > "$state_file"; fi
    echo "::warning::Duo UI launch watchdog: launch of $BUNDLE_ID stuck $elapsed s (limit $HANG s) in ${test:-unknown}; killing the app on the Duo (recovery $((used + 1)) of $MAX_RECOVERIES). The failed test is rerun once by ui-launch-timeout-retry.sh."
    echo "AERODJ-LAUNCH-WATCHDOG: killed the app after $elapsed s stuck in Launch (${test:-unknown})"
    bounded "$DIAG" "${SIMCTL[@]}" spawn "$udid" launchctl list 2>&1 | grep -i "${BUNDLE_ID##*.}" | sed -e 's/^/AERODJ-LAUNCH-WATCHDOG diag launchctl: /' || true
    bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    killed_at=$(now)
  done
}

"$@" > >(tee "$wlog") 2>&1 &
cmd_pid=$!
monitor &
monitor_pid=$!

wait "$cmd_pid"
status=$?
# Let the output tee finish before the monitor and the temp dir go away.
sleep 0.2
if [[ -e "$work/failfast" ]]; then
  exit "$FAILFAST_STATUS"
fi
exit "$status"
