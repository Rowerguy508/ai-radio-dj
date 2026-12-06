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
#      simulator down (so XCTest's connection dies), and stop a still-running xcodebuild. Exit
#      124 only when fail-fast actually stopped a live command. If the command has already
#      exited on its own (recovery unblocked launch() and xcodebuild returned 65, or shutdown
#      caused it to exit), that status is preserved and fail-fast is not applied. A zombie
#      (macOS kill -0 still succeeds) is treated as already exited. The
#      AERODJ-LAUNCH-WATCHDOG-FAILFAST marker tells the retry script not to rerun.
# It never changes the exit status of a command that was not stopped by the fail-fast, and it
# never touches the app unless a launch has been stuck for the full bound.
#
# This script does not rely on SIGPIPE to stop a writer. POSIX shells cannot
# un-ignore a signal that was ignored when they started, so `trap - PIPE`
# is a no-op on a runner that inherited SIG_IGN (hosted job 145909444942:
# the infinite-writer test hung for the full 10 s alarm). When the log
# copier dies and no recover is in flight, the command is sent TERM, then
# KILL after a short bound, and the run fails closed (an ::error:: line;
# an already-nonzero status is kept; a green 0 becomes 1). A dummy reader
# is opened on the log fifo so a writer cannot block forever in open().
#
# After both have been reaped, any copier wait status other than 0 or 127
# is also a lost log (same ::error::, same keep-nonzero rule). 0 is a
# clean EOF after a natural command exit. 127 is bash's wait status for a
# pid that is no longer a child: the copier was already reaped after that
# clean EOF, so a second wait returns 127. That is not a judgment that a
# missing copier binary is acceptable (perl not found also exits 127, but
# this path starts the copier first and records log_pid; a missing perl
# would fail the job in other ways). Treating 127 as lost would turn a
# healthy run red if wait raced with an earlier reap. Status 1-126 (the
# copier failed, including this script's own `open ... or exit 1`) and
# status over 128 (signalled) fail closed. Sentinel's #752 nit on 3199f5c7.
#
# The command is started in its own process group, and both the lost-copier
# and fail-fast kill paths signal that group (TERM, then KILL after
# KILL_WAIT), not just cmd_pid and `pkill -P` (direct children only).
# After xcodebuild is killed, a grandchild such as xctest is reparented
# and `pkill -P` can no longer see it; it can keep the log fifo open and
# hang the watchdog. A `ps -o pid=,ppid=` tree walk from cmd_pid has the
# same gap once reparenting happens, and can miss forks that appear
# between snapshot and kill. killpg reaches already-reparented members
# and later forks that stayed in the group. A process that calls
# setpgrp/setsid itself can leave the group; xctest does not. The
# watchdog, log copier, and monitor stay in the shell's group and are
# never the target of that kill. bash 3.2 may have no job control, so
# this does not use `set -m`. Instead the child runs perl
# POSIX::setpgid / setpgrp and then exec (same pid, works on Linux and
# macOS). setpgrp failure exits 255 before exec. Nova's #752 nit on
# 3199f5c7.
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
# Test hooks (unset in production; not in ios.yml):
#   DUO_LAUNCH_GRACE_SKIP_FILE      written when fail-fast is skipped because the command already exited
#   DUO_LAUNCH_KILL_COPIER_SECONDS  kill the log copier after this many seconds
#   DUO_LAUNCH_COPIER_EXIT          after stdin EOF, the log copier exits with
#                                   this 0-255 status (lost-log tests). Unset
#                                   in production; not in ios.yml.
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
log_pid=
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  if [[ -n $monitor_pid ]]; then kill "$monitor_pid" 2>/dev/null; wait "$monitor_pid" 2>/dev/null; fi
  if [[ -n $log_pid ]]; then kill "$log_pid" 2>/dev/null; wait "$log_pid" 2>/dev/null; fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'if [[ -n $cmd_pid ]]; then stop_command_tree; fi; exit 143' INT TERM

now() { date +%s; }

# True only if cmd_pid is a live, non-zombie process. On macOS, kill -0 succeeds
# for a zombie until the parent reaps it; treating that as "still running" made
# fail-fast turn a recovered 65 into 124.
cmd_alive() {
  [[ -n $cmd_pid ]] && kill -0 "$cmd_pid" 2>/dev/null || return 1
  case $(ps -o state= -p "$cmd_pid" 2>/dev/null) in
    *Z*) return 1 ;;
  esac
  return 0
}

# TERM, then KILL after KILL_WAIT, every process in the command's group.
# Never signals the watchdog's own group. KILL is sent even if cmd_pid
# has already exited, because an orphaned grandchild may still be running
# and holding the log fifo open.
stop_command_tree() {
  [[ -n $cmd_pid ]] || return 0
  local pgid self_pgid
  self_pgid=$(ps -o pgid= -p $$ 2>/dev/null | awk '{print $1; exit}')
  pgid=$(ps -o pgid= -p "$cmd_pid" 2>/dev/null | awk '{print $1; exit}')
  # The command was the group leader (setpgrp, then exec). If it has
  # already exited, the pgid is still that pid for any leftover members.
  if [[ -z $pgid ]]; then
    pgid=$cmd_pid
  fi
  case $pgid in
    ''|0|"$self_pgid"|"$$")
      # Defensive: setpgrp failure exits 255 before exec, so a live
      # command should not share the watchdog's group.
      if cmd_alive; then
        kill -TERM "$cmd_pid" 2>/dev/null
        sleep "$KILL_WAIT"
        if cmd_alive; then
          kill -KILL "$cmd_pid" 2>/dev/null
        fi
      fi
      return 0
      ;;
  esac
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep "$KILL_WAIT"
  kill -KILL -- "-$pgid" 2>/dev/null || true
}

# The log copier is gone and no recover is in flight: stop the command
# ourselves. SIGPIPE cannot be trusted (it may still be ignored).
stop_lost_logger() {
  : > "$work/log_lost"
  # Unblock anyone stuck in open() on the fifo now that there is no reader.
  if [[ -p $work/out ]]; then
    perl -e 'alarm 2; sysopen(F, $ARGV[0], 0) or exit 0; sleep 2' "$work/out" &
  fi
  if cmd_alive || [[ -n $cmd_pid ]]; then
    stop_command_tree
  fi
}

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

# Last recorded step line, e.g. "    t =     0.19s     Launch com.aerodj.app".
# perl, not GNU grep -b (byte offsets): the line text is enough to see whether
# the launch has moved on, and perl is already required for bounded().
last_step() {
  perl -ne 'if (/(?:^|\s)t = +\d+\.\d+s /) { $l = $_; $l =~ s/\r//g; } END { print $l if defined $l }' "$wlog" 2>/dev/null
}

fail_fast() {
  local why=$1 test=$2
  echo "::error::Duo UI launch watchdog: ${why}. Failing fast instead of waiting for the test allowance (test: ${test:-unknown}). The simulator is shut down and xcodebuild stopped; see the log above for the last recorded step."
  echo "AERODJ-LAUNCH-WATCHDOG-FAILFAST: ${why}"
  : > "$work/failfast"
  bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" shutdown "$udid" >/dev/null 2>&1 || true
  # Only record a stop if the command is still running. A recovered xcodebuild
  # may already have exited 65 (launch() unblocked) while the grace timer also
  # fired; killing a dead pid must not turn that 65 into 124.
  if cmd_alive; then
    : > "$work/failfast_stopped"
    # Group kill, not pkill -P: a grandchild can outlive cmd_pid.
    stop_command_tree
  fi
}

monitor() {
  local key='' since test used elapsed line killed_at=''
  since=$(now)
  # Stay in the loop through the grace window even after the command has
  # exited (or become a zombie), so the fail-fast / skip decision actually
  # runs instead of ending the loop at !cmd_alive.
  while :; do
    if [[ -n $killed_at ]] && (( $(now) - killed_at >= GRACE )); then
      # Command already gone: keep its own status; do not print ::error::.
      if cmd_alive; then
        fail_fast "launch still stuck $elapsed s after the app was killed (recovery used: $(recoveries_used) of $MAX_RECOVERIES)" "$test"
      else
        echo "AERODJ-LAUNCH-WATCHDOG: skip fail-fast, command already exited"
        if [[ -n ${DUO_LAUNCH_GRACE_SKIP_FILE:-} ]]; then
          : > "$DUO_LAUNCH_GRACE_SKIP_FILE"
        fi
      fi
      return
    fi
    # Logs can no longer be updated; do not keep waiting for a hung writer.
    # If a recover is already in flight, stay until grace is decided (the
    # copier often exits on EOF as soon as the recovered command does).
    if [[ -n $log_pid ]] && ! kill -0 "$log_pid" 2>/dev/null; then
      if [[ -n $killed_at ]]; then
        : # recover in flight: stay until grace is decided
      elif cmd_alive; then
        # Copier died while the command is still running: stop it ourselves.
        # A copier that just got EOF after a natural exit is not this path
        # (cmd_alive is then false).
        stop_lost_logger
        return
      else
        return
      fi
    fi
    if ! cmd_alive; then
      # No recovery in flight: we are done. After a recover, wait out grace.
      [[ -n $killed_at ]] || return
      sleep "$POLL"
      continue
    fi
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
      continue
    fi
    (( elapsed >= HANG )) || continue
    used=$(recoveries_used)
    if (( used >= MAX_RECOVERIES )); then
      if cmd_alive; then
        fail_fast "launch stuck $elapsed s (limit $HANG s) and the $used allowed recovery was already used" "$test"
      fi
      return
    fi
    if [[ -n $state_file ]]; then echo $((used + 1)) > "$state_file"; fi
    echo "::warning::Duo UI launch watchdog: launch of $BUNDLE_ID stuck $elapsed s (limit $HANG s) in ${test:-unknown}; killing the app on the Duo (recovery $((used + 1)) of $MAX_RECOVERIES). The failed test is rerun once by ui-launch-timeout-retry.sh."
    echo "AERODJ-LAUNCH-WATCHDOG: killed the app after $elapsed s stuck in Launch (${test:-unknown})"
    # Capture spawn output first, then echo prefixed lines. A grep|sed pipe
    # can fully buffer when the watchdog's stdout is a pipe (the tests'
    # command substitution) and be killed by the EXIT trap when the recovered
    # command exits 65 first, dropping the diag line (hosted job 145898104199).
    bounded "$DIAG" "${SIMCTL[@]}" spawn "$udid" launchctl list >"$work/launchctl.raw" 2>&1 || true
    grep -i "${BUNDLE_ID##*.}" "$work/launchctl.raw" >"$work/launchctl.hit" 2>/dev/null || true
    while IFS= read -r line || [[ -n $line ]]; do
      echo "AERODJ-LAUNCH-WATCHDOG diag launchctl: $line"
    done < "$work/launchctl.hit"
    bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    killed_at=$(now)
  done
}

# Line-buffer the command's output into the monitor log and stdout. `tee`
# may fully buffer when stdout is a pipe (the tests' command substitution,
# or a piped CI log), so last_step would still show Launch after a recovered
# command had already printed Tear Down and exited 65. A named pipe also
# makes the command's pid (after the setpgrp exec) the process that opened
# the fifo, not a process-substitution wrapper, under bash 3.2. Open the
# reader first so the command's open-for-write does not hang.
mkfifo "$work/out"
perl -e '
  my $log = $ARGV[0];
  open(my $f, ">", $log) or exit 1;
  select $f; $| = 1;
  select STDOUT; $| = 1;
  while (<STDIN>) { print $f $_; print STDOUT $_; }
  my $e = $ENV{DUO_LAUNCH_COPIER_EXIT};
  if (defined $e && $e =~ /^[0-9]+$/ && $e <= 255) {
    exit int($e);
  }
  exit 0;
' "$wlog" < "$work/out" &
log_pid=$!
# cmd_pid is the command itself: perl setpgrp/setpgid then exec, so the
# pid does not change and there is no wrapper subshell. The new process
# group is the command's pid, not the watchdog's. Do not try to restore
# SIGPIPE here: a shell that inherited SIG_IGN cannot un-ignore it.
perl -e '
  eval { require POSIX; POSIX::setpgid(0,0); 1 } or setpgrp(0,0) or exit 255;
  exec @ARGV;
  exit 127;
' -- "$@" > "$work/out" 2>&1 &
cmd_pid=$!
monitor &
monitor_pid=$!

# Test hook only: kill the log copier after N seconds (unset in production).
if [[ -n ${DUO_LAUNCH_KILL_COPIER_SECONDS:-} && ${DUO_LAUNCH_KILL_COPIER_SECONDS} != 0 ]]; then
  ( sleep "$DUO_LAUNCH_KILL_COPIER_SECONDS"; : > "$work/copier_killed"; kill -KILL "$log_pid" 2>/dev/null ) &
fi

# Test hook only (DUO_LAUNCH_GRACE_SKIP_FILE): do not reap until the monitor
# has recorded the fail-fast skip (command already exited at grace). A
# sleep race (parent reaps before grace) would miss that path.
if [[ -n ${DUO_LAUNCH_GRACE_SKIP_FILE:-} ]]; then
  waited=0
  bound=$((GRACE + HANG + 10))
  while [[ ! -e $DUO_LAUNCH_GRACE_SKIP_FILE && $waited -lt $bound ]]; do
    sleep 1
    waited=$((waited + 1))
  done
fi
# Reap the command, but if the copier has died and the command is still
# running, kill it instead of waiting for SIGPIPE (parent-side backup
# for the same path the monitor handles). Re-check cmd_alive after
# noticing the copier is gone: a natural exit closes the fifo and the
# copier then exits 0, which must not be treated as a lost log.
while cmd_alive; do
  if [[ -n $log_pid ]] && ! kill -0 "$log_pid" 2>/dev/null; then
    if cmd_alive; then
      stop_lost_logger
    fi
    break
  fi
  sleep 0.1
done
wait "$cmd_pid" 2>/dev/null
status=$?
# Reap the log copier so stdout and wlog are complete before we decide the
# status and the EXIT trap removes the temp dir.
log_status=0
if [[ -n $log_pid ]]; then
  wait "$log_pid" 2>/dev/null
  log_status=$?
  log_pid=
fi
# Fail-fast must not hide a command that already finished on its own.
# Recovery unblocks launch() and xcodebuild exits 65; a grace-timer race
# that only writes the failfast marker after that exit must not turn 65
# into 124 (run 47568851818, job 145826810865). 124 only when we actually
# stopped a still-running command.
if [[ -e "$work/failfast_stopped" ]]; then
  exit "$FAILFAST_STATUS"
fi
# Fail closed on a lost log. Keep an already-nonzero command status;
# a green 0 becomes 1.
# log_lost: we killed a still-running command after the copier died.
# copier_killed: the test hook signalled the copier.
# Any wait status other than 0 or 127: the copier failed or was signalled.
# 0 is a clean EOF. 127 is bash wait on an already-reaped child (see header).
copier_lost=
case $log_status in
  0|127) ;;
  *) copier_lost=1 ;;
esac
if [[ -e $work/log_lost || -e $work/copier_killed || -n $copier_lost ]]; then
  echo "::error::ui-launch-watchdog: command log was lost"
  if [[ $status -eq 0 ]]; then
    status=1
  fi
fi
exit "$status"
