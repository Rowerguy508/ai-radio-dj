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
#      124 only when fail-fast actually stopped a live command (the waited status is a
#      signal death, > 128). If the command has already exited on its own (recovery
#      unblocked launch() and xcodebuild returned 65, or shutdown caused it to exit), that
#      status is preserved and fail-fast is not applied. A zombie (macOS kill -0 still
#      succeeds) is treated as already exited. The AERODJ-LAUNCH-WATCHDOG-FAILFAST marker
#      tells the retry script not to rerun.
#      A stall on the hosted runner is not grace. date +%s jumps across a gap where the
#      command was not scheduled either (run 47621115808, job 145992600560: the kill was
#      reported at 2 s, the diag line was already back, and fail-fast still said "stuck
#      17 s" and exited 124; run 47621141037, job 145992395288: recovered hang exited 124
#      with "20 s"; run 47709044248, job 146270212470: hang elapsed 15 s against a 2 s
#      limit, then fail-fast said "stuck 3 s" and the recovered hang exited 124). A gap
#      longer than one production poll is that jump, including 3–5 s, which the old
#      "> 5 s" gate left on the clock. The test grace is 3 s, so those gaps expired it
#      before the command could exit 65. The excess is removed. 124 remains the result
#      when the launch is still stuck after a real grace and this process had to kill
#      the command. A stall inside the post-decision KILL_WAIT sleep is not this path:
#      the signal is sent only after grace has already expired on a live command.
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
# DUO_LAUNCH_COPIER_EXIT (unset in production) makes the copier exit with
# that status after stdin EOF.
#
# The command is started in its own process group (perl POSIX::setpgid /
# setpgrp, then exec, so cmd_pid stays the command and the group id is
# that pid). Lost-copier, fail-fast, and INT/TERM signal that group with
# killpg: TERM, then KILL after KILL_WAIT while a member is still live.
# Not cmd_pid and `pkill -P` (direct children only). After the leader dies
# (SIGPIPE, or `sleep 300 & exec yes`), a non-writing member is reparented
# and `pkill -P` cannot see it; it keeps the log fifo open. The group is
# signalled even then, including when cmd_alive is already false (#758).
# The kill never targets pgid 0 or the watchdog's own group. A process
# that calls setpgrp/setsid itself can leave the group; xctest does not.
# bash 3.2 may have no job control, so this does not use `set -m`.
# setpgrp failure exits 255 before exec. Nova's #752 nit on 3199f5c7.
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
#   DUO_LAUNCH_COPIER_KILL_DELAY    test-only. After the hook marks the copier
#                                   killed, wait this many seconds before the
#                                   signal and hold the fifo open, so the
#                                   copier is still alive. Unset in production.
#   DUO_LAUNCH_COPIER_EXIT          after stdin EOF, the log copier exits with
#                                   this 0-255 status (lost-log tests). Unset
#                                   in production; not in ios.yml.
#   DUO_LAUNCH_CLOCK_JUMP_SECONDS   add this many seconds to now() after killed_at is recorded
#   DUO_LAUNCH_FAKE_CLOCK           test-only file of the integer clock. Unset in production,
#                                   which keeps date +%s and real sleeps. When set, each poll
#                                   advances that file by 1 and a stall is one added jump.
#   DUO_LAUNCH_FAKE_CLOCK_ACK       test-only. The command writes the clock value it has seen.
#                                   A poll does not start the next tick until this catches up
#                                   or the command has exited, so the result does not depend on
#                                   how slow the runner is to schedule either process.
#   DUO_LAUNCH_ACK_REFUSE           test-only. pace() counts the tick and reports the ack
#                                   missed immediately. It does not wait on the wall clock.
#                                   Unset in production; not in ios.yml.
#   DUO_LAUNCH_SIMCTL_READY_HOOK    test-only. When set, bounded() waits until the simctl
#                                   child writes its ready fifo or exits (EOF). Real simctl
#                                   never writes that fifo. Unset in production, and bounded()
#                                   does not create or read it. Not in ios.yml.
# The fake-clock fifos (decide, tick, cmdwait) are created in the
# per-run work directory from mktemp and removed by the EXIT trap.
#   DUO_LAUNCH_FORCE_SIGNAL_PID     test-only, and only when DUO_LAUNCH_FAKE_CLOCK is set.
#                                   The pid-only kill signals this instead of cmd_pid.
#                                   Without the fake clock it is ignored and one skip line
#                                   is logged. Unset in production.
#   DUO_LAUNCH_FORCE_SIGNAL_PGID    test-only, and only when DUO_LAUNCH_FAKE_CLOCK is set.
#                                   The group kill uses this pgid. Without the fake clock
#                                   it is ignored and one skip line is logged.
#   DUO_LAUNCH_AFTER_WAIT_PID       test-only file, and only when DUO_LAUNCH_FAKE_CLOCK is
#                                   set. After the final wait, the cleared cmd_pid is
#                                   written here. Without the fake clock it is ignored and
#                                   one skip line is logged. Unset in production.
#   DUO_LAUNCH_REAP_HOLD            test-only. The reap loop does not treat copier
#                                   death or cmd_alive as an exit, which is a macOS
#                                   zombie (kill -0 stays true) plus a wedged ps
#                                   (cmd_alive stays true). The 2s deadline is the
#                                   exit. Unset in production; not in ios.yml.
#   DUO_LAUNCH_MAC_ZOMBIE           test-only. kill -0 on an exited child stays true
#                                   until wait, the way macOS bash 3.2 treats an
#                                   unreaped zombie. Unset in production; not in ios.yml.
#   DUO_LAUNCH_STALE_JOBS           test-only. The jobs table keeps saying Running
#                                   after the leader exits, so death is only ps
#                                   state Z. Unset in production; not in ios.yml.
#   DUO_LAUNCH_PS_CAP_ALIGN         test-only. Before the shell ps deadline,
#                                   wait until just before the next whole second
#                                   so a SECONDS compare fires early. Unset in
#                                   production; not in ios.yml.
#   DUO_LAUNCH_PS_CAP_MARK          test-only file prefix. The shell ps cap
#                                   writes <prefix>.<token>.start and .fired.
#                                   Unset in production; not in ios.yml.
#   DUO_LAUNCH_TEST_PGID_KILL_ERR   test-only, and only when DUO_LAUNCH_FAKE_CLOCK
#                                   is set. eperm or esrch: a pgid TERM or KILL is
#                                   not sent, and kill reports that error, the way
#                                   macOS reports EPERM for a group whose members
#                                   are all zombies. Without the fake clock it is
#                                   ignored and one skip line is logged. Unset in
#                                   production; not in ios.yml.
#   DUO_LAUNCH_SWAP_CMD             test-only. After a timed-out state ps, start
#                                   this command as the new leader and leave the
#                                   backoff memo set. Unset in production; not
#                                   in ios.yml.
# bash 3.2 compatible (the hosted macOS runner's /bin/bash).
set -uo pipefail

# Close fds without `exec N>&- 2>/dev/null`. An exec that only redirects
# applies every redirection to this shell, so the 2>/dev/null would
# permanently drop stderr (CASE force-pid-no-clock: the skip line vanished).
close_fds() {
  local fd
  # Park stderr ourselves. A 2>/dev/null on the exec makes bash park the
  # old stderr on a free fd, and that fd may be one of the ones we close
  # (the copier killer has 7, 8, and 10 free). The restore then fails and
  # stderr stays on /dev/null, so the "copier kill after N fake ticks"
  # line never reaches the test.
  exec 50>&2
  exec 2>/dev/null
  for fd in "$@"; do
    eval "exec ${fd}>&-" || true
  done
  exec 2>&50
  exec 50>&-
}

# Test hook only. Installed before the monitor is forked so that subshell
# inherits it. A real kill -0 that fails (the process is gone) still returns
# success until this shell has waited the pid. pgid checks pass -- and are
# unchanged: a zombie-only group is EPERM, not this lie.
if [[ -n ${DUO_LAUNCH_MAC_ZOMBIE:-} ]]; then
  mac_waited=
  kill() {
    if [[ ${1:-} == -0 && ${2:-} != -- ]]; then
      local pid=${2:-}
      builtin kill -0 -- "$pid" 2>/dev/null && return 0
      case " ${mac_waited:-} " in
        *" $pid "*) return 1 ;;
      esac
      return 0
    fi
    builtin kill "$@"
  }
  wait() {
    local a
    for a in "$@"; do
      case $a in
        ''|-*) ;;
        *) mac_waited="${mac_waited:-} $a" ;;
      esac
    done
    builtin wait "$@"
  }
fi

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
# Test hook only. A set path that is missing, empty, or not a whole number
# must exit 2 here, in the main shell, before any $(( )) on its contents.
if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
  fake_raw=''
  if [[ ! -f $DUO_LAUNCH_FAKE_CLOCK ]]; then
    echo "::error::ui-launch-watchdog: DUO_LAUNCH_FAKE_CLOCK file is missing ($DUO_LAUNCH_FAKE_CLOCK)" >&2
    exit 2
  fi
  fake_raw=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || true)
  fake_raw=${fake_raw//[[:space:]]/}
  if [[ -z $fake_raw ]]; then
    echo "::error::ui-launch-watchdog: DUO_LAUNCH_FAKE_CLOCK file is empty" >&2
    exit 2
  fi
  case $fake_raw in
    *[!0-9]*)
      echo "::error::ui-launch-watchdog: DUO_LAUNCH_FAKE_CLOCK file is not a whole number" >&2
      exit 2
      ;;
  esac
  unset fake_raw
  # Latched only after the file is accepted. Kill-target hooks read this,
  # not the environment again, so they stay off unless the fake clock was
  # explicitly enabled here.
  fake_clock_on=1
else
  fake_clock_on=0
fi

work=$(mktemp -d)
wlog="$work/output.log"
# Test hook. The ps wrapper reads the new leader's pid from this file.
if [[ -n ${DUO_LAUNCH_RELAUNCH_CMD:-} ]]; then
  DUO_LAUNCH_RELAUNCH_PID_FILE=$work/relaunched_pid
  export DUO_LAUNCH_RELAUNCH_PID_FILE
fi
if [[ -n ${DUO_LAUNCH_SWAP_CMD:-} ]]; then
  DUO_LAUNCH_SWAP_PID_FILE=$work/swap_pid
  export DUO_LAUNCH_SWAP_PID_FILE
fi
: > "$wlog"
monitor_pid=
cmd_pid=
log_pid=
copier_killer_pid=
# shellcheck disable=SC2317,SC2329 # invoked by the EXIT trap
cleanup() {
  if [[ -n $monitor_pid ]]; then kill "$monitor_pid" 2>/dev/null; wait "$monitor_pid" 2>/dev/null; fi
  if [[ -n ${copier_killer_pid:-} ]]; then
    pkill -KILL -P "$copier_killer_pid" 2>/dev/null || true
    kill -KILL "$copier_killer_pid" 2>/dev/null || true
    wait "$copier_killer_pid" 2>/dev/null || true
  fi
  if [[ -n $log_pid ]]; then kill "$log_pid" 2>/dev/null; wait "$log_pid" 2>/dev/null; fi
  # Drop the write ends so a command blocked on cmdwait sees EOF, then
  # remove the fifos with the rest of the work directory.
  close_fds 6 7 8 10 11
  rm -rf "$work"
}
trap cleanup EXIT
trap 'if [[ -n $cmd_pid ]]; then stop_command_tree; fi; exit 143' INT TERM

# Test hook (unset in production): after killed_at is recorded, now() adds
# DUO_LAUNCH_CLOCK_JUMP_SECONDS. A real stall moves the clock forward and
# does not step backwards. The fake clock writes the jump into its file
# once. date +%s adds it on every later read, so the first gap is the jump
# and later gaps are real seconds again.
jump_seconds() {
  local add=0
  if [[ -n ${DUO_LAUNCH_CLOCK_JUMP_SECONDS:-} && -f ${work}/clock_jump ]]; then
    case $DUO_LAUNCH_CLOCK_JUMP_SECONDS in
      ''|*[!0-9]*) ;;
      *) add=$DUO_LAUNCH_CLOCK_JUMP_SECONDS ;;
    esac
  fi
  echo "$add"
}

now() {
  local t add
  if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    t=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
    if [[ ! -f ${work}/clock_jump_applied ]]; then
      add=$(jump_seconds)
      if (( add > 0 )); then
        t=$(( t + add ))
        echo "$t" > "$DUO_LAUNCH_FAKE_CLOCK"
        : > "${work}/clock_jump_applied"
      fi
    fi
    echo "$t"
    return
  fi
  t=$(date +%s)
  add=$(jump_seconds)
  if (( add > 0 )); then
    t=$(( t + add ))
  fi
  echo "$t"
}

# One poll. Production sleeps POLL seconds. The fake clock advances one
# integer second, then waits until the command has observed that value.
pace() {
  if [[ -z ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    sleep "$POLL"
    return
  fi
  local t a
  t=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
  t=$(( t + 1 ))
  echo "$t" > "$DUO_LAUNCH_FAKE_CLOCK"
  note_tick
  # The hook is the event. The clock tick above is that event, not a
  # wall-clock give-up. A late ack must not move the clock by itself.
  if [[ -n ${DUO_LAUNCH_ACK_REFUSE:-} ]]; then
    echo "::error::ui-launch-watchdog: fake clock ack did not reach $t" >&2
    return 0
  fi
  if [[ -z ${DUO_LAUNCH_FAKE_CLOCK_ACK:-} ]]; then
    # No handshake (copier-death cases). Yield once so the copier killer,
    # blocked on the tick fifo, is scheduled. The tick is still 1.
    sleep 0.01
    return
  fi
  # The ack, or the command exiting, is the event. This yield is not a
  # give-up and does not advance the clock again.
  while cmd_alive; do
    a=$(cat "$DUO_LAUNCH_FAKE_CLOCK_ACK" 2>/dev/null || echo 0)
    case $a in
      ''|*[!0-9]*) a=0 ;;
    esac
    [[ $a -ge $t ]] && return 0
    sleep 0.05
  done
}

# After TERM, production waits KILL_WAIT real seconds. The fake clock moves
# that many seconds and yields until the command has exited or is clearly
# still alive (a trap that exits 0 runs; a process that ignores TERM does not).
wait_kill() {
  local t a target
  if [[ -z ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    # The line is the test's proof that this sleep ran. Wall time is not:
    # on a booted Duo, ps_bounded's 2s cap plus the monitor's poll add up
    # past KILL_WAIT even when the group check skips this function
    # (iOS run 48285078140, CASE term-clears-group, 8s, exit 0, no ::error).
    if (( KILL_WAIT > 0 )); then
      echo "ui-launch-watchdog: waiting ${KILL_WAIT}s before KILL" >&2
    fi
    sleep "$KILL_WAIT"
    return
  fi
  if (( KILL_WAIT > 0 )); then
    t=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
    target=$(( t + KILL_WAIT ))
    echo "$target" > "$DUO_LAUNCH_FAKE_CLOCK"
    note_tick
  else
    target=0
  fi
  # KILL_WAIT is a count of fake ticks the command acks, not wall yields.
  while cmd_alive; do
    if (( KILL_WAIT == 0 || target == 0 )); then
      break
    fi
    if [[ -z ${DUO_LAUNCH_FAKE_CLOCK_ACK:-} ]]; then
      break
    fi
    a=$(cat "$DUO_LAUNCH_FAKE_CLOCK_ACK" 2>/dev/null || echo 0)
    case $a in
      ''|*[!0-9]*) a=0 ;;
    esac
    (( a >= target )) && break
    sleep 0.05
  done
}

# 0 if ps shows a non-zombie state, or ps did not return (rc>128).
# 1 if the state is Z, empty, or ps exited 1-128.
# kill -0 already succeeded. A ps we killed ourselves (alarm, exit > 128)
# did not answer; the command is not dead. Treating that as dead made
# stop_command_tree send TERM and the Duo step exit 143 before xcodebuild
# printed (job 147067352686). A finished ps with an empty state is still
# gone (the 124 bug). State Z is gone too: under the fake clock, cmd_alive
# is kill -0 only, and macOS kill -0 succeeds on an unreaped zombie, so a
# natural copier EOF was "command log was lost".
ps_state_alive() {
  local st rc np
  if [[ -n ${DUO_LAUNCH_RELAUNCH_PID_FILE:-} && -s ${DUO_LAUNCH_RELAUNCH_PID_FILE} ]]; then
    np=$(tr -dc '0-9' < "$DUO_LAUNCH_RELAUNCH_PID_FILE")
    if [[ -n $np && $np != "$cmd_pid" ]]; then
      cmd_pid=$np
      # The timeout memo is the old leader. A new pid has not been looked at.
      unset cmd_ps_retry_at cmd_ps_retry_for
    fi
  fi
  # A timed-out state ps did not see the leader die. Repeating it on the
  # next poll is another 2s cap. On the Duo those caps run long enough that
  # fail-fast loses to the harness alarm (iOS run 48521830405, job
  # 149066911283: 53s, exit 142, want 124). Skip for 3s, then look again.
  # A permanent skip hides a later zombie: macOS kill -0 stays true, so
  # death is state Z, and the launch sits until the hang deadline (124).
  # 3s is inside ps-state-block-alive-alarm (one 2s cap, then fail-fast,
  # alarm 5) and still short of that hang.
  # Skip only for the leader that timed out. A new pid has not been
  # looked at, even when nothing unset the memo (CASE ps-retry-for-pid,
  # 6.767s with the pid unchecked).
  # Fake clock: skip until the command has acked 3 more ticks. Real
  # clock: bash SECONDS, the production backoff.
  if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    if [[ -n ${cmd_ps_retry_clock:-} && ${cmd_ps_retry_for:-} == "$cmd_pid" ]]; then
      local nowv
      nowv=$(now)
      if (( nowv < cmd_ps_retry_clock )); then
        return 0
      fi
    fi
  elif [[ -n ${cmd_ps_retry_at:-} && ${cmd_ps_retry_for:-} == "$cmd_pid" ]] && (( SECONDS < cmd_ps_retry_at )); then
    return 0
  fi
  st=$(ps_bounded -o state= -p "$cmd_pid" 2>/dev/null)
  rc=$?
  if (( rc > 128 )); then
    if [[ -n ${work:-} ]]; then
      : > "$work/ps_timed_out"
    fi
    if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
      cmd_ps_retry_clock=$(( $(now) + 3 ))
    else
      cmd_ps_retry_at=$((SECONDS + 3))
    fi
    cmd_ps_retry_for=$cmd_pid
    # Test hook, not DUO_LAUNCH_RELAUNCH_CMD. The new leader is adopted and
    # the backoff variables are left set. The skip must compare the pid.
    if [[ -n ${DUO_LAUNCH_SWAP_CMD:-} && ${in_monitor:-0} -eq 0 && -z ${cmd_swapped:-} ]]; then
      cmd_swapped=1
      echo "$cmd_pid" > "$work/swap_old"
      launch_cmd "$DUO_LAUNCH_SWAP_CMD" >/dev/null 2>&1 &
      cmd_pid=$!
      echo "$cmd_pid" > "$work/swap_pid"
    fi
    return 0
  fi
  if (( rc != 0 )); then
    return 1
  fi
  case $st in
    *Z*) return 1 ;;
    *[![:space:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

# True only if cmd_pid is a live, non-zombie process. On macOS, kill -0 succeeds
# for a zombie until the parent reaps it; treating that as "still running" made
# fail-fast turn a recovered 65 into 124. An empty ps state (process already
# gone, or ps could not see it) is not alive either: a missing state used to
# fall through to "alive" and the same 124.
cmd_alive() {
  [[ -n $cmd_pid ]] && kill -0 "$cmd_pid" 2>/dev/null || return 1
  # ps on a booted Duo runner is seconds per call. Polling it on every fake-clock
  # tick made healthy and quiet take ~100s each (job 146539351353) and the
  # 5 minute step died on the next case. kill -0 is the poll. The grace
  # decision and the lost-log decision use cmd_alive_real, and the parent
  # reap uses the job table.
  if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    return 0
  fi
  # The jobs table already says this leader has exited. A wedged ps must
  # not turn that zombie into "alive" and cost another 2s cap
  # (iOS run 48446168945, CASE reap-deadline, 11s). The monitor is a
  # subshell and has no jobs row, so it still uses ps.
  fake_cmd_gone && return 1
  ps_state_alive
  return $?
}

# One ps, not a poll. A zombie must not become 124, and must not turn a
# natural copier EOF into "command log was lost". A timed-out ps is alive.
cmd_alive_real() {
  [[ -n $cmd_pid ]] && kill -0 "$cmd_pid" 2>/dev/null || return 1
  fake_cmd_gone && return 1
  ps_state_alive
  return $?
}

# 0 only when a finished ps shows a non-zombie state. A timed-out ps is
# not proof the leader is alive: kill -0 stays true for an unreaped
# zombie, and that timeout turned a natural copier EOF into "command log
# was lost" (ps-helper-block exit 1, bash 3.2 under load).
copier_peer_alive() {
  local st rc
  [[ -n $cmd_pid ]] && kill -0 "$cmd_pid" 2>/dev/null || return 1
  fake_cmd_gone && return 1
  st=$(ps_bounded -o state= -p "$cmd_pid" 2>/dev/null)
  rc=$?
  if (( rc != 0 )); then
    return 1
  fi
  case $st in
    *Z*) return 1 ;;
    *[![:space:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

# Job-table check. ps is not used. "Done" is an exited command, including a
# macOS zombie that still answers kill -0. Defined before the monitor is
# forked: a function defined later is not in that subshell. The monitor has
# no jobs row, so this falls through to kill -0 and the monitor still uses ps.
# Set once the parent's jobs table has listed this leader. A later empty
# row means it exited. The monitor never sees that table.
cmd_job_seen=0
fake_cmd_gone() {
  local line
  if [[ -n ${DUO_LAUNCH_STALE_JOBS:-} ]]; then
    # Jobs still say Running. A later Z is the only death signal.
    if ps_state_alive; then
      return 1
    fi
    return 0
  fi
  line=$(jobs -l 2>/dev/null | awk -v p="$cmd_pid" '{ for (i = 1; i <= NF; i++) if ($i == p) { print; exit } }')
  case $line in
    *Running*|*Suspended*)
      cmd_job_seen=1
      return 1
      ;;
    *Done*|*Exit*|*Killed*|*Terminated*)
      cmd_job_seen=1
      return 0
      ;;
  esac
  # The monitor has no jobs row. kill -0 is its only signal, and a macOS
  # zombie still answers it, so the monitor keeps using ps.
  if [[ ${in_monitor:-0} -eq 1 ]]; then
    kill -0 "$cmd_pid" 2>/dev/null || return 0
    return 1
  fi
  # Parent. The row was here and is gone, or the process itself is gone
  # (builtin kill -0, not the zombie lie). kill -0 staying true must not
  # keep the reap loop off the 2s deadline (iOS run 48457791071).
  if [[ $cmd_job_seen -eq 1 ]]; then
    return 0
  fi
  builtin kill -0 -- "$cmd_pid" 2>/dev/null || return 0
  return 1
}

# ps on a Duo Mac can sit for minutes inside a wedged simulator process
# (job 146812023333: CASE healthy, then the 5 minute step timeout, awk
# still alive). The child is killed from the parent. alarm-then-exec is
# not enough, because a shell ps wrapper (and some execs) clear the alarm.
# $SIG{ALRM} around waitpid is not enough either: the hosted macOS perl
# defers that handler until waitpid returns, so a wedged ps runs on past
# 2s. Nightly 48142643560 then hit the self-test's own alarm 15. This
# script's EXIT trap turns that SIGALRM into exit 142 before
# fake_clock_hook runs, and the skip-count check reads it as
# FORCE_SIGNAL_PID being honored. Poll with WNOHANG instead. The pid stays
# our child until we reap it, so the timeout kill cannot hit a reused pid.
ps_bounded() {
  # Optional first argument: the bound in whole seconds (default 2).
  # Only group_gone_or_zombie passes one, for its retry.
  local ps_limit=2
  case ${1:-} in
    --limit)
      ps_limit=$2
      shift 2
      case $ps_limit in
        ''|*[!0-9]*|0) ps_limit=2 ;;
      esac
      ;;
  esac
  # The 2s bound is this shell, not perl. A command substitution waits
  # for every writer of its pipe and for waitpid, and macOS perl does not
  # run the timeout while waitpid is stuck inside a wedged ps (iOS run
  # 48539309923, job 149127185715: ps-state-block-alive 61s, exit 142,
  # alarm was 43s). The worker is not a child and does not hold that
  # pipe. This loop kills it at 2s even if it is blocked in waitpid.
  local dir start w rc cap_pid
  dir=$(mktemp -d "${TMPDIR:-/tmp}/psb.XXXXXX") || return 127
  : > "$dir/out"
  perl -e '
    use POSIX qw(WNOHANG);
    my $dir = shift @ARGV;
    my $limit = shift @ARGV;
    $limit = 2 unless defined $limit && $limit =~ /^[0-9]+$/ && $limit > 0;
    my $worker = fork();
    exit 127 unless defined $worker;
    exit 0 if $worker;
    open(STDIN, "<", "/dev/null");
    open(STDOUT, ">", "/dev/null");
    open(STDERR, ">", "/dev/null");
    eval { POSIX::setsid(); };
    open(my $pf, ">", "$dir/pid") or exit 127;
    print $pf $$;
    close $pf;
    my $finish = sub {
      my ($code, $buf) = @_;
      if (defined $buf && length $buf) {
        open(my $of, ">", "$dir/out") or exit 127;
        print $of $buf;
        close $of;
      }
      open(my $rf, ">", "$dir/rc.tmp") or exit 127;
      print $rf $code;
      close $rf;
      rename("$dir/rc.tmp", "$dir/rc");
      exit $code;
    };
    pipe(my $rd, my $wr) or $finish->(127, "");
    my $pid = fork();
    $finish->(127, "") unless defined $pid;
    if ($pid == 0) {
      close $rd;
      open(STDOUT, ">&", $wr) or exit 127;
      close $wr;
      # Stay in the worker group when the helper is blocked in waitpid,
      # so the shell kill of that group also kills this ps.
      setpgrp(0, 0) unless $ENV{DUO_LAUNCH_PS_HELPER_BLOCK};
      exec @ARGV;
      exit 127;
    }
    close $wr;
    if ($ENV{DUO_LAUNCH_PS_HELPER_BLOCK}) {
      waitpid($pid, 0);
      $finish->(0, "");
    }
    my $hires = eval { require Time::HiRes; 1 };
    my $now = sub {
      return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC) if $hires;
      return time();
    };
    my $start = $now->();
    my $buf = "";
    my $got = 0;
    my $read_some = sub {
      my $rin = "";
      vec($rin, fileno($rd), 1) = 1;
      my $n = select($rin, undef, undef, 0.05);
      return unless $n && $n > 0;
      my $chunk = "";
      my $r = sysread($rd, $chunk, 8192);
      $buf .= $chunk if $r && $r > 0;
    };
    while (1) {
      my $w = waitpid($pid, WNOHANG);
      $read_some->();
      if ($w == $pid) { $got = 1; last; }
      last if $w < 0;
      last if ($now->() - $start) >= $limit;
    }
    if (!$got) {
      kill 9, -$pid;
      kill 9, $pid;
      my $i = 0;
      while ($i < 5) {
        my $ww = waitpid($pid, WNOHANG);
        last if $ww == $pid || $ww < 0;
        select(undef, undef, undef, 0.02);
        $i++;
      }
      $finish->(142, $buf);
    }
    while (1) {
      my $rin = "";
      vec($rin, fileno($rd), 1) = 1;
      my $n = select($rin, undef, undef, 0.05);
      last unless $n && $n > 0;
      my $chunk = "";
      my $r = sysread($rd, $chunk, 8192);
      last unless $r && $r > 0;
      $buf .= $chunk;
    }
    my $st = $?;
    if ($st & 127) { $finish->(142, $buf); }
    $finish->($st >> 8, $buf);
  ' "$dir" "$ps_limit" ps "$@"
  # Test hook. Capture the clock just before it ticks. A whole-second
  # SECONDS compare then fires after about 1s (CASE ps-cap-seconds, 1.121s).
  # The deadline below is CLOCK_MONOTONIC, so that alignment does not
  # shorten it.
  if [[ -n ${DUO_LAUNCH_PS_CAP_ALIGN:-} ]]; then
    perl -e 'use Time::HiRes qw(time sleep); my $f = time() - int(time()); sleep(0.92 - $f) if $f < 0.92;'
  fi
  start=$(mono_now)
  token=$(basename "$dir")
  if [[ -n ${DUO_LAUNCH_PS_CAP_MARK:-} ]]; then
    printf '%s\n' "$start" > "${DUO_LAUNCH_PS_CAP_MARK}.${token}.start"
  fi
  # One perl for this cap, not one per 50ms check. mono_deadline here
  # forked perl about 40 times per 2s cap (measured 76 starts for two
  # caps). The shell loop only watches the flag. PS_CAP_DEADLINE is the
  # marker the test counts. Command substitution waits for this child,
  # so every return reaps it.
  perl -e '
    # PS_CAP_DEADLINE
    my $hires = eval { require Time::HiRes; 1 };
    my $now = sub {
      return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC) if $hires;
      return time();
    };
    my $limit = $ARGV[1];
    $limit = 2 unless defined $limit && $limit =~ /^[0-9]+$/ && $limit > 0;
    my $end = $now->() + $limit;
    while ($now->() < $end) {
      my $left = $end - $now->();
      last if $left <= 0;
      select(undef, undef, undef, $left > 0.05 ? 0.05 : $left);
    }
    open(my $f, ">", $ARGV[0]) or exit 0;
    print $f "1\n";
    close $f;
  ' "$dir/cap_due" "$ps_limit" >/dev/null 2>&1 &
  cap_pid=$!
  while [[ ! -s $dir/rc ]]; do
    if [[ -s $dir/cap_due ]]; then
      if [[ -n ${DUO_LAUNCH_PS_CAP_MARK:-} ]]; then
        mono_now > "${DUO_LAUNCH_PS_CAP_MARK}.${token}.fired"
      fi
      w=
      if [[ -s $dir/pid ]]; then
        w=$(tr -dc '0-9' < "$dir/pid")
      fi
      if [[ -n ${w:-} ]]; then
        pkill -KILL -P "$w" 2>/dev/null || true
        kill -KILL -- "-$w" 2>/dev/null || true
        kill -KILL "$w" 2>/dev/null || true
      fi
      kill -KILL "$cap_pid" 2>/dev/null || true
      wait "$cap_pid" 2>/dev/null || true
      rm -rf "$dir"
      return 142
    fi
    sleep 0.05
  done
  kill -KILL "$cap_pid" 2>/dev/null || true
  wait "$cap_pid" 2>/dev/null || true
  cat "$dir/out" 2>/dev/null || true
  rc=$(tr -dc '0-9' < "$dir/rc")
  rm -rf "$dir"
  return "${rc:-1}"
}

# 0 when no member of pgid $1 is left, or every member left is a zombie.
# Used only after a pgid kill failed with EPERM. ps -Ao, not -eo, -axo or
# -g: BSD/macOS ps reads -e as "environment" outside unix2003 mode, and
# procps ps then rejects -E (Duo job 153314877545: CASE pgid-eperm-exited
# failed on hosted macOS). -A lists every process on both. -g selects by
# process group on BSD ps but by real group id on procps, and the
# wedged-ps test blocks any ps with ax in its arguments. A ps that
# fails, times out (ps_bounded rc > 128) or prints nothing is not proof the
# group is gone, so the caller keeps the error.
group_gone_or_zombie() {
  local g=$1 raw rc attempt
  # A listing that fails, times out or is empty is not proof of anything.
  # On a loaded hosted macOS the 2s ps cap can expire before ps -Ao has
  # listed the table (Duo jobs 156762088160 and 156641249177: CASE
  # pgid-eperm-exited reported the EPERM of a group that had exited). Ask
  # again, with a longer bound, before the caller keeps the EPERM. A
  # listing that answers is judged on the first answer: a live member is
  # still reported, and a wedged ps costs at most 2s + 6s here.
  for attempt in 1 2; do
    if [[ $attempt -eq 1 ]]; then
      raw=$(ps_bounded -Ao pid=,state=,pgid= 2>/dev/null)
    else
      raw=$(ps_bounded --limit 6 -Ao pid=,state=,pgid= 2>/dev/null)
    fi
    rc=$?
    if (( rc == 0 )) && [[ -n $raw ]]; then
      break
    fi
  done
  # Do not use ${raw//[[:space:]]/} here: macOS bash 3.2's global pattern
  # substitution scales super-quadratically on full ps -Ao output (100-400s
  # at 100% CPU; Duo job 156396964239). Empty raw returns 1 directly and
  # awk's NF { rows = 1 } rejects whitespace-only output.
  if (( rc != 0 )) || [[ -z $raw ]]; then
    return 1
  fi
  printf '%s\n' "$raw" | awk -v g="$g" '
    NF { rows = 1 }
    $3 == g { members = 1; if ($2 !~ /Z/) live = 1 }
    END { exit (rows && !live) ? 0 : 1 }'
}

# True when pgid still has a member that is not a zombie. A ps that does
# not return is treated as live so the caller still sends KILL.
# The pgid stop path does not call this: that ps -ax must not delay KILL
# (iOS run 48259945022).
group_has_live() {
  local g=$1 raw rc
  raw=$(ps_bounded -axo state=,pgid= 2>/dev/null)
  rc=$?
  if (( rc > 128 )); then
    return 0
  fi
  printf '%s\n' "$raw" | awk -v g="$g" '$2==g && $1 !~ /Z/ { found=1 } END { exit found ? 0 : 1 }'
}

# True when $1 is a decimal integer greater than 1. 0, 1, 01, and anything
# that is not all digits are rejected. kill -- 0 or -- 1 is not a single
# child: 0 is this process group, 1 is init.
pid_above_one() {
  local n=$1
  case $n in
    ''|*[!0-9]*) return 1 ;;
  esac
  while [[ $n == 0* ]]; do
    n=${n#0}
  done
  [[ -n $n && $n != 1 ]]
}

# sig is TERM or KILL. kind is pid or pgid. id is the number, without the
# leading dash. A target that is not an integer above 1 is not signalled;
# the skip is logged. -- keeps a negative pgid from being parsed as a flag.
signal_checked() {
  local sig=$1 kind=$2 id=$3 target err
  if [[ $kind == pgid ]]; then
    target="-$id"
  else
    target=$id
  fi
  if ! pid_above_one "$id"; then
    echo "ui-launch-watchdog: skip $sig ($kind), target is not a pid above 1 (${id:-empty})" >&2
    return 0
  fi
  # ESRCH (no such process) is success: TERM often clears the group before
  # KILL. Other failures, such as EPERM, still surface. No set -e here
  # (set -uo pipefail); a nonzero return is what set -e would abort on.
  if [[ $kind == pgid && -n ${DUO_LAUNCH_TEST_PGID_KILL_ERR:-} ]] \
      && fake_clock_hook DUO_LAUNCH_TEST_PGID_KILL_ERR; then
    # Test hook: report the error without sending the signal.
    case $DUO_LAUNCH_TEST_PGID_KILL_ERR in
      esrch) err="kill: ($target) - No such process" ;;
      *) err="kill: ($target) - Operation not permitted" ;;
    esac
  else
    err=$(kill "-$sig" -- "$target" 2>&1) && return 0
  fi
  case $err in
    *"No such process"*|*"no such process"*) return 0 ;;
  esac
  # macOS kill on a process group reports EPERM, not ESRCH, when the group
  # has already exited or only zombies are left (Duo job 153036709736,
  # CASE wedged-ps-ax-grandchild: TERM (pgid) -24311 Operation not
  # permitted, exit 143). Nothing is left to signal then, so that is done,
  # like ESRCH. If any member is still live, or ps cannot tell, EPERM
  # still surfaces below.
  if [[ $kind == pgid ]]; then
    case $err in
      *"Operation not permitted"*|*"operation not permitted"*)
        if group_gone_or_zombie "$id"; then
          return 0
        fi
        ;;
    esac
  fi
  echo "::error::ui-launch-watchdog: $sig ($kind) ${target} failed${err:+: $err}" >&2
  return 1
}

# 0 when a test hook may change behavior. These three hooks are ignored
# unless the fake clock is set, so a real run that inherited one of them
# keeps the real kill target and does not write the pid file. One skip
# line per hook, even if stop_command_tree runs more than once.
fake_clock_hook() {
  local name=$1
  # 1 only after startup accepted the clock file. A DUO_LAUNCH_FAKE_CLOCK
  # that shows up later does not enable the hook.
  if [[ ${fake_clock_on:-0} -eq 1 ]]; then
    return 0
  fi
  if [[ ! -e $work/ignored-$name ]]; then
    : > "$work/ignored-$name"
    echo "ui-launch-watchdog: skip $name, fake clock is unset" >&2
  fi
  return 1
}

# ps state Z means the leader has already exited. KILL must not replace
# that status (natural EOF, CASE zombie-eof). A live state is not Z.
leader_is_zombie() {
  local st
  st=$(ps_bounded -o state= -p "$cmd_pid" 2>/dev/null || true)
  case $st in
    *Z*) return 0 ;;
  esac
  return 1
}

# TERM, then KILL after KILL_WAIT, every live member of the command's group.
# Called when the copier is gone or a recovery ends, including after the
# leader has exited: `sleep 300 &` outlives `exec yes` and holds the fifo.
# Never signals pgid 0 or the watchdog's own group.
stop_command_tree() {
  local pgid self_pgid signal_pid
  [[ -n $cmd_pid ]] || return 0
  # getpgrp, not ps. A timed-out ps used to leave the shell group empty,
  # and stop then ran `kill -TERM -- -$pgid` on the command pid fallback
  # or on a pgid ps did return. When that pgid is the step shell's group,
  # macOS kills the runner and the step exits 143.
  self_pgid=$(perl -e 'print getpgrp')
  signal_pid=$cmd_pid
  # Hooks before any ps. A wedged pgid ps used to run first, and the
  # harness SIGALRM (deferred until that ps returned) killed the shell
  # before this skip line existed. The test then read a missing skip as
  # the hook being honored (iOS run 48477214119).
  if [[ -n ${DUO_LAUNCH_FORCE_SIGNAL_PID:-} ]] && fake_clock_hook DUO_LAUNCH_FORCE_SIGNAL_PID; then
    signal_pid=$DUO_LAUNCH_FORCE_SIGNAL_PID
    self_pgid=
    # Refuse before any ps. The skip is the pass. A pgid lookup that does
    # not return, plus the harness SIGALRM deferred across that wait,
    # killed the shell before this line existed (iOS run 48730160468,
    # job 149798110232: CASE signal-pid, 83s, exit 142, skip line absent).
    if ! pid_above_one "$signal_pid"; then
      signal_checked TERM pid "$signal_pid"
      return 0
    fi
  fi
  pgid=
  if [[ -n ${DUO_LAUNCH_FORCE_SIGNAL_PGID:-} ]] && fake_clock_hook DUO_LAUNCH_FORCE_SIGNAL_PGID; then
    pgid=$DUO_LAUNCH_FORCE_SIGNAL_PGID
    if ! pid_above_one "$pgid"; then
      signal_checked TERM pgid "$pgid"
      return 0
    fi
  fi
  if [[ -z $pgid ]]; then
    pgid=$(ps_bounded -o pgid= -p "$cmd_pid" 2>/dev/null | awk '{print $1; exit}')
    # setpgid(0,0) makes the group id the command's pid. After the leader
    # exits, ps has no row, but leftover members still use that pgid.
    if [[ -z $pgid ]]; then
      pgid=$cmd_pid
    fi
  fi
  # pgid 0 is every process in the session. Our own group is the step shell.
  if [[ -z $self_pgid || $pgid == "0" || $pgid == "$self_pgid" ]]; then
    if cmd_alive; then
      signal_checked TERM pid "$signal_pid"
      wait_kill
      if cmd_alive && ! leader_is_zombie; then
        signal_checked KILL pid "$signal_pid"
      fi
    fi
    return 0
  fi
  signal_checked TERM pgid "$pgid"
  # kill -0 on the pgid is not ps. ESRCH means TERM already cleared the
  # group: return without wait_kill. Production KILL_WAIT is 3s
  # (sleep in wait_kill). That 3s is only for a member still alive
  # (TERM ignored). It sits after the reap loop's 2s deadline and the
  # 15s fake-clock cap, and after grace has already been decided.
  if pid_above_one "$pgid" && kill -0 -- "-$pgid" 2>/dev/null; then
    wait_kill
    if pid_above_one "$pgid" && kill -0 -- "-$pgid" 2>/dev/null && ! leader_is_zombie; then
      signal_checked KILL pgid "$pgid"
    fi
  fi
}

# The log copier is gone and no recover is in flight: stop the command
# ourselves. SIGPIPE cannot be trusted (it may still be ignored). The
# group is signalled even when the leader has already died.
stop_lost_logger() {
  : > "$work/log_lost"
  # Unblock anyone stuck in open() on the fifo now that there is no reader.
  if [[ -p $work/out ]]; then
    # Detach the unblocker from our stdout/stderr. It lives until its
    # alarm (2s), and a caller that captures the watchdog through a pipe
    # (the tests' command substitution) waits for every holder of that
    # pipe, so an inherited stdout kept CASE pgid-eperm-exited open after
    # the watchdog had exited (Duo job 153382844153: 480s, then the step's
    # 20 minute timeout in the next case). Drop the event-fifo fds too.
    (
      close_fds 6 7 8 10 11
      exec perl -e 'alarm 2; sysopen(F, $ARGV[0], 0) or exit 0; sleep 2' "$work/out"
    ) </dev/null >/dev/null 2>&1 &
  fi
  stop_command_tree
}

# A bounded command, best effort: perl's alarm ends it, as around the warm-up simctl terminate.
# The fake clock cannot use that alarm: the monitor is inside this function, so
# pace() is not advancing the clock. Waiting for the clock would never end.
# macOS bash 3.2 also leaves an exited child as a zombie for which kill -0
# still succeeds (the same trap cmd_alive already avoids). That combination
# hung the Duo step until its 5 minute timeout with no FAIL line (run
# 47777726925, job 146490189847).
bounded() {
  local seconds=$1
  shift
  if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    local start nowv pid line
    start=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
    case $start in
      ''|*[!0-9]*) start=0 ;;
    esac
    # The subshell closes the event-pipe write ends, then execs. $! stays
    # the sleeper's pid. The write below does not use those fds.
    # Test hook only. A per-call fifo in this work dir. The child signals
    # after it records the simctl line; fail-fast used to kill before that
    # write (iOS 49171603902, CASE stuck). The child inherits the write end
    # (fd 14). The fake simctl closes that fd (`exec 14>&-`) after the ready
    # byte, so the writer does not stay open for the rest of the simctl run
    # (Fry 600f30b8). A child that never writes still holds 14 until it
    # exits, and the read gets EOF. Production leaves the hook unset and
    # does not read.
    local ready=
    if [[ -n ${DUO_LAUNCH_SIMCTL_READY_HOOK:-} ]]; then
      simctl_ready_n=$(( ${simctl_ready_n:-0} + 1 ))
      ready=$work/simctl.ready.$simctl_ready_n
      rm -f "$ready"
      mkfifo "$ready"
      # 14 is RDWR so the later read-only open does not block. Do not read
      # 14: bash reports EBADF and leaves stdin closed.
      exec 14<>"$ready"
      exec 15<"$ready"
      export DUO_LAUNCH_SIMCTL_READY=$ready
    fi
    (
      close_fds 7 8 10
      if [[ -n ${ready:-} ]]; then
        exec 15<&-
      fi
      exec "$@"
    ) &
    pid=$!
    if [[ -n $ready ]]; then
      unset DUO_LAUNCH_SIMCTL_READY
      # Parent drops its write end. The child still holds the inherited
      # one until it closes fd 14 after the ready byte, or until it exits.
      exec 14<&-
    fi
    # Record the child before any kill. The script body may not run if
    # fail-fast is already set (Duo job 149924963419: pid file never
    # appeared). This write does not use the event-pipe fds.
    if [[ -n ${DUO_LAUNCH_SIMCTL_SLEEP_PID:-} ]]; then
      printf '%s\n' "$pid" > "$DUO_LAUNCH_SIMCTL_SLEEP_PID"
    fi
    if [[ -n ${DUO_LAUNCH_SIMCTL_SLEEP_EVENT:-} ]]; then
      printf 'x\n' > "$DUO_LAUNCH_SIMCTL_SLEEP_EVENT"
    fi
    if [[ -n $ready ]]; then
      # Byte, or EOF if the child exited without writing. No wall clock.
      # A preset variable: set -u must not abort the shell on EOF.
      ready_byte=
      read -r ready_byte <&15 || true
      exec 15<&-
      rm -f "$ready"
    fi
    while kill -0 "$pid" 2>/dev/null; do
      # macOS kill -0 stays true for a zombie. The jobs table already says
      # Done. Reap that immediately. Waiting out 200 sleep 0.01 yields made
      # the first hang 142s and simctl-delay 66s on hosted run 47907844191
      # (each yield was scheduled late). A child that is still Running is
      # not reaped here.
      line=$(jobs -l 2>/dev/null | awk -v p="$pid" '{ for (i = 1; i <= NF; i++) if ($i == p) { print; exit } }')
      case $line in
        *Done*|*Exit*|*Killed*|*Terminated*)
          wait "$pid" 2>/dev/null
          return $?
          ;;
      esac
      nowv=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || echo 0)
      case $nowv in
        ''|*[!0-9]*) nowv=$start ;;
      esac
      # No ps in this loop: on the Duo runner that is seconds per call.
      # Kill when the injected clock has moved by the production bound,
      # or when fail-fast is already recorded. A wall kill at 2s or 30s
      # stopped a simctl that was only slow to start (job 149788190274).
      if (( nowv - start >= seconds )) || [[ -e $work/failfast ]]; then
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 142
      fi
      sleep 0.05
    done
    wait "$pid"
    return $?
  fi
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
# Bash, not a perl process per poll. The first perl on a Duo runner is
# tens of seconds (iOS 49171603902, first CASE 78s; integration healthy
# 55s). A poll that forks perl pays that cost on every tick.
last_step() {
  local line last=
  while IFS= read -r line || [[ -n ${line:-} ]]; do
    line=${line%$'\r'}
    if [[ $line =~ (^|[[:space:]])t[[:space:]]=[[:space:]]+[0-9]+\.[0-9]+s[[:space:]] ]]; then
      last=$line
    fi
  done < "$wlog"
  printf '%s' "$last"
}

fail_fast() {
  local why=$1 test=$2
  echo "::error::Duo UI launch watchdog: ${why}. Failing fast instead of waiting for the test allowance (test: ${test:-unknown}). The simulator is shut down and xcodebuild stopped; see the log above for the last recorded step."
  echo "AERODJ-LAUNCH-WATCHDOG-FAILFAST: ${why}"
  : > "$work/failfast"
  # Shutdown before decide. The parent is blocked on the decide fifo and
  # will exit as soon as it wakes, so the simctl call has to finish first.
  bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" shutdown "$udid" >/dev/null 2>&1 || true
  # Only record a stop if the command is still running. A recovered xcodebuild
  # may already have exited 65 (launch() unblocked) while the grace timer also
  # fired; killing a dead pid must not turn that 65 into 124.
  if cmd_alive; then
    : > "$work/failfast_stopped"
  fi
  # Group kill, including after the leader has exited, so a reparented
  # member cannot keep the log fifo open. failfast_stopped is set only
  # when the leader was still alive, so a recovered 65 stays 65.
  stop_command_tree
  decide
}

skip_failfast() {
  echo "AERODJ-LAUNCH-WATCHDOG: skip fail-fast, command already exited"
  if [[ -n ${DUO_LAUNCH_GRACE_SKIP_FILE:-} ]]; then
    : > "$DUO_LAUNCH_GRACE_SKIP_FILE"
  fi
  decide
}

monitor() {
  # Close the event-pipe write ends on every exit, including a trap, so a
  # reader blocked on cmdwait or tick gets EOF instead of hanging.
  trap 'close_fds 7 8 10 14 15' EXIT
  local key='' since test used elapsed line killed_at=''
  local last_tick tick gap slide
  # This subshell does not see the parent's jobs table.
  in_monitor=1
  since=$(now)
  last_tick=$since
  # Stay in the loop through the grace window even after the command has
  # exited (or become a zombie), so the fail-fast / skip decision actually
  # runs instead of ending the loop at !cmd_alive.
  while :; do
    tick=$(now)
    gap=$(( tick - last_tick ))
    last_tick=$tick
    # gap is the time since the previous loop tick, including a stall inside
    # the previous body (diag, terminate, or sleep). A production poll is 2 s
    # and date +%s moves in whole seconds, so a gap of 2 is one scheduled
    # poll. Anything longer was this process not scheduled — the command was
    # not scheduled either — including a 3–5 s gap. The old gate only slid
    # gaps above 5 s, and the test grace is 3 s, so a 3 s stall expired it
    # (run 47709044248: "stuck 3 s", exit 124). Count one second of that gap
    # and slide the rest, never past "now".
    if [[ -n $killed_at ]] && (( gap > 2 )); then
      slide=$(( gap - 1 ))
      killed_at=$(( killed_at + slide ))
      if (( killed_at > tick )); then
        killed_at=$tick
      fi
    fi
    if [[ -n $killed_at ]] && (( tick - killed_at >= GRACE )); then
      # Fail fast whenever the command is still alive, whatever the step is
      # now. Pre-#758 (83394871) decided this only from cmd_alive. Skipping
      # when the step had left Launch left a live post-kill hang until the
      # job timeout. A step change before grace still clears killed_at, so a
      # launch that moved on inside the window is not a hang.
      if cmd_alive_real; then
        fail_fast "launch still stuck $(( tick - killed_at )) s after the app was killed (recovery used: $(recoveries_used) of $MAX_RECOVERIES)" "$test"
      else
        # Recovery ended and the leader is already gone. Reap the group.
        skip_failfast
        stop_command_tree
      fi
      decide
      return
    fi
    # Logs can no longer be updated; do not keep waiting for a hung writer.
    # If a recover is already in flight, stay until grace is decided (the
    # copier often exits on EOF as soon as the recovered command does).
    if [[ -n $log_pid ]] && ! kill -0 "$log_pid" 2>/dev/null; then
      if [[ -n $killed_at ]]; then
        : # recover in flight: stay until grace is decided
      else
        # Copier is gone. Reap the group even when the leader already died
        # (SIGPIPE, or `sleep 300 & exec yes`). A natural EOF with no
        # survivors is stop_command_tree's no-op; the killed-copier hook
        # still marks the log lost.
        # cmd_alive_real, not cmd_alive. Under the fake clock cmd_alive is
        # kill -0 only, and macOS kill -0 succeeds on an unreaped zombie,
        # so a natural EOF before the reap was "command log was lost".
        # ps state Z is gone. A timed-out ps is not a live state: the
        # monitor cannot see the parent's jobs table, and kill -0 is still
        # true for that zombie (ps-helper-block exit 1 under load).
        if [[ -e $work/copier_killed ]] || copier_peer_alive; then
          stop_lost_logger
        else
          stop_command_tree
        fi
        decide
        return
      fi
    fi
    if ! cmd_alive; then
      # No recovery in flight: we are done. After a recover, wait out grace.
      if [[ -z $killed_at ]]; then
        # Leader exited. Group members can still hold the fifo.
        stop_command_tree
        decide
        return
      fi
      pace
      continue
    fi
    pace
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
      else
        stop_command_tree
      fi
      decide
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
    while IFS= read -r line || [[ -n ${line:-} ]]; do
      echo "AERODJ-LAUNCH-WATCHDOG diag launchctl: $line"
    done < "$work/launchctl.hit"
    bounded "$SIMCTL_BOUND" "${SIMCTL[@]}" terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    killed_at=$(now)
    # Test hook only: the next now() jumps forward, as a stalled runner's
    # date +%s does. Touched after killed_at so the grace clock itself is real.
    if [[ -n ${DUO_LAUNCH_CLOCK_JUMP_SECONDS:-} ]]; then
      : > "$work/clock_jump"
    fi
  done
}

# Line-buffer the command's output into the monitor log and stdout. `tee`
# may fully buffer when stdout is a pipe (the tests' command substitution,
# or a piped CI log), so last_step would still show Launch after a recovered
# command had already printed Tear Down and exited 65. A named pipe also
# makes the command's pid (after the setpgrp exec) the process that opened
# the fifo, not a process-substitution wrapper, under bash 3.2. Open the
# reader first so the command's open-for-write does not hang.
# Fake-clock wakeups. All three fifos live in this mktemp directory and
# are removed by cleanup. A holder fd lets the read and write ends open
# without blocking; it is closed once those ends exist. The command
# opens cmdwait by path. Exec'd children close the write ends themselves
# (a child cannot set FD_CLOEXEC on this shell's descriptors). The parent
# drops its write ends after the monitor is forked; the monitor closes
# them on EXIT so a reader sees EOF.
mkfifo "$work/decide" "$work/tick" "$work/cmdwait"
exec 30<>"$work/decide"
exec 31<>"$work/tick"
exec 32<>"$work/cmdwait"
exec 6<"$work/decide"
exec 7>"$work/decide"
exec 8>"$work/tick"
exec 10>"$work/cmdwait"
# cmdwait's reader opens only for the one line it wants, then closes.
# A tick written in that gap used to get SIGPIPE and vanish, and pace()
# then waited forever for the ack (bash 3.2 under load, CASE hang jump=15).
# This read end is never read, so the byte stays buffered for the command.
exec 11<"$work/cmdwait"
exec 30>&- 31>&- 32>&-
export DUO_LAUNCH_CMDWAIT="$work/cmdwait"
# FD_CLOEXEC is per process. A child perl's fcntl changes only the child's
# copy, and fcntl on a raw integer dies with "Bad file descriptor at -e
# line 1" (Duo job 149924963419). Exec'd children drop the write ends
# themselves in launch_cmd / the copier subshell.
mkfifo "$work/out"
# Background subshell: close the event-pipe write ends, then replace this
# process. The pid does not change across exec, and the command does not
# keep a write end (so the monitor's EXIT is a real EOF).
launch_cmd() {
  close_fds 7 8 10
  exec perl -e 'eval { require POSIX; POSIX::setpgid(0,0); 1 } or setpgrp(0,0) or exit 255; exec @ARGV; exit 127' -- "$@"
}
# The subshell is what blocks in open(fifo). Doing that open in the parent
# (macOS bash 3.2 applies a background redirection before fork) never reaches
# the writer, so the command never acks the fake clock and the step sits
# until its timeout. iOS run 47788972279 job 146529119829: healthy was still
# alive when a 15s alarm killed it.
(
  # This subshell must not keep the event-pipe write ends.
  # Open the log fifo here, before any perl. The command's open-for-write
  # blocks until this read end exists. A cold perl in between made the
  # first CASE wait out that startup (iOS 49171603902, stuck-reap-hold
  # 78s; integration healthy 55s and ps-ack-late 53s).
  close_fds 7 8 10
  exec 21<"$work/out"
  exec 22>>"$wlog"
  while IFS= read -r line || [[ -n ${line:-} ]]; do
    printf '%s\n' "$line" >&22
    printf '%s\n' "$line"
  done <&21
  exec 21<&-
  exec 22>&-
  e=${DUO_LAUNCH_COPIER_EXIT:-}
  case $e in
    ''|*[!0-9]*) exit 0 ;;
  esac
  if (( e > 255 )); then
    exit 0
  fi
  exit "$e"
) &
log_pid=$!
# cmd_pid is the command itself: perl setpgid/setpgrp then exec, so the
# pid does not change and the new group id is that pid. Do not try to
# restore SIGPIPE here: a shell that inherited SIG_IGN cannot un-ignore it.
launch_cmd "$@" > "$work/out" 2>&1 &
cmd_pid=$!

# Defined before the monitor is forked. A function defined later is not in
# that subshell, and the monitor is the production ps poll.
mono_now() {
  perl -e '
    my $hires = eval { require Time::HiRes; 1 };
    my $now = sub {
      return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC) if $hires;
      return time();
    };
    print $now->();
  '
}

# 0 when the same clock is at least $2 seconds after $1. One perl.
mono_deadline() {
  perl -e '
    my $hires = eval { require Time::HiRes; 1 };
    my $now = sub {
      return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC) if $hires;
      return time();
    };
    exit((($now->() - $ARGV[0]) >= $ARGV[1]) ? 0 : 1);
  ' "$1" "$2"
}

# One byte on the decide fifo. The parent blocks on that fifo instead of
# polling. Defined before the monitor is forked.
decide() { echo x >&7 2>/dev/null || true; }
# One byte per fake tick: copier killer reads tick, the command reads cmdwait.
note_tick() {
  # Tick has no reader until the copier killer opens it. A write with no
  # reader raises SIGPIPE, which would kill this shell (the monitor died
  # on the first pace). Ignore it only for these two writes.
  trap '' PIPE
  echo x >&8 2>/dev/null || true
  echo x >&10 2>/dev/null || true
  trap - PIPE
}
monitor &
monitor_pid=$!
# The monitor inherited the write ends. Drop this shell's copies so the
# monitor's EXIT is what delivers EOF.
close_fds 7 8 10

# Test hook only: kill the log copier after N seconds (unset in production).
# The fake clock waits until the monitor has advanced N ticks, not wall time.
if [[ -n ${DUO_LAUNCH_KILL_COPIER_SECONDS:-} && ${DUO_LAUNCH_KILL_COPIER_SECONDS} != 0 ]]; then
  (
    if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
      start=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
      case $start in
        ''|*[!0-9]*) start=0 ;;
      esac
      need=$DUO_LAUNCH_KILL_COPIER_SECONDS
      case $need in
        ''|*[!0-9]*) need=1 ;;
      esac
      # Block on the tick fifo. Each pace() writes one byte after it
      # advances the clock. No wall cap and no spin cap.
      close_fds 7 8 10
      exec 9<"$work/tick"
      while true; do
        cur=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || echo "$start")
        case $cur in
          ''|*[!0-9]*) cur=$start ;;
        esac
        if (( cur - start >= need )); then
          break
        fi
        if ! read -r _ <&9; then
          break
        fi
      done
      exec 9<&-
      echo "ui-launch-watchdog: copier kill after $((cur - start)) fake ticks" >&2
    else
      sleep "$DUO_LAUNCH_KILL_COPIER_SECONDS"
    fi
    : > "$work/copier_killed"
    # Test hook: the file exists before the signal, and a writer stays
    # open so the copier does not see EOF. reap must not wait on that
    # still-live pid (bash 3.2 wait blocks). Cleanup kills this sleeper.
    if [[ -n ${DUO_LAUNCH_COPIER_KILL_DELAY:-} ]]; then
      # fd 3 is the decide fifo. Hold the log fifo on fd 8.
      exec 8>"$work/out" || true
      sleep "$DUO_LAUNCH_COPIER_KILL_DELAY"
      exec 8>&-
    fi
    kill -KILL "$log_pid" 2>/dev/null
    # Wake the parent. With the macOS zombie lie, the monitor's kill -0
    # still looks live, so it never writes the decide fifo itself.
    echo x > "$work/decide" 2>/dev/null || true
  ) &
  copier_killer_pid=$!
fi

# Test hook only (DUO_LAUNCH_GRACE_SKIP_FILE): do not reap until the monitor
# has recorded the fail-fast skip (command already exited at grace). A
# sleep race (parent reaps before grace) would miss that path.
if [[ -n ${DUO_LAUNCH_GRACE_SKIP_FILE:-} ]]; then
  # Block until the monitor records the skip and writes the decide fifo.
  # The step's own cap is the only wall bound.
  while [[ ! -e $DUO_LAUNCH_GRACE_SKIP_FILE ]]; do
    read -r _ <&6 || break
  done
fi
# Reap the command. If the copier is gone, stop the group even when the
# leader has already died (the loop never runs in that case). A natural
# EOF is not a lost log; the killed-copier hook is. If the leader is gone
# and the copier is still blocked, group members are holding the fifo.
# macOS kill -0 stays true on an unreaped zombie, and the monitor only
# polls every POLL seconds (iOS run 48417781804: the 4s copier kill was
# not seen, the monitor TERMed the live command at 12s, exit 143). A
# child perl cannot waitpid our copier. When the jobs table says it has
# exited, or the test hook has signalled it, wait returns at once and
# reaps it, so the parent loop and the monitor's kill -0 both see the
# death. A live copier is not waited. Bash 3.2 has no wait -n.
copier_reaped=0
copier_wait_status=
copier_ps_done=0
# Kill a signalled copier and wait it. A zombie wait returns at once. A
# reader that outlived the subshell is killed first so wait cannot sit
# out the command (bash 3.2, iOS run 48500722007).
reap_copier_now() {
  pkill -KILL -P "$log_pid" 2>/dev/null || true
  kill -KILL "$log_pid" 2>/dev/null || true
  wait "$log_pid" 2>/dev/null
  copier_wait_status=$?
  copier_reaped=1
}
reap_copier_if_dead() {
  [[ -n ${log_pid:-} && $copier_reaped -eq 0 ]] || return 0
  # Already gone. Do not wait: a recycled pid that is our child would block,
  # and a pid that is not our child is not this copier.
  if ! kill -0 "$log_pid" 2>/dev/null; then
    copier_reaped=1
    return 0
  fi
  local line
  line=$(jobs -l 2>/dev/null | awk -v p="$log_pid" '{ for (i = 1; i <= NF; i++) if ($i == p) { print; exit } }')
  case $line in
    *Running*|*Suspended*)
      # Still alive, even if the kill hook's file already exists (the file
      # is written before the signal). wait would block (bash 3.2, iOS run
      # 48432768393) only if we waited a live reader. The hook asked for
      # death: kill and wait. One state ps used to run first and, when it
      # raced the signal and still saw a live state, set copier_ps_done and
      # never looked again. kill -0 stays true for that unreaped zombie, so
      # the reap loop counted sleeps instead of breaking (iOS run
      # 48704347286, job 149712548479: copier Killed: 9, then the step
      # timeout inside CASE copier-exit-0, no FAIL line).
      if [[ -e ${work:-/nonexistent}/copier_killed ]]; then
        reap_copier_now
        return 0
      fi
      return 0
      ;;
    *Done*|*Exit*|*Killed*|*Terminated*)
      # Exited, including a macOS zombie that still answers kill -0. A
      # reader child can outlive the subshell; bash 3.2 wait then sits
      # until that reader exits (the command's sleep). Kill those first
      # when the hook already asked for death.
      if [[ -e ${work:-/nonexistent}/copier_killed ]]; then
        reap_copier_now
        return 0
      fi
      wait "$log_pid" 2>/dev/null
      copier_wait_status=$?
      copier_reaped=1
      return 0
      ;;
  esac
  # No jobs row. The kill hook's file means this pid was signalled. kill -0
  # staying true is a zombie whose row bash already dropped, not a live
  # reader (iOS run 48500722007). One missed state ps used to give up here.
  [[ -e ${work:-/nonexistent}/copier_killed ]] || return 0
  reap_copier_now
}

reap_deadline=0
# Fail-fast is already recorded. Signal the leader's group and leave.
# The group id is the leader pid (setpgid). No ps. An unreaped leader
# still holds the log fifo, so the copier stays up, and macOS kill -0
# stays true (iOS run 48743483872, job 149842882726).
stop_failfast_leader() {
  local self_pgid
  self_pgid=$(perl -e 'print getpgrp')
  if [[ -n ${cmd_pid:-} && $cmd_pid != "$self_pgid" && $cmd_pid != 0 ]]; then
    signal_checked TERM pgid "$cmd_pid" || true
    if pid_above_one "$cmd_pid" && kill -0 -- "-$cmd_pid" 2>/dev/null; then
      signal_checked KILL pgid "$cmd_pid" || true
    fi
  fi
}
# Test hook. A recovery starts a new leader. The ps timeout memo is for
# the pid that timed out; the parent records the new pid here.
maybe_relaunch() {
  if [[ -n ${DUO_LAUNCH_RELAUNCH_CMD:-} && -f ${work}/ps_timed_out && ! -s ${work}/relaunched_pid ]]; then
    echo "$cmd_pid" > "$work/relaunch_old"
    launch_cmd "$DUO_LAUNCH_RELAUNCH_CMD" >/dev/null 2>&1 &
    echo $! > "$work/relaunched_pid"
    cmd_pid=$(tr -dc '0-9' < "$work/relaunched_pid")
    unset cmd_ps_retry_at cmd_ps_retry_for cmd_ps_retry_clock
    # Test hook only. The old leader is done once the new one is started.
    # It used to be killed only at the very end, and only on the branch
    # that waits for the copier. If the copier had already been reaped
    # (copier_wait_status set), that branch was skipped and the old leader
    # kept running its 30s sleep (Duo job 156513039426: CASE
    # ps-relaunch-backoff 68.040s, exit 0, "the old leader was not
    # killed"). Kill it and its group here, while its pid is still ours
    # and cannot have been reused. Production never sets the hook.
    old=$(tr -dc '0-9' < "$work/relaunch_old")
    if pid_above_one "$old" && [[ $old != "$cmd_pid" ]]; then
      kill -KILL -- "-$old" 2>/dev/null || true
      kill -KILL "$old" 2>/dev/null || true
    fi
  fi
}
# 0 when this pass should leave the loop. REAP_HOLD suppresses copier
# death and the jobs table. Fail-fast is never suppressed.
reap_should_leave() {
  maybe_relaunch
  if [[ -e $work/failfast ]]; then
    stop_failfast_leader
    return 0
  fi
  if [[ -n ${DUO_LAUNCH_REAP_HOLD:-} ]]; then
    return 1
  fi
  reap_copier_if_dead
  if [[ -n $log_pid ]] && { [[ $copier_reaped -eq 1 ]] || ! kill -0 "$log_pid" 2>/dev/null; }; then
    return 0
  fi
  if fake_cmd_gone; then
    return 0
  fi
  return 1
}
if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
  # Block on $work/decide. The monitor writes a byte when it decides
  # (fail-fast, copier gone, command gone). REAP_HOLD still ignores death,
  # so stuck-reap-hold wakes only on that byte. No sleep and no
  # mono_deadline (job 149870025949: 1200 spins were 64s before the file
  # was noticed).
  while true; do
    if reap_should_leave; then
      break
    fi
    read -r _ <&6 || true
  done
else
  # Real clock. The 2s deadline runs only when the jobs table already
  # says the leader is gone and REAP_HOLD suppressed that break.
  reap_start=$(mono_now)
  while true; do
    if reap_should_leave; then
      break
    fi
    if [[ -n ${DUO_LAUNCH_REAP_HOLD:-} ]] && fake_cmd_gone && mono_deadline "$reap_start" 2; then
      echo "ui-launch-watchdog: zombie reap loop hit the 2s monotonic deadline; continuing" >&2
      reap_deadline=1
      break
    fi
    sleep 0.05
  done
fi
if [[ $reap_deadline -eq 1 ]]; then
  # The 2s bound has passed. A state or pgid ps here is another 2s cap,
  # and the monitor treats a capped ps as alive so it calls state ps
  # again every poll. That ran through the harness alarm on the Duo
  # (iOS run 48457791071, job 148850286354, CASE reap-deadline-slow-ps,
  # 17s, exit 142). SIGKILL skips the monitor's TERM trap, which would
  # itself call stop_command_tree and pay the pgid ps. The leader's group
  # id is its pid (setpgid). No ps lookup.
  if [[ -n ${monitor_pid:-} ]]; then
    kill -KILL "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true
    monitor_pid=
  fi
  self_pgid=$(perl -e 'print getpgrp')
  if [[ -n ${cmd_pid:-} && $cmd_pid != "$self_pgid" && $cmd_pid != 0 ]]; then
    signal_checked TERM pgid "$cmd_pid" || true
    if pid_above_one "$cmd_pid" && kill -0 -- "-$cmd_pid" 2>/dev/null; then
      wait_kill
      signal_checked KILL pgid "$cmd_pid" || true
    fi
  fi
elif [[ -n $log_pid ]] && ! kill -0 "$log_pid" 2>/dev/null; then
  # Same zombie rule as the monitor. The parent could use the jobs table
  # here; cmd_alive_real (ps state Z) matches the monitor, which cannot.
  if [[ -e $work/copier_killed ]] || copier_peer_alive; then
    stop_lost_logger
  else
    stop_command_tree
  fi
elif ! cmd_alive; then
  stop_command_tree
fi
wait "$cmd_pid" 2>/dev/null
status=$?
# The INT/TERM trap signals cmd_pid. After this wait the pid is no longer
# our child and the kernel may reuse it. Clearing it keeps a late signal
# from reaching whatever now owns that number.
cmd_pid=
if [[ -n ${DUO_LAUNCH_AFTER_WAIT_PID:-} ]] && fake_clock_hook DUO_LAUNCH_AFTER_WAIT_PID; then
  printf '%s' "$cmd_pid" > "$DUO_LAUNCH_AFTER_WAIT_PID"
fi
# Reap the log copier so stdout and wlog are complete before we decide the
# status and the EXIT trap removes the temp dir.
log_status=0
# Test hook only. The delayed killer holds the fifo open, so the copier
# stays alive after the command has exited. Drop that holder before wait,
# or this wait is the same block as a live reap (the hook's whole sleep).
if [[ -n ${DUO_LAUNCH_COPIER_KILL_DELAY:-} && -n ${copier_killer_pid:-} ]]; then
  # The sleeper is a child of the hook. Killing only the subshell leaves
  # that child holding the fifo, and wait on the copier then sits out the delay.
  pkill -KILL -P "$copier_killer_pid" 2>/dev/null || true
  kill -KILL "$copier_killer_pid" 2>/dev/null || true
  wait "$copier_killer_pid" 2>/dev/null || true
  copier_killer_pid=
  if [[ $copier_reaped -eq 0 && -n $log_pid ]]; then
    pkill -KILL -P "$log_pid" 2>/dev/null || true
    kill -KILL "$log_pid" 2>/dev/null || true
  fi
fi
# Backstop: kill an old leader the relaunch or swap hook left behind,
# also when the copier was already reaped (that branch skips the kill below).
if [[ -s ${work:-/nonexistent}/relaunch_old ]]; then
  kill -KILL "$(tr -dc '0-9' < "$work/relaunch_old")" 2>/dev/null || true
fi
if [[ -s ${work:-/nonexistent}/swap_old ]]; then
  kill -KILL "$(tr -dc '0-9' < "$work/swap_old")" 2>/dev/null || true
fi
if [[ -n ${copier_wait_status:-} ]]; then
  log_status=$copier_wait_status
  log_pid=
elif [[ -n $log_pid ]]; then
  # The relaunch hook leaves the old leader holding the log fifo. Waiting
  # out that holder is not the death check. Kill it, then the copier.
  if [[ -s ${work}/relaunch_old || -s ${work}/swap_old ]]; then
    if [[ -s ${work}/relaunch_old ]]; then
      kill -KILL "$(tr -dc '0-9' < "$work/relaunch_old")" 2>/dev/null || true
    fi
    if [[ -s ${work}/swap_old ]]; then
      kill -KILL "$(tr -dc '0-9' < "$work/swap_old")" 2>/dev/null || true
    fi
    kill -KILL "$log_pid" 2>/dev/null || true
  fi
  wait "$log_pid" 2>/dev/null
  log_status=$?
  log_pid=
fi
# Fail-fast must not hide a command that already finished on its own.
# Recovery unblocks launch() and xcodebuild exits 65; a grace-timer race
# that only writes the failfast marker after that exit must not turn 65
# into 124 (run 47568851818, job 145826810865; runs 47621115808 and
# 47621141037). A signal death (> 128) means we stopped it. Exit 0 after
# fail-fast is the same stop: the command trapped TERM and exited 0, which
# must not go green. A real 65 or any other nonzero status is kept.
# failfast alone covers the parent leaving the reap loop before the
# monitor has written failfast_stopped. A real 65 is not > 128 and is kept.
if [[ -e "$work/failfast_stopped" || -e "$work/failfast" ]] && (( status > 128 || status == 0 )); then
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
