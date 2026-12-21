#!/usr/bin/env bash
# Tests for ui-launch-watchdog.sh with a fake xcodebuild and a fake simctl (no simulator).
# The step lines are copied from the Duo UI counted run of #551, run 47362972559, job
# 145145237779 (ArrangementPaneTests.testAccessibilitySizeAtTheDuoIsNotTheArrangement: Launch at
# t=0.19s, then 188 s with no further step line).
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
WATCHDOG="$SCRIPT_DIR/ui-launch-watchdog.sh"
RETRY="$SCRIPT_DIR/ui-launch-timeout-retry.sh"
TEST_ID='AeroDJUITests/ArrangementPaneTests/testAccessibilitySizeAtTheDuoIsNotTheArrangement'

fail() {
  echo "FAIL: $*" >&2
  dump_captured() {
    local name=$1 data=$2
    [[ -n $data ]] || return 0
    echo "---- $name (last 80 lines) ----" >&2
    printf '%s\n' "$data" | tail -n 80 >&2
    echo "---- end $name ----" >&2
  }
  dump_captured out "${out:-}"
  dump_captured e2e "${e2e:-}"
  dump_captured e2e2 "${e2e2:-}"
  dump_captured k0 "${k0:-}"
  dump_captured lost "${lost:-}"
  dump_captured cop0 "${cop0:-}"
  dump_captured inf "${inf:-}"
  dump_captured c65 "${c65:-}"
  dump_captured psz "${psz:-}"
  dump_captured phb "${phb:-}"
  dump_captured prb "${prb:-}"
  dump_captured gccop "${gccop:-}"
  dump_captured gcff "${gcff:-}"
  dump_captured nest "${nest:-}"
  exit 1
}

tmp=$(mktemp -d)
cat > "$tmp/force-sleep-cmd.sh" << EOF
#!/usr/bin/env bash
# Records its pid so the EXIT traps can kill it if the test dies mid-case,
# then becomes sleep 300 (same pid, still the group leader).
echo \$$ >> "$tmp/force-sleep.pids"
exec sleep 300
EOF
chmod +x "$tmp/force-sleep-cmd.sh"
kill_sleep_300() {
  local f p
  for f in "$tmp/ps-alive.pid" "$tmp/force-sleep.pids"; do
    [[ -s $f ]] || continue
    while read -r p; do
      p=$(printf '%s' "$p" | tr -dc '0-9')
      [[ -n $p ]] || continue
      # Only if that pid is still the fake sleep 300, never a reused pid.
      case $(ps -o args= -p "$p" 2>/dev/null) in
        *'sleep 300'*) kill -KILL "$p" 2>/dev/null || true ;;
      esac
    done < "$f"
  done
}
trap 'if [[ -n ${sleep_pidfile:-} && -s ${sleep_pidfile:-} ]]; then kill -KILL "$(tr -d " \n" < "$sleep_pidfile")" 2>/dev/null || true; fi; kill_sleep_300; rm -rf "$tmp"' EXIT

# Fast variables: production defaults stay 120 / 30 / 1 / 2 / 20 / 60 / 3.
# Time comes from DUO_LAUNCH_FAKE_CLOCK, not date +%s. Each poll adds 1,
# so HANG 2 is two ticks and GRACE 3 is three ticks, with no wall-clock
# rounding. A stall is DUO_LAUNCH_CLOCK_JUMP_SECONDS added once to that file.
# The command acks each tick (DUO_LAUNCH_FAKE_CLOCK_ACK) before the watchdog
# takes the next one, so a slow runner cannot expire grace early or late.
export DUO_LAUNCH_HANG_SECONDS=2
export DUO_LAUNCH_KILL_GRACE_SECONDS=3
export DUO_LAUNCH_MAX_RECOVERIES=1
export DUO_LAUNCH_POLL_SECONDS=0.1
echo 1000000 > "$tmp/clock"
echo 1000000 > "$tmp/clock.ack"
export DUO_LAUNCH_FAKE_CLOCK="$tmp/clock"
export DUO_LAUNCH_FAKE_CLOCK_ACK="$tmp/clock.ack"
# DIAG stays 20 and SIMCTL_BOUND stays 60, the production defaults (#759).
# A 1s SIGALRM around simctl spawn dropped the launchctl line (iOS run
# 47663868550, Duo UI job 146127380177). The same 1s bound on terminate
# kills the fake during a 1.2s stall, before KILLED, so the launch stays
# on Launch and fail-fast returns 124 instead of 65. The fake clock does
# not take perl's alarm; every simctl run below keeps that clock set so
# the alarm cannot arm. The value passed in is still the production cap.
export DUO_LAUNCH_DIAG_SECONDS=20
export DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60
export DUO_LAUNCH_KILL_WAIT_SECONDS=0
# Test-only. Production and ios.yml leave this unset, so bounded() does
# not wait on a fifo real simctl never writes.
export DUO_LAUNCH_SIMCTL_READY_HOOK=1
# Default: the override points at the same fake the PATH wrappers exec.
# DUO_LAUNCH_TEST_PATH_FAKE_ONLY=1 leaves the override unset so the watchdog
# uses its default "xcrun simctl" and only the PATH wrappers apply.
if [[ ${DUO_LAUNCH_TEST_PATH_FAKE_ONLY:-} == 1 ]]; then
  unset DUO_LAUNCH_SIMCTL
else
  export DUO_LAUNCH_SIMCTL="$tmp/fake-simctl"
fi
# If the watchdog falls back to default "xcrun simctl" (an env override missed
# under bash 3.2), still use the fake. The wrappers exec the fake by absolute
# path so they work even when DUO_LAUNCH_SIMCTL is unset. A real xcrun after
# booting the Duo can sit for a minute (hosted job 145891123031: recovered
# hang 124 after ~79 s of the test, consistent with the 60 s simctl bound)
# and never write KILLED, so fail-fast returns 124 instead of 65.
mkdir -p "$tmp/bin"
# Watchdog simctl subcommands: spawn <udid> launchctl list, terminate, shutdown.
# The PATH xcrun/simctl wrappers must handle all of them the same way as the
# DUO_LAUNCH_SIMCTL override (hosted job 145898104199: no launchctl diag line
# when the wrapper did not emit the spawn list).
cat > "$tmp/bin/xcrun" << EOF2
#!/usr/bin/env bash
if [[ \$1 == simctl ]]; then
  shift
  exec "$tmp/fake-simctl" "\$@"
fi
echo "ui-launch-watchdog-test: unexpected xcrun \$*" >&2
exit 1
EOF2
cat > "$tmp/bin/simctl" << EOF2
#!/usr/bin/env bash
exec "$tmp/fake-simctl" "\$@"
EOF2
chmod +x "$tmp/bin/xcrun" "$tmp/bin/simctl"
# ps -ax from stop_command_tree must not be unbounded. A wrapper that
# sleeps on -ax stands in for a wedged macOS ps (job 146812023333).
real_ps=$(command -v ps)
cat > "$tmp/bin/ps" << EOF
#!/usr/bin/env bash
# Count every ps the watchdog starts. A bogus signal target must not
# get here: the skip line is the pass, and a wedged ps plus a deferred
# SIGALRM used to drop that line (iOS run 48730160468, job 149798110232).
if [[ -n \${DUO_LAUNCH_PS_LOG:-} ]]; then
  echo x >> "\$DUO_LAUNCH_PS_LOG"
fi
# Blocks the helper in waitpid. The shell must still return at 2s.
# CASE ps-cap-seconds holds it longer (see there); ps-helper-block keeps 8s.
if [[ -n \${DUO_LAUNCH_PS_HELPER_BLOCK:-} ]]; then
  sleep "\${DUO_LAUNCH_PS_HELPER_BLOCK_SECONDS:-8}"
fi
if [[ -n \${DUO_LAUNCH_PS_SLOW:-} ]]; then
  sleep 2.2
fi
if [[ -n \${DUO_LAUNCH_PS_BLOCK:-} ]] && [[ \$* == *ax* ]]; then
  sleep 120
fi
# -o state= is cmd_alive / cmd_alive_real. Sleeping stands in for a wedged
# ps: ps_bounded kills it (rc 142, >128). -ax scans are group_has_live, not
# this check, so they are not also held for 2s.
# Every state= ps that starts within 3s of the first blocks until
# ps_bounded kills it. A concurrent caller must not answer Z during that
# block: the timeout would not be remembered yet, and death would look
# instant. After the window the leader is a zombie.
if [[ -n \${DUO_LAUNCH_PS_ZOMBIE_AFTER:-} ]] && [[ \$* == *state* && \$* != *ax* ]]; then
  now=\$(date +%s)
  if [[ ! -s \${DUO_LAUNCH_PS_ZOMBIE_AFTER} ]]; then
    printf '%s\n' "\$now" > "\$DUO_LAUNCH_PS_ZOMBIE_AFTER" 2>/dev/null || true
  fi
  start=\$(tr -dc '0-9' < "\$DUO_LAUNCH_PS_ZOMBIE_AFTER")
  if [[ -z \$start ]]; then
    start=\$now
  fi
  # B is a blocked call, Z is the death. The test bounds this log, not
  # wall time (job 149197994868: exit 0 at 9s).
  if (( now - start < 3 )); then
    printf 'B\n' >> "\${DUO_LAUNCH_PS_ZOMBIE_AFTER}.log"
    sleep 120
  fi
  printf 'Z\n' >> "\${DUO_LAUNCH_PS_ZOMBIE_AFTER}.log"
  echo Z
  exit 0
fi
# First state ps blocks. After a relaunch, state ps of that new pid is Z
# and every other state ps still blocks. A backoff kept from the old pid
# never asks.
# Same shape as the relaunch hook, but the pid file is the swap hook's.
if [[ -n \${DUO_LAUNCH_PS_SWAP_Z:-} ]] && [[ \$* == *state* && \$* != *ax* ]]; then
  target=
  for a in "\$@"; do target=\$a; done
  want=
  if [[ -n \${DUO_LAUNCH_SWAP_PID_FILE:-} && -s \${DUO_LAUNCH_SWAP_PID_FILE} ]]; then
    want=\$(tr -dc '0-9' < "\$DUO_LAUNCH_SWAP_PID_FILE")
  fi
  if [[ -n \$want && \$target == "\$want" ]]; then
    echo Z
    exit 0
  fi
  sleep 120
fi
if [[ -n \${DUO_LAUNCH_PS_RELAUNCH_Z:-} ]] && [[ \$* == *state* && \$* != *ax* ]]; then
  target=
  for a in "\$@"; do target=\$a; done
  want=
  if [[ -n \${DUO_LAUNCH_RELAUNCH_PID_FILE:-} && -s \${DUO_LAUNCH_RELAUNCH_PID_FILE} ]]; then
    want=\$(tr -dc '0-9' < "\$DUO_LAUNCH_RELAUNCH_PID_FILE")
  fi
  if [[ -n \$want && \$target == "\$want" ]]; then
    echo Z
    exit 0
  fi
  sleep 120
fi
if [[ -n \${DUO_LAUNCH_PS_STATE_BLOCK:-} ]] && [[ \$* == *state* && \$* != *ax* ]]; then
  if [[ -n \${DUO_LAUNCH_PS_STATE_BLOCK_LOG:-} ]]; then
    printf 'B\n' >> "\${DUO_LAUNCH_PS_STATE_BLOCK_LOG}"
  fi
  sleep 120
fi
if [[ -n \${DUO_LAUNCH_PS_ZOMBIE:-} ]] && [[ \$* == *state* ]]; then
  echo Z
  exit 0
fi
# A wedged macOS ps that survives SIGKILL keeps the command-substitution
# pipe open, so the shell waits for that grandchild instead of the 2s cap
# (iOS run 48477214119, CASE force-pgid-no-clock, 115s, exit 142).
if [[ -n \${DUO_LAUNCH_PS_ORPHAN:-} ]]; then
  sleep 30 >&1 &
  exit 0
fi
# A ps hook owns this process. Do not exec the real binary: hosted ps
# made ps-state-block-real 49s and ps-state-block-alive miss its alarm
# (iOS run 48539309923, job 149127185715). setpgid(0,0) means the group
# id is the pid, which is the last argument of -o pgid= -p PID.
if [[ -n \${DUO_LAUNCH_PS_BLOCK:-} || -n \${DUO_LAUNCH_PS_SLOW:-} || -n \${DUO_LAUNCH_PS_STATE_BLOCK:-} || -n \${DUO_LAUNCH_PS_ZOMBIE:-} || -n \${DUO_LAUNCH_PS_ZOMBIE_AFTER:-} || -n \${DUO_LAUNCH_PS_ORPHAN:-} || -n \${DUO_LAUNCH_PS_HELPER_BLOCK:-} || -n \${DUO_LAUNCH_PS_RELAUNCH_Z:-} || -n \${DUO_LAUNCH_PS_SWAP_Z:-} ]]; then
  if [[ \$* == *pgid* ]]; then
    last=
    for a in "\$@"; do last=\$a; done
    printf '%s\n' "\$last"
  fi
  exit 0
fi
exec $real_ps "\$@"
EOF
chmod +x "$tmp/bin/ps"
# One process. A signal before the sleep ends does not create the mark,
# so a kill proof does not depend on how slow the host is.
cat > "$tmp/mark-after-sleep" << 'EOF'
#!/usr/bin/env perl
my $sec = shift;
my $mark = shift;
exit 64 unless defined $sec && defined $mark && $sec =~ /^\d+$/;
if (defined $ENV{DUO_LAUNCH_SLEEPER_PID} && length $ENV{DUO_LAUNCH_SLEEPER_PID}) {
  open(my $p, ">", $ENV{DUO_LAUNCH_SLEEPER_PID}) or exit 0;
  print $p $$;
  close $p;
}
my $hires = eval { require Time::HiRes; 1 };
my $now = sub { return Time::HiRes::time() if $hires; return time(); };
my $end = $now->() + $sec;
while ($now->() < $end) {
  my $left = $end - $now->();
  last if $left <= 0;
  select(undef, undef, undef, $left > 0.2 ? 0.2 : $left);
}
exit 0 if $now->() < $end;
open(my $f, ">", $mark) or exit 0;
print $f "slept\n";
close $f;
EOF
chmod +x "$tmp/mark-after-sleep"
# Leader exits at once. The mark process stays in its group. The deadline's
# group kill has to reach it; if the sleep finishes, the mark file exists.
cat > "$tmp/reap-exit-leave-sleeper.sh" << EOF
#!/usr/bin/env bash
"$tmp/mark-after-sleep" "\${DUO_LAUNCH_SLEEPER_SECONDS:-30}" "\$DUO_LAUNCH_SLEEPER_MARK" >/dev/null 2>&1 &
kid=\$!
echo "\$kid" > "\$DUO_LAUNCH_SLEEPER_PID"
i=0
while ! kill -0 "\$kid" 2>/dev/null && [[ \$i -lt 40 ]]; do
  i=\$((i + 1))
  sleep 0.05
done
exit 0
EOF
chmod +x "$tmp/reap-exit-leave-sleeper.sh"
# Empty or Z or gone is dead. R/S/D/T means the sleep is still in progress.
assert_sleeper_dead() {
  local pidfile=$1 what=$2 pid st
  [[ -s $pidfile ]] || fail "$what did not record its sleeper"
  pid=$(tr -dc '0-9' < "$pidfile")
  st=$(ps -o state= -p "$pid" 2>/dev/null || true)
  st=${st//[[:space:]]/}
  case $st in
    R*|S*|D*|T*) fail "$what left the sleeper running (state $st)" ;;
  esac
}
export PATH="$tmp/bin:$PATH"
# Cap on fake-clock ticks a command will ack while staying in Launch.
# Fail-fast is a handful of ticks; this only stops a leaked child.
FAKE_WAIT=$((DUO_LAUNCH_HANG_SECONDS + DUO_LAUNCH_KILL_GRACE_SECONDS + 20))
export FAKE_WAIT

cat > "$tmp/fake-simctl" << 'EOF2'
#!/usr/bin/env bash
# One second on the injected clock. No-op when the file is absent.
clock_add_one() {
  local cur
  [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} && -f $DUO_LAUNCH_FAKE_CLOCK ]] || return 1
  cur=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || echo 0)
  cur=${cur//[[:space:]]/}
  case $cur in ''|*[!0-9]*) cur=0 ;; esac
  echo $((cur + 1)) > "$DUO_LAUNCH_FAKE_CLOCK"
}
# FAKE_SIMCTL_DELAY is the 1.2s stall repro. The clock is whole seconds, so
# 1.2 is 2 ticks: still longer than the old 1s alarm and under the 20s/60s
# caps. Each tick yields once so a bound of 1 kills this process before
# KILLED is written. Unset, there is no delay.
if [[ -n ${FAKE_SIMCTL_DELAY:-} && ${FAKE_SIMCTL_DELAY} != 0 ]]; then
  if [[ -z ${DUO_LAUNCH_FAKE_CLOCK:-} || ! -f ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
    sleep "$FAKE_SIMCTL_DELAY"
  else
    ticks=$FAKE_SIMCTL_DELAY
    case $ticks in
      *.0*) ticks=${ticks%%.*} ;;
      *.*) ticks=$(( ${ticks%%.*} + 1 )) ;;
    esac
    case $ticks in ''|*[!0-9]*|0) ticks=2 ;; esac
    i=0
    while (( i < ticks )); do
      clock_add_one || break
      i=$((i + 1))
      sleep 0.01
    done
  fi
fi
# Handles every simctl subcommand the watchdog invokes:
#   spawn <udid> launchctl list  — launchctl diag line
#   terminate <udid> <bundle>    — recovery (writes KILLED)
#   shutdown <udid>              — fail-fast (no-op here)
echo "$*" >> "$SIM_CALLS"
# A real sleep, not a clock tick. bounded()'s fake-clock loop counts
# yields; this holds the child in Running so those yields actually run.
# Signal after the simctl line is on disk and before the long sleep.
# bounded() blocks on that fifo and only then may kill (CASE stuck,
# iOS 49171603902: shutdown was SIGKILLed before this echo).
simctl_ready() {
  if [[ -n ${DUO_LAUNCH_SIMCTL_READY:-} ]]; then
    printf 'x\n' > "$DUO_LAUNCH_SIMCTL_READY"
    # The inherited ready-fifo write end. Close it once the byte is queued
    # so this simctl run does not keep a writer open (Fry 600f30b8).
    exec 14>&-
  fi
}
if [[ -n ${FAKE_SIMCTL_SLEEP:-} && ${FAKE_SIMCTL_SLEEP} != 0 ]]; then
  if [[ -n ${DUO_LAUNCH_SIMCTL_SLEEP_PID:-} ]]; then
    echo $$ > "$DUO_LAUNCH_SIMCTL_SLEEP_PID"
  fi
  simctl_ready
  sleep "$FAKE_SIMCTL_SLEEP"
  if [[ -n ${DUO_LAUNCH_SIMCTL_SLEEP_MARK:-} ]]; then
    echo slept > "$DUO_LAUNCH_SIMCTL_SLEEP_MARK"
  fi
else
  simctl_ready
fi
case $1 in
  terminate)
    if [[ ${FAKE_UNBLOCK:-1} == 1 ]]; then : > "$KILLED"; fi
    # Optional: do not return until the command has recorded the post-kill
    # step, so a grace check cannot run before that line exists.
    if [[ -n ${FAKE_TERMINATE_HOLD:-} ]]; then
      i=0
      # Same order as the watchdog's fake-clock yield cap. A missing file
      # must not sit here for the rest of the 5 minute step.
      while [[ ! -e $FAKE_TERMINATE_HOLD && $i -lt 200 ]]; do
        sleep 0.01
        i=$((i + 1))
      done
    fi
    ;;
  spawn)
    # Same line whether called as fake-simctl or `xcrun simctl spawn … launchctl`.
    # FAKE_SPAWN_DELAY moves the fake clock forward so a too-small diag bound
    # is visible without sleeping.
    if [[ -n ${FAKE_SPAWN_DELAY:-} && ${FAKE_SPAWN_DELAY} != 0 && -n ${DUO_LAUNCH_FAKE_CLOCK:-} ]]; then
      cur=$(cat "$DUO_LAUNCH_FAKE_CLOCK")
      echo $(( cur + FAKE_SPAWN_DELAY )) > "$DUO_LAUNCH_FAKE_CLOCK"
    fi
    echo "UIKitApplication:com.aerodj.app[0x1c2d][rb-legacy]	4321	-"
    ;;
  shutdown) ;;
esac
exit 0
EOF2
chmod +x "$tmp/fake-simctl"

# MODES is a comma list, one entry per xcodebuild run (by line count of $COUNT): healthy, quiet,
# hang (stuck launch; ends with the usual failure once the app is killed), stuck (never recovers).
cat > "$tmp/fake-xcodebuild" << 'EOF2'
#!/usr/bin/env bash
set -u
printf '%s\n' "$@" >> "$CALLS"; echo "--" >> "$CALLS"
echo x >> "$COUNT"
n=$(( $(wc -l < "$COUNT") ))
mode=$(echo "$MODES" | cut -d, -f"$n")
T='AeroDJUITests.ArrangementPaneTests testAccessibilitySizeAtTheDuoIsNotTheArrangement'

# Ack the fake clock so the watchdog can take the next tick. hold_until
# returns when N distinct clock values have been seen and leaves the last
# one unacked, so the caller can print a step line before the watchdog
# reads the log. Nothing here sleeps for a simulated second.
clock_get() { cat "$DUO_LAUNCH_FAKE_CLOCK"; }
# Tell pace() an ack was written. The fifo lives in the watchdog work dir.
notify_ack() {
  [[ -z ${DUO_LAUNCH_ACKED:-} ]] || echo x > "$DUO_LAUNCH_ACKED"
}
# The watchdog closed cmdwait. Stop instead of spinning.
cmd_wait() {
  [[ -n ${DUO_LAUNCH_CMDWAIT:-} ]] || return 1
  read -r _ < "$DUO_LAUNCH_CMDWAIT"
}
ack() {
  # The watchdog is already waiting on this ack (hold_until left the tick
  # unacked so the step line can be printed first). A delay here is the
  # command being slow to finish that print, not a missing command.
  ack_n=$(( ${ack_n:-0} + 1 ))
  if [[ ${FAKE_ACK_DELAY:-0} != 0 && $ack_n -eq 1 ]]; then
    sleep "$FAKE_ACK_DELAY"
  fi
  clock_get > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
  notify_ack
}
hold_until() {
  local n=$1 seen cur count=0
  seen=$(clock_get)
  echo "$seen" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
  notify_ack
  while [[ $count -lt $n ]]; do
    cmd_wait || return 1
    cur=$(clock_get)
    if [[ $cur != "$seen" ]]; then
      seen=$cur
      count=$((count + 1))
      if [[ $count -ge $n ]]; then
        return 0
      fi
      echo "$seen" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
      notify_ack
    fi
  done
}
wait_killed() {
  local cur
  while [[ ! -e $KILLED ]]; do
    cur=$(clock_get)
    echo "$cur" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
    notify_ack
    cmd_wait || return 1
  done
  ack
}
trap 'notify_ack' EXIT

echo "$$" > "$PIDFILE"
echo "Test Suite 'ArrangementPaneTests' started at 2026-12-04 17:30:53.540."
echo "Test Case '-[$T]' started."
echo "    t =     0.04s Start Test at 2026-12-04 17:30:53.578"
echo "    t =     0.17s Set Up"
echo "    t =     0.19s Open com.aerodj.app"
echo "    t =     0.19s     Launch com.aerodj.app"
echo "2026-12-04 17:30:57.889 xcodebuild[11880:39997] [MT] IDELaunchParametersSnapshot: no debugger version"
case $mode in
  healthy)
    hold_until 1 || exit 99
    echo "    t =     1.40s         Setting up automation session"
    echo "    t =     1.60s Tear Down"
    echo "Test Case '-[$T]' passed (1.700 seconds)."
    ack
    exit 0 ;;
  quiet)
    # One tick on Launch (under HANG), then a non-Launch step that stays
    # quiet for longer than HANG. The watchdog must not treat that as a hang.
    hold_until 1 || exit 99
    echo "    t =     1.40s         Setting up automation session"
    ack
    hold_until $(( ${DUO_LAUNCH_HANG_SECONDS:-2} + 1 )) || exit 99
    echo "    t =     4.50s         Wait for com.aerodj.app to idle"
    echo "Test Case '-[$T]' passed (4.700 seconds)."
    ack
    exit 0 ;;
  hang|hangx|hangz)
    wait_killed || exit 99
    # Stay in Launch across the post-kill stall tick and one normal poll,
    # then exit 65. The stall is a clock jump, not a real sleep.
    if [[ -n ${FAKE_AFTER_KILL_SLEEP:-} && ${FAKE_AFTER_KILL_SLEEP} != 0 ]]; then
      hold_until 2 || exit 99
      ack
    fi
    # hangz: exit 65 while last_step is still Launch so the grace skip path
    # can run (a Tear Down line would clear killed_at first).
    if [[ $mode == hangz ]]; then
      exit 65
    fi
    if [[ $mode == hangx ]]; then
      echo "/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:110: error: -[$T] : Application 'com.aerodj.app' is not running (state 1)"
    else
      echo "/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:110: error: -[$T] : Application 'com.aerodj.app' does not have a process ID"
    fi
    echo "    t =     4.00s Tear Down"
    echo "Test Case '-[$T]' failed (4.100 seconds)."
    echo "Test Case '-[AeroDJUITests.ArrangementPaneTests testCompactCaptureDoesNotShowArrangementPanes]' passed (2.000 seconds)."
    echo "Failing tests:"
    echo "	ArrangementPaneTests.testAccessibilitySizeAtTheDuoIsNotTheArrangement()"
    echo "** TEST EXECUTE FAILED **"
    ack
    exit 65 ;;
  term0)
    # Stay in Launch. Catch TERM and exit 0 so a fail-fast kill must not
    # be reported as a green run (status 0 is not > 128).
    trap 'exit 0' TERM
    hold_until "${FAKE_WAIT:-30}" || exit 99
    exit 0 ;;
  postkill)
    # After the kill, leave Launch. A stall must not fail-fast once the
    # step has moved on; the command's own exit is kept.
    wait_killed || exit 99
    echo "    t =     4.00s         Setting up automation session"
    if [[ -n ${FAKE_TERMINATE_HOLD:-} ]]; then
      : > "$FAKE_TERMINATE_HOLD"
    fi
    ack
    if [[ -n ${FAKE_POSTKILL_EXIT_AFTER:-} ]]; then
      hold_until 1 || exit 99
      ack
      exit 0
    fi
    hold_until "${FAKE_WAIT:-30}" || exit 99
    exit 0 ;;
  stuck)
    # Stay in Launch until fail-fast kills us. FAKE_WAIT caps the ticks
    # so a leaked child cannot spin forever.
    hold_until "${FAKE_WAIT:-30}" || exit 99
    exit 0 ;;
esac
EOF2
chmod +x "$tmp/fake-xcodebuild"

# bounded() reaches `perl -e 'alarm ...; exec'` only when the fake clock is
# unset. A simctl run without it would arm a real alarm around the fake.
require_fake_clock() {
  [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} && -f $DUO_LAUNCH_FAKE_CLOCK ]] \
    || fail "fake clock unset; bounded would arm a real alarm around simctl"
}

run_wd() { # run_wd MODES [watchdog args...]; sets out, code; leaves sim calls in $tmp/sim
  local modes=$1; shift
  local label t0
  require_fake_clock
  label=${case_label:-$modes}
  if [[ -z ${case_label:-} && -n ${DUO_LAUNCH_CLOCK_JUMP_SECONDS:-} ]]; then
    label="$modes jump=${DUO_LAUNCH_CLOCK_JUMP_SECONDS}"
  fi
  # stderr, one write, so a later step timeout still shows which case was running.
  printf 'CASE %s\n' "$label" >&2
  t0=$SECONDS
  : > "$tmp/count"; : > "$tmp/calls"; : > "$tmp/sim"; rm -f "$tmp/killed"
  set +e
  # Pass every override and fake path explicitly: env only forwards exported
  # values, and a VAR=value prefix on this function is not reliable on the
  # hosted runner's bash 3.2. Omitting HANG/GRACE/SIMCTL here would fall back
  # to production 120/30 and real xcrun simctl (no KILLED file, fail-fast 124).
  out=$(env PATH="$PATH" MODES="$modes" COUNT="$tmp/count" CALLS="$tmp/calls" PIDFILE="$tmp/pid" SIM_CALLS="$tmp/sim" KILLED="$tmp/killed" FAKE_WAIT="$FAKE_WAIT" \
    DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
    DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
    DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
    DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
    DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
    DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
    DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
    DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
    DUO_LAUNCH_COPIER_EXIT="${DUO_LAUNCH_COPIER_EXIT:-}" \
    DUO_LAUNCH_PS_BLOCK="${DUO_LAUNCH_PS_BLOCK:-}" \
    DUO_LAUNCH_PS_SLOW="${DUO_LAUNCH_PS_SLOW:-}" \
    DUO_LAUNCH_PS_STATE_BLOCK="${DUO_LAUNCH_PS_STATE_BLOCK:-}" \
    DUO_LAUNCH_PS_ZOMBIE="${DUO_LAUNCH_PS_ZOMBIE:-}" \
    DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
    DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
    FAKE_AFTER_KILL_SLEEP="${FAKE_AFTER_KILL_SLEEP:-}" \
    FAKE_POSTKILL_EXIT_AFTER="${FAKE_POSTKILL_EXIT_AFTER:-}" \
    FAKE_SPAWN_DELAY="${FAKE_SPAWN_DELAY:-}" \
    FAKE_TERMINATE_HOLD="${FAKE_TERMINATE_HOLD:-}" \
    FAKE_SIMCTL_DELAY="${FAKE_SIMCTL_DELAY:-}" \
    FAKE_SIMCTL_SLEEP="${FAKE_SIMCTL_SLEEP:-}" \
    FAKE_ACK_DELAY="${FAKE_ACK_DELAY:-}" \
    DUO_LAUNCH_CLOCK_JUMP_SECONDS="${DUO_LAUNCH_CLOCK_JUMP_SECONDS:-}" \
    DUO_LAUNCH_REAP_HOLD="${DUO_LAUNCH_REAP_HOLD:-}" \
    SPAWN_PIDFILE="${SPAWN_PIDFILE:-}" \
    "$WATCHDOG" --udid FAKE-UDID "$@" -- "$tmp/fake-xcodebuild" -scheme X 2>"$tmp/wd.err")
  code=$?
  cat "$tmp/wd.err" >&2
  set -e
  printf 'CASE %s done %ss exit %s\n' "$label" "$((SECONDS - t0))" "$code" >&2
}

# Recovery already used, and the reap loop cannot see the leader die
# (REAP_HOLD). That is the Duo after fail-fast: the leader is signalled
# but not reaped, so it still holds the log fifo, the copier stays up,
# and macOS kill -0 stays true. The loop used to run until its hang
# guard and exit 2 (iOS run 48743483872, job 149842882726, CASE
# e2e-repeat, 112s, want 124). Fail-fast has to end the loop itself.
# One perl, before any case. The Duo's first perl is the slow part of the
# first watchdog run (iOS 49171603902: stuck-reap-hold 78s, then healthy
# 9s). Later cases fork a warm perl. The copier no longer needs perl to
# open the log fifo; this only warms setpgid and ps_bounded.
perl_t0=$SECONDS
perl -e 'require POSIX; require Time::HiRes; 1' >/dev/null
printf 'setup perl warm %ss\n' "$((SECONDS - perl_t0))" >&2

echo 1 > "$tmp/state-reaphold"
DUO_LAUNCH_REAP_HOLD=1
case_label=stuck-reap-hold
run_wd stuck --state-file "$tmp/state-reaphold"
unset DUO_LAUNCH_REAP_HOLD case_label
[[ $code -eq 124 ]] || fail "stuck reap-hold exited $code, want 124"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "stuck reap-hold printed no FAILFAST"
[[ $out != *'reap loop hit its'* ]] || fail "reap loop outlived fail-fast"

# 1. Healthy run: output passes through, status 0, the simulator is never touched.
healthy_t0=$SECONDS
run_wd healthy
healthy_elapsed=$((SECONDS - healthy_t0))
[[ $code -eq 0 ]] || fail "healthy run exited $code"
[[ $out == *"passed (1.700 seconds)"* ]] || fail "healthy output not passed through: $out"
[[ ! -s $tmp/sim ]] || fail "healthy run touched the simulator: $(cat "$tmp/sim")"
[[ $out != *WATCHDOG* ]] || fail "healthy run printed a watchdog line"

# The ack the watchdog waits on is the one after the step line. pace()
# used to give up at 1s or after 200 sleep 0.01 yields, whichever came
# first. 200 fast yields are ~2s, and on the Duo each yield was late
# (job 149346441366: "ack did not reach" at 51s and 25s, healthy still
# exit 0). 4s is past those 200 yields and far under the 60s hang guard.
# A slow ack is not a missing command.
FAKE_ACK_DELAY=4
case_label=ps-ack-late
run_wd healthy
unset FAKE_ACK_DELAY case_label
[[ $code -eq 0 ]] || fail "slow ack exited $code, want 0"
[[ $(grep -c 'ack did not reach' "$tmp/wd.err" || true) -eq 0 ]] \
  || fail "slow ack was given up: $(tr '\n' ' ' < "$tmp/wd.err")"

# The reap loop runs the whole time a live command holds the log fifo.
# A 15s wall backstop kills a healthy run that is merely slow (Duo job
# 149757593702: CASE healthy 28s, exit 2, "still alive after 15s"). 20s is
# past that backstop and inside a 90s hang guard.
FAKE_ACK_DELAY=20
case_label=reap-slow-host
run_wd healthy
unset FAKE_ACK_DELAY case_label
[[ $code -eq 0 ]] || fail "reap loop hang guard killed a slow healthy command (exit $code)"
[[ $(grep -c 'reap loop' "$tmp/wd.err" || true) -eq 0 ]] \
  || fail "reap loop hang guard fired on a slow healthy command: $(tr '\n' ' ' < "$tmp/wd.err")"

# stop_command_tree scans the process group with ps -ax after a normal exit.
# A ps that does not return must not hold the step (Duo job 146812023333:
# CASE healthy, then the 5 minute step timeout, awk still alive).
# The stub sleeps 120s. A pass is exit 0 with the healthy output. Waiting
# that sleep out does not exit 0: the watchdog stops the group.
DUO_LAUNCH_PS_BLOCK=1
export DUO_LAUNCH_PS_BLOCK
run_wd healthy
unset DUO_LAUNCH_PS_BLOCK
[[ $code -eq 0 ]] || fail "ps -ax block healthy exited $code, want 0"
[[ $out == *"passed (1.700 seconds)"* ]] || fail "ps -ax block swallowed healthy output"

# Timed-out ps (ps_bounded rc>128) is alive. Grace asks cmd_alive_real once.
# Treating that timeout as dead skips fail-fast, so this is not 124.
DUO_LAUNCH_PS_STATE_BLOCK=1
export DUO_LAUNCH_PS_STATE_BLOCK
case_label=ps-state-block-real
run_wd stuck --state-file "$tmp/state-psreal"
unset DUO_LAUNCH_PS_STATE_BLOCK case_label
[[ $code -eq 124 ]] || fail "timed-out ps treated as dead by cmd_alive_real: exited $code, want 124"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "timed-out ps treated as dead by cmd_alive_real: no FAILFAST"

# Same rule for cmd_alive, which is the poll outside the fake clock.
# Every state= ps times out (rc>128) and must count as alive, or the monitor
# returns before fail-fast. The alarm is a hang guard, not a budget scaled
# off healthy: after the ack fix healthy is ~1s, and this case's ps cap is
# real time (job 149346441366: 7s, exit 124). healthy+40 then becomes exit
# 142 on a 10x slower host. The command below stays up until the
# watchdog kills it, so a slow host cannot end it first. ps-slow and
# ps-state-block-real have no such outer alarm.
# The command must outlive fail-fast, so it does not end on a timer it
# races. It used to sleep 30s and exit 0 on its own. On a slow hosted Mac
# (every perl and ps_bounded fork is seconds) fail-fast landed after those
# 30s, the parent saw a natural exit 0 before the monitor wrote the
# failfast marker, and the case read exit 0, want 124 (iOS run
# 49476905945, job 152311527007: 58s, exit 0). exec makes sleep the group
# leader, so the watchdog's kill ends it. 300s is only a backstop: a
# watchdog that never kills it still fails here (want 124, not a pass),
# but not at a time a slow host can reach. These cases have no outer
# alarm any more (#788 removed the 120s alarm), so that failure is the
# sleep's own exit 0 after 300s, or the step's 20-minute cap.
cat > "$tmp/ps-alive-cmd.sh" << EOF
#!/usr/bin/env bash
echo "Test Case '-[AeroDJUITests.ArrangementPaneTests testAccessibilitySizeAtTheDuoIsNotTheArrangement]' started."
echo "    t =     0.19s     Launch com.aerodj.app"
echo \$$ > "$tmp/ps-alive.pid"
exec sleep 300
EOF
chmod +x "$tmp/ps-alive-cmd.sh"
echo 1 > "$tmp/state-psalive"
printf 'CASE ps-state-block-alive\n' >&2
psa_t0=$SECONDS
set +e
psa=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_STATE_BLOCK=1 \
  DUO_LAUNCH_HANG_SECONDS=1 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=3 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.1 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-psalive" -- "$tmp/ps-alive-cmd.sh")
psa_code=$?
set -e
printf 'CASE ps-state-block-alive done %ss exit %s\n' "$((SECONDS - psa_t0))" "$psa_code" >&2
[[ $psa_code -eq 124 ]] || fail "timed-out ps treated as dead by cmd_alive: exited $psa_code, want 124"
[[ $psa == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "timed-out ps treated as dead by cmd_alive: no FAILFAST"

# The poll outside the fake clock calls a state ps every pass. Each one is
# a 2s cap, and on the Duo that cap does not return in 2s. Fail-fast then
# loses to the alarm (iOS run 48521830405, job 149066911283: healthy 5s so
# the budget was 45s, this case 11:05:47.223Z–11:06:41.503Z, 53s, exit 142).
# A 5s alarm fails while those ps calls are repeated, and passes once a
# timed-out state ps counts as alive without being repeated.
printf 'CASE ps-state-block-alive-alarm\n' >&2
psaa_t0=$SECONDS
set +e
: > "$tmp/ps-state-block.log"
psaa=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_STATE_BLOCK=1 \
  DUO_LAUNCH_PS_STATE_BLOCK_LOG="$tmp/ps-state-block.log" \
  DUO_LAUNCH_HANG_SECONDS=1 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=3 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.1 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-psalive" -- "$tmp/ps-alive-cmd.sh" 2>&1)
psaa_code=$?
set -e
psaa_elapsed=$((SECONDS - psaa_t0))
psaa_b=$(grep -c '^B$' "$tmp/ps-state-block.log" || true)
printf 'CASE ps-state-block-alive-alarm done %ss exit %s B %s\n' "$psaa_elapsed" "$psaa_code" "$psaa_b" >&2
[[ $psaa_code -eq 124 ]] || fail "timed-out ps treated as dead by cmd_alive: exited $psaa_code, want 124"
[[ $psaa == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "timed-out ps treated as dead by cmd_alive: no FAILFAST"
# One capped state ps, then fail-fast. Parent and monitor can each call.
# The 120s alarm is only a hang guard (job 149346441366: 5s alarm, exit 142;
# the sibling case needed 7s to exit 124).
[[ $psaa_b -ge 1 && $psaa_b -le 4 ]] \
  || fail "timed-out state ps calls: $psaa_b, want 1 to 4"

# A timed-out state ps, then the leader is a zombie (kill -0 stays true,
# jobs stay Running, a grandchild holds the log fifo). Death is the next
# state ps showing Z. A permanent skip never looks again, so the 30s hang
# is still "alive" when the 12s alarm fires (exit 142). The backoff must
# see Z well before that hang and before the alarm.
printf 'CASE ps-timeout-then-zombie\n' >&2
cat > "$tmp/ps-zombie-cmd.sh" << 'EOF'
#!/usr/bin/env bash
echo "    t =     0.19s     Launch com.aerodj.app"
# Grandchild holds the log fifo, so the copier does not see EOF when the
# leader exits. Death is ps state Z, not a copier reap.
sleep 40 &
exit 0
EOF
chmod +x "$tmp/ps-zombie-cmd.sh"
: > "$tmp/ps-zombie-after"
psz_t0=$SECONDS
set +e
psz=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_ZOMBIE_AFTER="$tmp/ps-zombie-after" \
  DUO_LAUNCH_STALE_JOBS=1 DUO_LAUNCH_MAC_ZOMBIE=1 \
  DUO_LAUNCH_HANG_SECONDS=30 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/ps-zombie-cmd.sh" 2>&1)
psz_code=$?
set -e
psz_elapsed=$((SECONDS - psz_t0))
printf 'CASE ps-timeout-then-zombie done %ss exit %s\n' "$psz_elapsed" "$psz_code" >&2
[[ $psz_code -ne 142 && $psz_code -ne 124 ]] \
  || fail "zombie after a timed-out ps was not seen (exit $psz_code)"
# Wall time counted the capped ps and the 3s backoff on a stalled runner
# (iOS run 48559178136, job 149197994868: exit 0 at 9s, bound 8; healthy
# on that step was 128s). The hook log is the clock: B is a blocked state
# ps, Z is the death. Z has to show up in a few calls, not after the hang.
psz_log=$tmp/ps-zombie-after.log
[[ -s $psz_log ]] || fail "zombie hook log is missing"
psz_z=$(grep -n '^Z$' "$psz_log" | head -1 | cut -d: -f1)
[[ -n $psz_z ]] || fail "zombie hook never returned Z ($(tr '\n' ' ' < "$psz_log"))"
[[ $psz_z -le 6 ]] || fail "zombie hook returned Z on call $psz_z, hang is 30s"

# No ack at all. DUO_LAUNCH_ACK_REFUSE is the event: pace() counts the
# tick and fail-fasts. It does not wait on the wall clock.
printf 'CASE ps-ack-wall\n' >&2
cat > "$tmp/ps-ack-cmd.sh" << 'EOF'
#!/usr/bin/env bash
echo "    t =     0.19s     Launch com.aerodj.app"
# No fake-clock ack. The refuse hook is what moves the tick.
sleep 30
EOF
chmod +x "$tmp/ps-ack-cmd.sh"
echo 1 > "$tmp/state-ack"
ackw_t0=$SECONDS
set +e
ackw=$(env \
  PATH="$PATH" \
  DUO_LAUNCH_FAKE_CLOCK="$DUO_LAUNCH_FAKE_CLOCK" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="$DUO_LAUNCH_FAKE_CLOCK_ACK" \
  DUO_LAUNCH_ACK_REFUSE=1 \
  DUO_LAUNCH_HANG_SECONDS=2 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=3 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.1 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-ack" -- "$tmp/ps-ack-cmd.sh" 2>&1)
ackw_code=$?
set -e
ackw_elapsed=$((SECONDS - ackw_t0))
printf 'CASE ps-ack-wall done %ss exit %s\n' "$ackw_elapsed" "$ackw_code" >&2
[[ $ackw_code -eq 124 ]] || fail "ack wait exited $ackw_code, want 124"
[[ $ackw == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "ack wait: no FAILFAST"
# No elapsed cap. A 2s guard that does not fire leaves this sleep 30
# running; the exit is then not 124, and the 120s alarm is the hang guard
# (a < 60 bound is 10x of the 6s pass).

# Fail-fast is recorded before bounded(shutdown). bounded() kills that
# child because the file exists, not because a wall timer fired. The
# sleep must not finish: no mark, and the pid is dead. Recoveries are
# already used, so this is the shutdown call.
printf 'CASE ps-yield-wall\n' >&2
echo 1 > "$tmp/state-yield"
: > "$tmp/count"; : > "$tmp/calls"; : > "$tmp/sim"; rm -f "$tmp/killed"
# The pid event fifo lives in this run's mktemp dir. Hold it open so the
# writer's open does not block, then wait on the byte. No wall clock.
mkfifo "$tmp/yield-sleep.event"
exec 9<>"$tmp/yield-sleep.event"
pyw_t0=$SECONDS
set +e
pyw=$(env PATH="$PATH" MODES=stuck \
  COUNT="$tmp/count" CALLS="$tmp/calls" PIDFILE="$tmp/pid" SIM_CALLS="$tmp/sim" KILLED="$tmp/killed" \
  FAKE_WAIT="$FAKE_WAIT" \
  DUO_LAUNCH_HANG_SECONDS=2 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=3 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.1 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  DUO_LAUNCH_FAKE_CLOCK="$DUO_LAUNCH_FAKE_CLOCK" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="$DUO_LAUNCH_FAKE_CLOCK_ACK" \
  DUO_LAUNCH_SIMCTL_SLEEP_PID="$tmp/yield-sleep.pid" \
  DUO_LAUNCH_SIMCTL_SLEEP_MARK="$tmp/yield-sleep.mark" \
  DUO_LAUNCH_SIMCTL_SLEEP_EVENT="$tmp/yield-sleep.event" \
  FAKE_SIMCTL_SLEEP=120 \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-yield" -- "$tmp/fake-xcodebuild" -scheme X 2>&1)
pyw_code=$?
set -e
printf 'CASE ps-yield-wall done %ss exit %s\n' "$((SECONDS - pyw_t0))" "$pyw_code" >&2
read -r _ <&9
exec 9<&-
[[ $pyw_code -eq 124 ]] || fail "yield loop exited $pyw_code, want 124"
[[ $pyw == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "yield loop: no FAILFAST"
[[ ! -e $tmp/yield-sleep.mark ]] || fail "yield sleep finished; bounded did not kill it"
[[ -s $tmp/yield-sleep.pid ]] || fail "yield sleep did not record its pid"
ypid=$(tr -d '[:space:]' < "$tmp/yield-sleep.pid")
if kill -0 "$ypid" 2>/dev/null; then
  case $(ps -o state= -p "$ypid" 2>/dev/null) in
    *Z*) ;;
    *) fail "yield sleep $ypid still running" ;;
  esac
fi

# The 2s cap lives inside perl. A waitpid that does not return (macOS, ps
# stuck in the kernel) never reaches it, and the shell waits out the ps.
# This ps sleeps 8s. The watchdog must still finish well under that.
printf 'CASE ps-helper-block\n' >&2
phb_t0=$SECONDS
set +e
phb=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_HELPER_BLOCK=1 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
phb_code=$?
set -e
phb_elapsed=$((SECONDS - phb_t0))
printf 'CASE ps-helper-block done %ss exit %s\n' "$phb_elapsed" "$phb_code" >&2
[[ $phb_code -eq 0 ]] || fail "blocked ps helper exited $phb_code, want 0"

# SECONDS is a whole-second counter. Captured just before it ticks, ">= 2"
# is about one second of wall time, not two. The shell cap must be a real 2s.
printf 'CASE ps-cap-seconds\n' >&2
rm -f "$tmp/cap".*.start "$tmp/cap".*.fired "$tmp/ps-cap-perl.log"
# Count deadline perls for this case only. A per-tick mono_deadline does
# not carry PS_CAP_DEADLINE, so the old loop records zero of these against
# one start file per cap.
real_perl=$(command -v perl)
cat > "$tmp/bin/perl" << EOF
#!/usr/bin/env bash
if [[ \$* == *PS_CAP_DEADLINE* ]]; then
  echo d >> "$tmp/ps-cap-perl.log"
fi
exec $real_perl "\$@"
EOF
chmod +x "$tmp/bin/perl"
: > "$tmp/ps-cap-perl.log"
# The ps holds 300s, not 8s, so only the cap can end a ps_bounded here.
# With 8s, a slow host let the blocked ps finish before the deadline perl
# had even started. The loop then saw rc, killed the deadline perl and
# returned: no fired mark, and no deadline perl counted if it was killed
# before its wrapper ran (Duo job 152772603946, PR #807: 13s, exit 0,
# cap missing perls 0 starts 2). The cap fires 2s after its start mark and
# kills the worker group, fake ps included, so the passing path is no
# slower. 300s is only a backstop: a cap that never fires still fails
# here (no fired mark), but not at a time a slow host can reach first.
pcs_t0=$SECONDS
set +e
pcs=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_HELPER_BLOCK=1 \
  DUO_LAUNCH_PS_HELPER_BLOCK_SECONDS=300 \
  DUO_LAUNCH_PS_CAP_ALIGN=1 \
  DUO_LAUNCH_PS_CAP_MARK="$tmp/cap" \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
pcs_code=$?
set -e
pcs_elapsed=$((SECONDS - pcs_t0))
pcs_min=
for fired in "$tmp"/cap.*.fired; do
  [[ -s $fired ]] || continue
  base=${fired%.fired}
  [[ -s ${base}.start ]] || continue
  d=$(python3 -c 'import sys; print("%.3f" % (float(sys.argv[2])-float(sys.argv[1])))' "$(cat "${base}.start")" "$(cat "$fired")")
  if [[ -z $pcs_min ]] || python3 -c 'import sys; raise SystemExit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)' "$d" "$pcs_min"; then
    pcs_min=$d
  fi
done
pcs_deadline=$(grep -c '^d$' "$tmp/ps-cap-perl.log" || true)
pcs_starts=$(find "$tmp" -name 'cap.*.start' -type f 2>/dev/null | wc -l | tr -d ' ')
rm -f "$tmp/bin/perl"
printf 'CASE ps-cap-seconds done %ss watchdog %ss exit %s cap %s perls %s starts %s\n' \
  "$pcs_elapsed" "$pcs_elapsed" "$pcs_code" "${pcs_min:-missing}" "$pcs_deadline" "$pcs_starts" >&2
[[ -n $pcs_min ]] || fail "shell ps cap did not record a deadline"
python3 -c 'import sys; raise SystemExit(0 if float(sys.argv[1]) >= 2.0 else 1)' "$pcs_min" \
  || fail "shell ps cap fired at ${pcs_min}s, want >= 2"
# One deadline perl per ps_bounded, not one every 50ms. Before this, two
# caps started 76 mono_deadline perls.
[[ $pcs_deadline -ge 1 && $pcs_deadline -eq $pcs_starts ]] \
  || fail "ps cap deadline perls $pcs_deadline, start marks $pcs_starts"

# A timed-out state ps, then a recovery starts a new leader that is already
# a zombie. The 3s backoff belongs to the old pid. Carrying it over hides
# the new pid until the backoff ends (about 5s). Death has to show up first.
printf 'CASE ps-relaunch-backoff\n' >&2
cat > "$tmp/ps-relaunch-cmd.sh" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/ps-relaunch-cmd.sh"
prb_t0=$(python3 -c 'import time; print("%.3f" % time.time())')
set +e
prb=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_RELAUNCH_Z=1 \
  DUO_LAUNCH_RELAUNCH_CMD="$tmp/ps-relaunch-cmd.sh" \
  DUO_LAUNCH_STALE_JOBS=1 \
  DUO_LAUNCH_HANG_SECONDS=30 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SLEEPER_PID="$tmp/prb.pid" \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/mark-after-sleep" 30 "$tmp/prb.slept" 2>&1)
prb_code=$?
set -e
prb_elapsed=$(python3 -c 'import time,sys; print("%.3f" % (time.time()-float(sys.argv[1])))' "$prb_t0")
printf 'CASE ps-relaunch-backoff done %ss exit %s\n' "$prb_elapsed" "$prb_code" >&2
# The watchdog returns without waiting out the old leader. A missed kill
# leaves that pid running and the mark shows up only after the sleep.
[[ ! -e $tmp/prb.slept ]] \
  || fail "relaunch sleep finished; the old leader was not killed"
assert_sleeper_dead "$tmp/prb.pid" "relaunch"
[[ $prb_code -ne 142 && $prb_code -ne 124 ]] \
  || fail "relaunch after a timed-out ps was not seen (exit $prb_code)"

# No DUO_LAUNCH_RELAUNCH_CMD. After a timed-out ps the leader pid changes
# and the backoff variables stay set. The skip must require
# cmd_ps_retry_for == cmd_pid, or the new zombie waits out the 3s memo.
printf 'CASE ps-retry-for-pid\n' >&2
cat > "$tmp/ps-swap-cmd.sh" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/ps-swap-cmd.sh"
prf_t0=$(python3 -c 'import time; print("%.3f" % time.time())')
set +e
prf=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  -u DUO_LAUNCH_RELAUNCH_CMD \
  PATH="$PATH" DUO_LAUNCH_PS_SWAP_Z=1 \
  DUO_LAUNCH_SWAP_CMD="$tmp/ps-swap-cmd.sh" \
  DUO_LAUNCH_STALE_JOBS=1 \
  DUO_LAUNCH_HANG_SECONDS=30 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=0.2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SLEEPER_PID="$tmp/prf.pid" \
  DUO_LAUNCH_SIMCTL="$tmp/fake-simctl" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/mark-after-sleep" 30 "$tmp/prf.slept" 2>&1)
prf_code=$?
set -e
prf_elapsed=$(python3 -c 'import time,sys; print("%.3f" % (time.time()-float(sys.argv[1])))' "$prf_t0")
printf 'CASE ps-retry-for-pid done %ss exit %s\n' "$prf_elapsed" "$prf_code" >&2
[[ ! -e $tmp/prf.slept ]] \
  || fail "retry-for sleep finished; the old leader was not killed"
assert_sleeper_dead "$tmp/prf.pid" "retry-for"
[[ $prf_code -ne 142 && $prf_code -ne 124 ]] \
  || fail "new pid during ps backoff was not seen (exit $prf_code)"

# A ps that loses the 2s race is not a dead command. cmd_alive used to
# treat that alarm as "gone", stop_command_tree sent TERM, and the step
# exited 143 before xcodebuild printed (job 147067352686). No fake clock:
# that is the production poll. The pre-fix script exits 143 here.
printf 'CASE ps-slow\n' >&2
pslow_t0=$SECONDS
set +e
env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_SLOW=1 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- sleep 8 >/dev/null
pslow_code=$?
set -e
printf 'CASE ps-slow done %ss exit %s\n' "$((SECONDS - pslow_t0))" "$pslow_code" >&2
[[ $pslow_code -eq 0 ]] || fail "slow ps exited $pslow_code, want 0 (143 means the command was TERMed)"

# 2. A quiet automation-session / idle wait longer than the bound is not a hang (last step is not Launch).
run_wd quiet
[[ $code -eq 0 ]] || fail "quiet run exited $code"
[[ ! -s $tmp/sim ]] || fail "quiet run touched the simulator: $(cat "$tmp/sim")"

# 3. Stuck launch, killing the app unblocks it: one terminate, warning + marker, the test's own
#    status (65) comes back, and the recovery is counted.
run_wd hang --state-file "$tmp/state"
[[ $code -eq 65 ]] || fail "recovered hang exited $code, want 65 (the command's own status)"
[[ $(grep -c '^terminate FAKE-UDID com.aerodj.app$' "$tmp/sim") -eq 1 ]] || fail "expected one terminate: $(cat "$tmp/sim")"
! grep -q '^shutdown' "$tmp/sim" || fail "recovered hang shut the simulator down"
[[ $out == *'::warning::Duo UI launch watchdog: launch of com.aerodj.app stuck'* ]] || fail "no warning: $out"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG: killed the app after '*'s stuck in Launch (AeroDJUITests.ArrangementPaneTests testAccessibilitySizeAtTheDuoIsNotTheArrangement)'* ]] || fail "no marker: $out"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG diag launchctl: UIKitApplication:com.aerodj.app'* ]] || fail "no launchctl diag line: $out"
[[ $(cat "$tmp/state") -eq 1 ]] || fail "recovery was not counted in the state file"
[[ $out != *'::error::'* ]] || fail "recovered hang printed ::error::"
printf '%s\n' "$out" > "$tmp/hang.log"

# 1.2s is longer than the old 1s simctl alarm. The bound is the production
# 60s cap, and the fake clock never arms perl's alarm. Same expected 65.
# The fixture adds 2 whole seconds to the injected clock (one per yield)
# instead of sleep 1.2. Hosted run 47907844191: this case was 66s and the
# first hang was 142s, both from bounded()'s 200 wall-clock yields on a
# macOS zombie. The jobs table reaps that zombie; the cap stays 200.
FAKE_SIMCTL_DELAY=1.2
case_label=simctl-delay
run_wd hang --state-file "$tmp/state-delay"
unset case_label FAKE_SIMCTL_DELAY
[[ $code -eq 65 ]] || fail "1.2s simctl delay exited $code, want 65"
[[ $out != *'::error::'* && $out != *FAILFAST* ]] || fail "1.2s simctl delay fail-fasted"

# simctl needs a few real seconds to start, then writes KILLED and exits.
# Longer than bounded()'s old 2s wall kill, shorter than the hang guard.
# Job 149788190274 (#789): terminate was killed before KILLED existed,
# grace (3 fake ticks) expired, and end-to-end exited 124.
FAKE_SIMCTL_SLEEP=3
case_label=simctl-slow-start
run_wd hang --state-file "$tmp/state-slowstart"
unset case_label FAKE_SIMCTL_SLEEP
[[ $code -eq 65 ]] || fail "slow simctl start exited $code, want 65"
[[ $out != *'::error::'* && $out != *FAILFAST* ]] || fail "slow simctl start fail-fasted"
[[ -e $tmp/killed ]] || fail "slow simctl start never wrote KILLED"

# 3f. simctl spawn that never exits. bounded() runs on the monitor, so
# pace() is not moving the injected clock, and a macOS zombie still answers
# kill -0. The wait has to end on its own (run 47777726925 job 146490189847
# sat here until the 5 minute step timeout, with no FAIL line).
# bounded() kills when that clock has moved by its bound (the same
# number perl's alarm uses). A child that never moves the clock and
# never exits is the 30s wall hang guard, not a 2s kill and not 200
# yields of sleep 0.01 (those both fired while a slow simctl was still
# starting; job 149788190274).
# Each yield below adds one second to the injected clock until that bound,
# then sleep 180 keeps the spawn from exiting on its own. The cap stays
# under that sleep (100) so a 10x slower host can still finish a real cap.
# The pid is recorded before the clock moves: a bounded() that returns as
# soon as the clock moves, without killing, still finishes under 50s and
# still exits 65, and would leave this sleep running.
cat > "$tmp/fake-simctl-block" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SIM_CALLS"
if [[ -n ${DUO_LAUNCH_SIMCTL_READY:-} ]]; then
  printf 'x\n' > "$DUO_LAUNCH_SIMCTL_READY"
  # Same inherited write end as simctl_ready (Fry 600f30b8).
  exec 14>&-
fi
case $1 in
  terminate) : > "$KILLED" ;;
  spawn)
    # $$ survives exec, so this is the pid bounded() is supposed to kill.
    if [[ -n ${SPAWN_PIDFILE:-} ]]; then
      echo $$ > "$SPAWN_PIDFILE"
    fi
    if [[ -n ${DUO_LAUNCH_FAKE_CLOCK:-} && -f ${DUO_LAUNCH_FAKE_CLOCK} ]]; then
      start=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || echo 0)
      start=${start//[[:space:]]/}
      case $start in ''|*[!0-9]*) start=0 ;; esac
      bound=${DUO_LAUNCH_DIAG_SECONDS:-20}
      case $bound in ''|*[!0-9]*) bound=20 ;; esac
      while :; do
        cur=$(cat "$DUO_LAUNCH_FAKE_CLOCK" 2>/dev/null || echo 0)
        cur=${cur//[[:space:]]/}
        case $cur in ''|*[!0-9]*) cur=$start ;; esac
        if (( cur - start >= bound )); then
          break
        fi
        echo $((cur + 1)) > "$DUO_LAUNCH_FAKE_CLOCK"
      done
    fi
    # Still running. bounded() kills this. If it does not, the pid check fails.
    exec sleep 180
    ;;
esac
exit 0
EOF
chmod +x "$tmp/fake-simctl-block"
DUO_LAUNCH_SIMCTL=$tmp/fake-simctl-block
rm -f "$tmp/spawn-pid"
SPAWN_PIDFILE=$tmp/spawn-pid
block_t0=$SECONDS
case_label=bounded-spawn
run_wd hang --state-file "$tmp/state-block"
unset case_label SPAWN_PIDFILE
DUO_LAUNCH_SIMCTL=$tmp/fake-simctl
# The sleep is 180s. A bounded() that lets the sleep finish leaves the
# pid alive and cannot pass. Exit stays 65. The pid assertion is the
# other half: the child has to be dead, not merely orphaned.
[[ $code -eq 65 ]] || fail "blocking spawn recovered hang exited $code, want 65"
spawn_pid=$(tr -d '[:space:]' < "$tmp/spawn-pid" 2>/dev/null || true)
case $spawn_pid in
  ''|*[!0-9]*) fail "blocking spawn did not record its pid" ;;
esac
# kill -0 is false once the pid is reaped. On macOS it stays true for a
# zombie whose parent has not waited yet, so Z counts as gone. Nothing
# advances the fake clock after the watchdog exits; this poll is wall time,
# at most 2s, so a live sleep cannot outlast it and a just-killed pid can
# show up as Z or disappear.
spawn_gone=0
spawn_i=0
while [[ $spawn_i -lt 200 ]]; do
  if ! kill -0 "$spawn_pid" 2>/dev/null; then
    spawn_gone=1
    break
  fi
  spawn_st=$(ps -o stat= -p "$spawn_pid" 2>/dev/null || true)
  case $spawn_st in
    *Z*) spawn_gone=1; break ;;
  esac
  spawn_i=$((spawn_i + 1))
  sleep 0.01
done
if [[ $spawn_gone -ne 1 ]]; then
  kill -KILL "$spawn_pid" 2>/dev/null || true
  fail "blocking spawn $spawn_pid still alive after bounded()"
fi

# 3a. A spawn slower than the old 1 s diag alarm must still print the line.
# Run 47663868550: the alarm killed spawn, terminate still wrote KILLED, and
# the recovered command exited 65 with no diag line. 2 s is inside the 20 s cap.
FAKE_SPAWN_DELAY=2
run_wd hang --state-file "$tmp/state-slowspawn"
unset FAKE_SPAWN_DELAY
[[ $code -eq 65 ]] || fail "slow spawn recovered hang exited $code, want 65"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG diag launchctl: UIKitApplication:com.aerodj.app'* ]] || fail "slow spawn dropped the launchctl diag line: $out"
[[ $out != *'::error::'* ]] || fail "slow spawn printed ::error::"

# 3d. A wall-clock jump longer than GRACE, while the recovered command is still
# in Launch, must not become fail-fast 124. Run 47621115808 job 145992600560:
# kill reported at 2 s, diag line already present, fail-fast said "stuck 17 s"
# and the step saw exit 124. The jump is the runner's stall (date +%s moves,
# the command does not get to exit 65). GRACE stays 3; the stall is not grace.
FAKE_AFTER_KILL_SLEEP=1
DUO_LAUNCH_CLOCK_JUMP_SECONDS=15
run_wd hang --state-file "$tmp/state-stall"
unset FAKE_AFTER_KILL_SLEEP DUO_LAUNCH_CLOCK_JUMP_SECONDS
[[ $code -eq 65 ]] || fail "stalled recovery exited $code, want 65 (the command's own status)"
[[ $out != *'::error::'* ]] || fail "stalled recovery printed ::error::"
[[ $out != *FAILFAST* ]] || fail "stalled recovery fail-fasted"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG: killed the app after'* ]] || fail "stalled recovery did not kill the app"

# 3e. A stall shorter than the old "> 5 s" gate still must not become 124.
# Run 47709044248 job 146270212470: hang elapsed 15 s (limit 2 s), then
# fail-fast said "stuck 3 s" and the recovered command exited 124. GRACE
# stays 3. The command stays in Launch for a fraction of a second after the
# kill so it is still alive when the jump is observed; it then exits 65.
# 3, 4, and 5 are the gaps the old gate did not slide. One pass of each:
# five repeats of all three (run 47724064895) made this script take about
# 4 min, and the 5 min step died before ui-launch-timeout-retry-test.sh
# finished. Repeated passes stay outside this step.
for stall_jump in 3 4 5; do
  rm -f "$tmp/state-stall-short"
  FAKE_AFTER_KILL_SLEEP=0.2
  DUO_LAUNCH_CLOCK_JUMP_SECONDS=$stall_jump
  run_wd hang --state-file "$tmp/state-stall-short"
  unset FAKE_AFTER_KILL_SLEEP DUO_LAUNCH_CLOCK_JUMP_SECONDS
  [[ $code -eq 65 ]] || fail "stall of ${stall_jump}s exited $code, want 65"
  [[ $out != *'::error::'* ]] || fail "stall of ${stall_jump}s printed ::error::"
  [[ $out != *FAILFAST* ]] || fail "stall of ${stall_jump}s fail-fasted"
done

# 3b. The retry script classifies that log: only the killed test is rerun.
ids=$("$RETRY" --decide "$tmp/hang.log") || fail "watchdog-killed launch was not retryable"
[[ $ids == "$TEST_ID" ]] || fail "retry ids were: $ids"

# 3c. An error text the retry script does not know is retryable only because of the marker, and
#     only for the test the watchdog killed. Without the marker line it is not retried.
run_wd hangx --state-file "$tmp/state-x"
[[ $code -eq 65 ]] || fail "hangx exited $code"
printf '%s\n' "$out" > "$tmp/hangx.log"
ids=$("$RETRY" --decide "$tmp/hangx.log") || fail "marker did not make the unknown launch error retryable"
[[ $ids == "$TEST_ID" ]] || fail "hangx retry ids were: $ids"
grep -v 'AERODJ-LAUNCH-WATCHDOG' "$tmp/hangx.log" > "$tmp/hangx-nomarker.log"
if "$RETRY" --decide "$tmp/hangx-nomarker.log" >/dev/null; then fail "unknown launch error was retried without the marker"; fi
# The marker does not excuse a real assertion failure in another test.
{ cat "$tmp/hangx.log"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testOther]' started."
  echo "/x/StudioScreenTests.swift:9: error: -[AeroDJUITests.StudioScreenTests testOther] : XCTAssertEqual failed: (\"1\") is not equal to (\"2\")"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testOther]' failed (1.000 seconds)."
} > "$tmp/hangx-assert.log"
if "$RETRY" --decide "$tmp/hangx-assert.log" >/dev/null; then fail "marker excused an assertion failure in another test"; fi

# 4. The kill does not help: fail fast after the grace, exit 124, ::error::, simulator shut down,
#    xcodebuild really gone.
run_wd stuck --state-file "$tmp/state-stuck"
[[ $code -eq 124 ]] || fail "unrecoverable hang exited $code, want 124"
[[ $out == *'::error::Duo UI launch watchdog: launch still stuck'* ]] || fail "no ::error::: $out"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "no failfast marker"
grep -q '^terminate FAKE-UDID' "$tmp/sim" || fail "app was never killed first"
grep -q '^shutdown FAKE-UDID' "$tmp/sim" || fail "simulator was not shut down"
! kill -0 "$(cat "$tmp/pid")" 2>/dev/null || fail "fake xcodebuild is still running"
printf '%s\n' "$out" > "$tmp/stuck.log"
if "$RETRY" --decide "$tmp/stuck.log" >/dev/null; then fail "fail-fast log was retryable"; fi

# Production does not set the ready hook. A simctl that never writes the
# fifo must still return (spawn finishes, hang recovers). Sentinel on 800ca448.
DUO_LAUNCH_SIMCTL_READY_HOOK=
case_label=simctl-no-hook
run_wd hang --state-file "$tmp/state-nohook"
DUO_LAUNCH_SIMCTL_READY_HOOK=1
unset case_label
[[ $code -eq 65 ]] || fail "simctl without the ready hook exited $code, want 65"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG diag launchctl:'* ]] || fail "simctl without the ready hook did not finish spawn"
[[ $out != *FAILFAST* ]] || fail "simctl without the ready hook fail-fasted"

# Hook on, but the child exits before it signals. The inherited write end
# closes with the process, so the read gets EOF instead of blocking.
cat > "$tmp/fake-simctl-exit" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SIM_CALLS"
exit 1
EOF
chmod +x "$tmp/fake-simctl-exit"
DUO_LAUNCH_SIMCTL=$tmp/fake-simctl-exit
case_label=simctl-exit-before-ready
run_wd hang --state-file "$tmp/state-early"
DUO_LAUNCH_SIMCTL=$tmp/fake-simctl
unset case_label
[[ $code -eq 124 ]] || fail "simctl that exits before ready exited $code, want 124"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "simctl that exits before ready printed no FAILFAST"
grep -q '^spawn FAKE-UDID' "$tmp/sim" || fail "simctl that exits before ready never started spawn"

# 4b. Fail-fast TERM that the command traps, then exits 0, must still be 124.
# KILL_WAIT is 1 here, not 0, so the trap's exit 0 is the waited status
# (a 0-second wait SIGKILLs first and the status is already > 128).
echo 1 > "$tmp/state-term0"
DUO_LAUNCH_KILL_WAIT_SECONDS=1
run_wd term0 --state-file "$tmp/state-term0"
DUO_LAUNCH_KILL_WAIT_SECONDS=0
[[ $code -eq 124 ]] || fail "TERM trap exit 0 was $code, want 124"
[[ $out == *'AERODJ-LAUNCH-WATCHDOG-FAILFAST'* ]] || fail "TERM trap exit 0 printed no FAILFAST"

# 4c. The step leaves Launch, and a 4 s jump hits before that line is read.
# That jump used to count as grace (it sat under the 5 s slide) and fail-fast
# a still-live command. It is a stall: run 47709044248's recovered hang was
# the same size ("stuck 3 s") and must stay 65. After the slide, the step
# change clears killed_at, and the command's own exit is kept. A command
# that never leaves Launch still fail-fasts (case 4). Terminate waits until
# the post-kill step is logged so the jump cannot race the write.
rm -f "$tmp/postkill-step"
FAKE_TERMINATE_HOLD=$tmp/postkill-step
FAKE_POSTKILL_EXIT_AFTER=0.5
DUO_LAUNCH_CLOCK_JUMP_SECONDS=4
run_wd postkill --state-file "$tmp/state-postkill"
unset FAKE_TERMINATE_HOLD FAKE_POSTKILL_EXIT_AFTER DUO_LAUNCH_CLOCK_JUMP_SECONDS
[[ $code -eq 0 ]] || fail "post-kill stall after Launch exited $code, want 0 (the command's own status)"
[[ $out != *FAILFAST* ]] || fail "post-kill stall fail-fasted"
[[ $out != *'::error::'* ]] || fail "post-kill stall printed ::error::"
[[ $out == *'Setting up automation session'* ]] || fail "post-kill stall never left Launch"

# 5. Hang again after the recovery was used (state already 1): no second kill, fail fast.
echo 1 > "$tmp/state-used"
run_wd stuck --state-file "$tmp/state-used"
[[ $code -eq 124 ]] || fail "second hang exited $code, want 124"
! grep -q '^terminate' "$tmp/sim" || fail "second hang killed the app again"
[[ $out == *'::error::Duo UI launch watchdog: launch stuck '*' allowed recovery was already used'* ]] || fail "second-hang error was: $out"

# 5b. DUO_LAUNCH_MAX_RECOVERIES=2 allows a second kill.
# Export (do not use a VAR=value prefix on the function): bash 3.2 on the
# hosted macOS runner may leave the exported value at 1, so the watchdog
# fail-fasts with 124 ("recovery already used") instead of a second kill.
# Run 47557956289 / job 145792464376: FAIL at 20:11:12Z after 2m39s.
echo 1 > "$tmp/state-two"
export DUO_LAUNCH_MAX_RECOVERIES=2
run_wd hang --state-file "$tmp/state-two"
export DUO_LAUNCH_MAX_RECOVERIES=1
[[ $code -eq 65 ]] || fail "second allowed recovery exited $code"
[[ $(cat "$tmp/state-two") -eq 2 ]] || fail "second recovery not counted"

# 5c. The shipped bound is 120 s in the script default and in the Duo job (healthy launches seen: up
#     to 106.1 s; hangs: 162.4 s and up), and the other variables match the PR / production defaults.
# shellcheck disable=SC2016 # the script text is matched literally
grep -qF 'HANG=${DUO_LAUNCH_HANG_SECONDS:-120}' "$WATCHDOG" || fail "script default for DUO_LAUNCH_HANG_SECONDS is not 120"
# shellcheck disable=SC2016
grep -qF 'GRACE=${DUO_LAUNCH_KILL_GRACE_SECONDS:-30}' "$WATCHDOG" || fail "script default grace is not 30"
# shellcheck disable=SC2016
grep -qF 'MAX_RECOVERIES=${DUO_LAUNCH_MAX_RECOVERIES:-1}' "$WATCHDOG" || fail "script default recoveries is not 1"
# shellcheck disable=SC2016
grep -qF 'DIAG=${DUO_LAUNCH_DIAG_SECONDS:-20}' "$WATCHDOG" || fail "script default for DUO_LAUNCH_DIAG_SECONDS is not 20"
# shellcheck disable=SC2016
grep -qF 'SIMCTL_BOUND=${DUO_LAUNCH_SIMCTL_BOUND_SECONDS:-60}' "$WATCHDOG" || fail "script default for DUO_LAUNCH_SIMCTL_BOUND_SECONDS is not 60"
# shellcheck disable=SC2016
grep -qF 'KILL_WAIT=${DUO_LAUNCH_KILL_WAIT_SECONDS:-3}' "$WATCHDOG" || fail "script default for DUO_LAUNCH_KILL_WAIT_SECONDS is not 3"
WORKFLOW="$SCRIPT_DIR/../../.github/workflows/ios.yml"
if [[ -f $WORKFLOW ]]; then
  grep -qE '^ +DUO_LAUNCH_HANG_SECONDS: 120$' "$WORKFLOW" || fail "ios.yml does not set DUO_LAUNCH_HANG_SECONDS: 120"
  grep -qE '^ +DUO_LAUNCH_KILL_GRACE_SECONDS: 30$' "$WORKFLOW" || fail "ios.yml does not set DUO_LAUNCH_KILL_GRACE_SECONDS: 30"
  grep -qE '^ +DUO_LAUNCH_MAX_RECOVERIES: 1$' "$WORKFLOW" || fail "ios.yml does not set DUO_LAUNCH_MAX_RECOVERIES: 1"
fi

# 6. Bad variables fail loudly.
set +e
DUO_LAUNCH_HANG_SECONDS=abc "$WATCHDOG" --udid U -- true >/dev/null 2>&1; bad=$?
"$WATCHDOG" -- true >/dev/null 2>&1; nousage=$?
set -e
[[ $bad -eq 2 && $nousage -eq 2 ]] || fail "usage errors exited $bad / $nousage"

# 6b. A fake clock that is missing, empty, or not a whole number exits 2
# before any arithmetic on the file. The valid clock used above stays put.
set +e
clock_bad=$(env DUO_LAUNCH_FAKE_CLOCK="$tmp/clock-missing" "$WATCHDOG" --udid U -- true 2>&1); clock_missing=$?
: > "$tmp/clock-empty"
clock_bad_empty=$(env DUO_LAUNCH_FAKE_CLOCK="$tmp/clock-empty" "$WATCHDOG" --udid U -- true 2>&1); clock_empty=$?
echo '12 seconds' > "$tmp/clock-words"
clock_bad_nan=$(env DUO_LAUNCH_FAKE_CLOCK="$tmp/clock-words" "$WATCHDOG" --udid U -- true 2>&1); clock_nan=$?
set -e
[[ $clock_missing -eq 2 ]] || fail "missing fake clock exited $clock_missing: $clock_bad"
[[ $clock_bad == *'file is missing'* ]] || fail "missing fake clock did not say so: $clock_bad"
[[ $clock_empty -eq 2 ]] || fail "empty fake clock exited $clock_empty: $clock_bad_empty"
[[ $clock_bad_empty == *'file is empty'* ]] || fail "empty fake clock did not say so: $clock_bad_empty"
[[ $clock_nan -eq 2 ]] || fail "non-numeric fake clock exited $clock_nan: $clock_bad_nan"
[[ $clock_bad_nan == *'not a whole number'* ]] || fail "non-numeric fake clock did not say so: $clock_bad_nan"
[[ $clock_bad != *'syntax error'* && $clock_bad_empty != *'syntax error'* && $clock_bad_nan != *'syntax error'* ]] \
  || fail "bad fake clock reached arithmetic"

# 7. End to end through the retry script: the stuck launch is killed, only that test is rerun
#    once (-only-testing), and the job ends green. State file shared by both runs.
require_fake_clock
printf 'CASE e2e\n' >&2
e2e_t0=$SECONDS
: > "$tmp/count"; : > "$tmp/calls"; : > "$tmp/sim"; rm -f "$tmp/killed" "$tmp/e2e-state"
set +e
e2e=$(env MODES="hang,healthy" PATH="$PATH" COUNT="$tmp/count" CALLS="$tmp/calls" PIDFILE="$tmp/pid" SIM_CALLS="$tmp/sim" KILLED="$tmp/killed" FAKE_WAIT="$FAKE_WAIT" \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
  "$RETRY" -- "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/e2e-state" -- "$tmp/fake-xcodebuild" -scheme X)
e2e_code=$?
set -e
printf 'CASE e2e done %ss exit %s\n' "$((SECONDS - e2e_t0))" "$e2e_code" >&2
[[ $e2e_code -eq 0 ]] || fail "end to end exited $e2e_code: $e2e"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "end to end ran xcodebuild $(wc -l < "$tmp/count") times, want 2"
grep -qx -- "-only-testing:$TEST_ID" "$tmp/calls" || fail "rerun was not narrowed to the killed test"
[[ $(grep -c -- '-only-testing' "$tmp/calls") -eq 1 ]] || fail "rerun narrowed to more than the killed test"
[[ $e2e == *'::warning::Retrying UI tests after a simulator launch hang'* || $e2e == *'::warning::Retrying UI tests after'* ]] || fail "no retry warning: $e2e"

# 7b. End to end, the hang repeats in the rerun: second hang fails fast, exit 124, not retried again.
require_fake_clock
printf 'CASE e2e-repeat\n' >&2
e2e2_t0=$SECONDS
: > "$tmp/count"; : > "$tmp/calls"; : > "$tmp/sim"; rm -f "$tmp/killed" "$tmp/e2e-state2"
set +e
e2e2=$(env MODES="hang,stuck" PATH="$PATH" COUNT="$tmp/count" CALLS="$tmp/calls" PIDFILE="$tmp/pid" SIM_CALLS="$tmp/sim" KILLED="$tmp/killed" FAKE_WAIT="$FAKE_WAIT" \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
  "$RETRY" -- "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/e2e-state2" -- "$tmp/fake-xcodebuild" -scheme X)
e2e2_code=$?
set -e
printf 'CASE e2e-repeat done %ss exit %s\n' "$((SECONDS - e2e2_t0))" "$e2e2_code" >&2
[[ $e2e2_code -eq 124 ]] || fail "repeated hang exited $e2e2_code, want 124"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "repeated hang ran xcodebuild $(wc -l < "$tmp/count") times, want 2"
[[ $e2e2 == *'::error::Duo UI launch watchdog'* ]] || fail "repeated hang printed no ::error::"
! kill -0 "$(cat "$tmp/pid")" 2>/dev/null || fail "fake xcodebuild survived the second hang"



# Command already exited when the grace timer would fire: the parent waits on
# the skip-file handshake (not a sleep race) so the monitor actually reaches
# the fail-fast / cmd_alive skip and records it. Keep 65, not 124.
# Production DUO_LAUNCH_GRACE_SKIP_FILE is unset (no wait).
require_fake_clock
printf 'CASE grace-skip\n' >&2
k0_t0=$SECONDS
: > "$tmp/count"; : > "$tmp/calls"; : > "$tmp/sim"; rm -f "$tmp/killed" "$tmp/grace_skip"
set +e
k0=$(env DUO_LAUNCH_GRACE_SKIP_FILE="$tmp/grace_skip" PATH="$PATH" MODES=hangz COUNT="$tmp/count" CALLS="$tmp/calls" PIDFILE="$tmp/pid" SIM_CALLS="$tmp/sim" KILLED="$tmp/killed" FAKE_WAIT="$FAKE_WAIT" \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-k0" -- "$tmp/fake-xcodebuild" -scheme X)
k0_code=$?
set -e
printf 'CASE grace-skip done %ss exit %s\n' "$((SECONDS - k0_t0))" "$k0_code" >&2
[[ $k0_code -eq 65 ]] || fail "kill -0 path (command already exited) exited $k0_code, want 65"
[[ $k0 != *'::error::'* ]] || fail "kill -0 path printed ::error:: after a natural 65"
[[ $k0 == *'AERODJ-LAUNCH-WATCHDOG: killed the app after'* ]] || fail "kill -0 path did not recover"
[[ $k0 == *'AERODJ-LAUNCH-WATCHDOG: skip fail-fast, command already exited'* ]] || fail "kill -0 path did not take the grace skip"
[[ -f $tmp/grace_skip ]] || fail "kill -0 path did not write the grace skip file"


# Killed log copier + a command that still exits 0: fail closed (logs lost).
# Production DUO_LAUNCH_KILL_COPIER_SECONDS is unset.
require_fake_clock
printf 'CASE copier-exit-0\n' >&2
cop0_t0=$SECONDS
set +e
# The reap loop used to count sleeps after the copier was already Killed,
# and this case had no alarm, so the Duo step died with no FAIL line
# (iOS run 48704347286, job 149712548479). 180s is only the hang guard.
cop0=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sh -c 'echo hello; while :; do :; done')
cop0_code=$?
set -e
printf 'CASE copier-exit-0 done %ss exit %s\n' "$((SECONDS - cop0_t0))" "$cop0_code" >&2
[[ $cop0_code -ne 142 ]] || fail "copier-exit-0 hung until the 180s alarm"
[[ $cop0_code -ne 0 ]] || fail "killed copier + exit 0 exited $cop0_code, want non-zero"
[[ $cop0 == *'::error::ui-launch-watchdog: command log was lost'* ]] || fail "killed copier + exit 0 printed no ::error::"


# Infinite writer + dead copier must not hang, even if SIGPIPE is ignored
# (the hosted runner can start the step with SIG_IGN; trap - PIPE is then
# a no-op). The watchdog must kill the command itself. Bound the invocation
# so a hang cannot stall the suite.
require_fake_clock
printf 'CASE infinite-writer\n' >&2
inf_t0=$SECONDS
set +e
inf=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sh -c 'while :; do echo line; done')
inf_code=$?
set -e
printf 'CASE infinite-writer done %ss exit %s\n' "$((SECONDS - inf_t0))" "$inf_code" >&2
[[ $inf_code -ne 142 ]] || fail "infinite-writer hung until the 180s alarm"
[[ $inf_code -ne 0 ]] || fail "infinite writer exited 0 after a dead copier"
[[ $inf == *'::error::ui-launch-watchdog: command log was lost'* ]] || fail "infinite writer printed no ::error::"

# Copier wait status after a natural command exit (Sentinel nit on #752
# at 3199f5c7). 1 and 126 must fail closed even when the command already
# exited 0. 0 (clean EOF) and 127 (bash wait on an already-reaped copier)
# must stay passing. The hook makes the copier exit only after stdin EOF,
# so this is "just as the command exits", not a mid-run kill.
assert_copier_exit() {
  local st=$1 want=$2
  DUO_LAUNCH_COPIER_EXIT="$st"
  export DUO_LAUNCH_COPIER_EXIT
  run_wd healthy
  unset DUO_LAUNCH_COPIER_EXIT
  if [[ $want = fail ]]; then
    [[ $code -ne 0 ]] || fail "copier exit $st + command 0 exited $code, want non-zero"
    [[ $out == *'::error::ui-launch-watchdog: command log was lost'* ]] \
      || fail "copier exit $st + command 0 printed no ::error::"
  else
    [[ $code -eq 0 ]] || fail "copier exit $st + command 0 exited $code, want 0"
    [[ $out != *'::error::ui-launch-watchdog: command log was lost'* ]] \
      || fail "copier exit $st + command 0 printed ::error::"
    [[ $out == *"passed (1.700 seconds)"* ]] \
      || fail "copier exit $st swallowed healthy output"
  fi
}
assert_copier_exit 1 fail
assert_copier_exit 126 fail
assert_copier_exit 0 pass
assert_copier_exit 127 pass

# Natural EOF while ps reports Z. macOS kill -0 is still true for that
# unreaped zombie, and under the fake clock cmd_alive used to treat it as
# live, so a healthy exit printed "command log was lost". State Z is gone.
# The command traps TERM so the group stop after a true EOF is exit 0.
printf 'CASE zombie-eof\n' >&2
zom_t0=$SECONDS
set +e
zom=$(env PATH="$PATH" DUO_LAUNCH_PS_ZOMBIE=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- bash -c 'trap "exit 0" TERM; printf "%s\n" zombie-natural; exec >/dev/null 2>&1; sleep 30')
zom_code=$?
set -e
printf 'CASE zombie-eof done %ss exit %s\n' "$((SECONDS - zom_t0))" "$zom_code" >&2
[[ $zom_code -eq 0 ]] || fail "zombie ps state flagged a natural EOF: exited $zom_code, want 0"
[[ $zom != *'::error::ui-launch-watchdog: command log was lost'* ]] \
  || fail "zombie ps state flagged a natural EOF: command log was lost"
[[ $zom == *zombie-natural* ]] || fail "zombie ps state swallowed output"

# Already-nonzero command status is kept when the copier fails.
set +e
c65=$(env PATH="$PATH" DUO_LAUNCH_COPIER_EXIT=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sh -c 'echo keep-65; exit 65')
c65_code=$?
set -e
[[ $c65_code -eq 65 ]] || fail "copier exit 1 + command 65 exited $c65_code, want 65"
[[ $c65 == *'::error::ui-launch-watchdog: command log was lost'* ]] \
  || fail "copier exit 1 + command 65 printed no ::error::"
[[ $c65 == *keep-65* ]] || fail "copier exit 1 + command 65 swallowed output"

# A non-writing member of the command group must not survive the leader.
# `sleep 300 & exec yes` (#758): yes is the leader (SIGPIPE or the group
# kill), sleep is reparented once the leader is gone, and pkill -P cannot
# see it. It holds the log fifo unless stop_command_tree runs when
# cmd_alive is already false (copier gone, or recovery already ended).
sleep_pidfile=$tmp/sleep300.pid
rm -f "$sleep_pidfile"
require_fake_clock
printf 'CASE nested-sleep\n' >&2
nest_t0=$SECONDS
# shellcheck disable=SC2016 # $1 is the inner sh -c parameter
nest_sh='sleep 300 & echo $! > "$1"; exec yes'
set +e
nest=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sh -c "$nest_sh" sh "$sleep_pidfile")
nest_code=$?
set -e
printf 'CASE nested-sleep done %ss exit %s\n' "$((SECONDS - nest_t0))" "$nest_code" >&2
nest_pid=$(tr -d ' \n' < "$sleep_pidfile" 2>/dev/null || true)
if [[ -z $nest_pid ]]; then
  fail "non-writing group member never started"
fi
if kill -0 "$nest_pid" 2>/dev/null; then
  case $(ps -o state= -p "$nest_pid" 2>/dev/null) in
    *Z*) ;;
    *)
      kill -KILL "$nest_pid" 2>/dev/null || true
      fail "non-writing group member $nest_pid still running after the watchdog returned"
      ;;
  esac
fi
[[ $nest_code -ne 0 ]] || fail "non-writing group member run exited 0, want non-zero"
[[ $nest == *'::error::ui-launch-watchdog: command log was lost'* ]] || fail "non-writing group member printed no ::error::"

# A leftover grandchild (e.g. xctest) that ignores TERM and keeps writing
# must not survive copier-death or fail-fast (Nova's #752 nit on 3199f5c7).
# `pkill -P` would miss it once it is reparented; the process-group kill
# must still reap it so it cannot hold the log fifo open.
pid_gone() {
  local pid=$1
  [[ -n $pid ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 0
  case $(ps -o state= -p "$pid" 2>/dev/null) in
    *Z*) return 0 ;;
  esac
  return 1
}
reap_gc() {
  local pid=$1
  [[ -n $pid ]] || return 0
  pid_gone "$pid" && return 0
  kill -KILL "$pid" 2>/dev/null || true
}
assert_gc_gone() {
  local label=$1 pid=$2
  if [[ -z $pid ]]; then
    fail "$label: grandchild pid file was empty (grandchild never started)"
  fi
  if ! pid_gone "$pid"; then
    reap_gc "$pid"
    fail "$label: grandchild $pid still running after the watchdog returned"
  fi
}
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup_leftovers() {
  local f
  for f in "$tmp/gc-cop.pid" "$tmp/gc-ff.pid"; do
    if [[ -s $f ]]; then
      kill -KILL "$(tr -d " \n" < "$f")" 2>/dev/null || true
    fi
  done
  # The pgid-eperm-reparented-live child, only while it is still that perl.
  if [[ -s $tmp/rp-live.pid ]]; then
    rp=$(tr -dc '0-9' < "$tmp/rp-live.pid")
    if [[ -n $rp ]]; then
      case $(ps -o args= -p "$rp" 2>/dev/null) in
        *'sleep 300'*) kill -KILL "$rp" 2>/dev/null || true ;;
      esac
    fi
  fi
  if [[ -n ${sleep_pidfile:-} && -s ${sleep_pidfile:-} ]]; then
    kill -KILL "$(tr -d " \n" < "$sleep_pidfile")" 2>/dev/null || true
  fi
  kill_sleep_300
  rm -rf "$tmp"
}
trap cleanup_leftovers EXIT

cat > "$tmp/gc-writer.sh" << 'EOF'
#!/usr/bin/env bash
set -u
gcfile=$1
mode=${2:-write}
# Mid-process forks the grandchild and exits, so the grandchild is
# reparented (ppid is not the command) but stays in the command's
# process group. It ignores TERM and keeps writing to stdout.
perl -e '
  my $pidfile = $ARGV[0];
  defined(my $mid = fork) or exit 1;
  if ($mid == 0) {
    defined(my $gc = fork) or exit 1;
    if ($gc == 0) {
      $SIG{TERM} = "IGNORE";
      if (open my $f, ">", $pidfile) { print $f "$$\n"; close $f; }
      select STDOUT; $| = 1;
      while (1) { print "grandchild-write\n"; select(undef, undef, undef, 0.05); }
    }
    exit 0;
  }
  waitpid $mid, 0;
' "$gcfile"
# Do not enter the parent loop until the grandchild is up, so the
# watchdog cannot finish before the pid file exists.
i=0
while [[ ! -s $gcfile && $i -lt 100 ]]; do
  sleep 0.02
  i=$((i + 1))
done
[[ -s $gcfile ]] || exit 2
if [[ $mode == stuck ]]; then
  echo "Test Case '-[AeroDJUITests.ArrangementPaneTests testAccessibilitySizeAtTheDuoIsNotTheArrangement]' started."
  echo "    t =     0.19s     Launch com.aerodj.app"
  while :; do sleep 0.1; done
else
  while :; do echo parent-write; sleep 0.05; done
fi
EOF
chmod +x "$tmp/gc-writer.sh"

# Copier-death path: kill the copier, then the group, including the
# reparented grandchild. Bound the invocation so a hang cannot stall
# the suite. Test KILL_WAIT stays 0 (KILL follows TERM immediately).
rm -f "$tmp/gc-cop.pid"
set +e
gccop_start=$(date +%s)
gccop=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/gc-writer.sh" "$tmp/gc-cop.pid" write)
gccop_code=$?
gccop_elapsed=$(( $(date +%s) - gccop_start ))
set -e
gc_cop_pid=$(tr -d ' \n' < "$tmp/gc-cop.pid" 2>/dev/null || true)
if [[ $gccop_code -eq 0 ]]; then
  reap_gc "$gc_cop_pid"
  fail "copier-death grandchild exited 0 after a dead copier"
fi
if [[ $gccop != *'::error::ui-launch-watchdog: command log was lost'* ]]; then
  reap_gc "$gc_cop_pid"
  fail "copier-death grandchild printed no ::error::"
fi
assert_gc_gone "copier-death" "$gc_cop_pid"

# ps -ax never returns (DUO_LAUNCH_PS_BLOCK sleeps 120s). ps_bounded kills
# that scan at 2s, and stop_lost_logger's alarm-2 reader takes the same
# 2s, so restoring `if group_has_live` does not reach this alarm: the
# case also fails if stop calls ps -ax at all. A scan that is waited out
# (sleep in front of ps_bounded, the a8a294af shape without the cap)
# still trips the alarm. A grandchild ignores TERM and holds the fifo.
printf 'CASE wedged-ps-ax-grandchild\n' >&2
rm -f "$tmp/gc-ax.pid" "$tmp/ps-ax.log"
mkdir -p "$tmp/axbin"
cat > "$tmp/axbin/ps" << EOF
#!/usr/bin/env bash
if [[ \$* == *ax* ]]; then
  echo "\$*" >> "$tmp/ps-ax.log"
fi
exec "$tmp/bin/ps" "\$@"
EOF
chmod +x "$tmp/axbin/ps"
set +e
ax_start=$(date +%s)
ax=$(env PATH="$tmp/axbin:$PATH" DUO_LAUNCH_PS_BLOCK=1 \
  DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/gc-writer.sh" "$tmp/gc-ax.pid" write)
ax_code=$?
set -e
ax_elapsed=$(( $(date +%s) - ax_start ))
printf 'CASE wedged-ps-ax-grandchild done %ss exit %s\n' "$ax_elapsed" "$ax_code" >&2
gc_ax_pid=$(tr -d ' \n' < "$tmp/gc-ax.pid" 2>/dev/null || true)
if [[ -s $tmp/ps-ax.log ]]; then
  reap_gc "$gc_ax_pid"
  fail "wedged-ps-ax stop called ps -ax: $(tr '\n' ' ' < "$tmp/ps-ax.log")"
fi
if [[ $ax_code -eq 0 ]]; then
  reap_gc "$gc_ax_pid"
  fail "wedged-ps-ax grandchild exited 0 after a dead copier"
fi
if [[ $ax != *'::error::ui-launch-watchdog: command log was lost'* ]]; then
  reap_gc "$gc_ax_pid"
  fail "wedged-ps-ax grandchild printed no ::error::"
fi
assert_gc_gone "wedged-ps-ax" "$gc_ax_pid"

# TERM already cleared the group. KILL must be ESRCH, not ::error, and
# wait_kill must not run. The proof is the line wait_kill prints, not wall
# time: iOS run 48285078140 logged this case at 8s with exit 0 and no
# ::error, which is ps_bounded's 2s cap and the monitor poll, not the 3s
# sleep. Alarm 20 still fails a hang. Exit stays 0.
printf 'CASE term-clears-group\n' >&2
tcg_start=$(date +%s)
set +e
tcg=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=3 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
tcg_code=$?
set -e
tcg_elapsed=$(( $(date +%s) - tcg_start ))
printf 'CASE term-clears-group done %ss exit %s\n' "$tcg_elapsed" "$tcg_code" >&2
[[ $tcg_code -eq 0 ]] || fail "TERM-cleared group exited $tcg_code, want 0"
[[ $tcg != *'::error::'* ]] || fail "TERM-cleared group printed ::error::"
[[ $tcg != *"ui-launch-watchdog: waiting "* ]] \
  || fail "TERM-cleared group paid wait_kill"

# Fail-fast path: recoveries already used, stuck Launch, grandchild
# ignores TERM and keeps writing. Expect exit 124 and a dead grandchild.
rm -f "$tmp/gc-ff.pid"
echo 1 > "$tmp/state-gc-ff"
printf 'CASE fail-fast-grandchild\n' >&2
set +e
gcff_start=$(date +%s)
gcff=$(env PATH="$PATH" \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID --state-file "$tmp/state-gc-ff" -- \
  "$tmp/gc-writer.sh" "$tmp/gc-ff.pid" stuck)
gcff_code=$?
gcff_elapsed=$(( $(date +%s) - gcff_start ))
set -e
gc_ff_pid=$(tr -d ' \n' < "$tmp/gc-ff.pid" 2>/dev/null || true)
if [[ $gcff_code -ne 124 ]]; then
  reap_gc "$gc_ff_pid"
  fail "fail-fast grandchild exited $gcff_code, want 124"
fi
if [[ $gcff != *'::error::Duo UI launch watchdog: launch stuck'* ]]; then
  reap_gc "$gc_ff_pid"
  fail "fail-fast grandchild printed no stuck ::error::"
fi
if [[ $gcff != *AERODJ-LAUNCH-WATCHDOG-FAILFAST* ]]; then
  reap_gc "$gc_ff_pid"
  fail "fail-fast grandchild printed no FAILFAST marker"
fi
assert_gc_gone "fail-fast" "$gc_ff_pid"

# A lost command status must fail closed, not become a green run (Sentinel
# on #752 at dae298be). The hook only corrupts the status file after the
# wrapped command; `true` would have been exit 0 if we defaulted to 0.
assert_lost_status() {
  local kind=$1
  set +e
  lost=$(env DUO_RETRY_LOST_STATUS="$kind" "$RETRY" -- true)
  lost_code=$?
  set -e
  [[ $lost_code -ne 0 ]] || fail "lost status ($kind) exited $lost_code, want non-zero"
  [[ $lost == *'::error::ui-launch-timeout-retry: command status was lost'* ]] \
    || fail "lost status ($kind) printed no ::error::: $lost"
}
assert_lost_status empty
assert_lost_status missing
assert_lost_status non-numeric

# Pid-only and pgid kills refuse a target that is not an integer above 1,
# and both pass -- before the target (Sentinel on #757, review 6235067292).
# The forced target is "bogus", so a reverted check's kill does not signal
# pid 1 or process group 0. The command is still alive when the copier
# dies, which is what reaches the kill. The skip line is the pass.
grep -q 'kill "-$sig" -- "$target"' "$WATCHDOG" \
  || fail "signal_checked does not pass -- before the kill target"
printf 'CASE signal-pid\n' >&2
sigpid_t0=$SECONDS
rm -f "$tmp/signal-pid-ps.log"
set +e
sigpid=$(env PATH="$PATH" \
  DUO_LAUNCH_FORCE_SIGNAL_PID=bogus \
  DUO_LAUNCH_PS_LOG="$tmp/signal-pid-ps.log" \
  DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sleep 5 2>&1)
sigpid_code=$?
set -e
printf 'CASE signal-pid done %ss exit %s\n' "$((SECONDS - sigpid_t0))" "$sigpid_code" >&2
[[ $sigpid == *'ui-launch-watchdog: skip TERM (pid), target is not a pid above 1 (bogus)'* ]] \
  || fail "pid-only kill signalled a target that is not above 1"
[[ $sigpid != *'kill: '* ]] || fail "pid-only kill tried to signal bogus"
[[ $sigpid_code -ne 142 ]] || fail "pid-only kill exited 142 before the skip was recorded"
[[ ! -s $tmp/signal-pid-ps.log ]] \
  || fail "pid-only kill called ps ($(wc -l < "$tmp/signal-pid-ps.log") times) before refusing a non-pid"
printf 'CASE signal-pgid\n' >&2
sigpg_t0=$SECONDS
rm -f "$tmp/signal-pgid-ps.log"
set +e
sigpg=$(env PATH="$PATH" \
  DUO_LAUNCH_FORCE_SIGNAL_PGID=bogus \
  DUO_LAUNCH_PS_LOG="$tmp/signal-pgid-ps.log" \
  DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- sleep 5 2>&1)
sigpg_code=$?
set -e
printf 'CASE signal-pgid done %ss exit %s\n' "$((SECONDS - sigpg_t0))" "$sigpg_code" >&2
[[ $sigpg == *'ui-launch-watchdog: skip TERM (pgid), target is not a pid above 1 (bogus)'* ]] \
  || fail "pgid kill signalled a target that is not above 1"
[[ $sigpg != *'kill: '* ]] || fail "pgid kill tried to signal bogus"
[[ $sigpg_code -ne 142 ]] || fail "pgid kill exited 142 before the skip was recorded"
[[ ! -s $tmp/signal-pgid-ps.log ]] \
  || fail "pgid kill called ps ($(wc -l < "$tmp/signal-pgid-ps.log") times) before refusing a non-pid"

# After the final wait, cmd_pid is cleared so a late INT/TERM cannot signal
# a reused pid. The hook file is written after that clear.
printf 'CASE cmd-pid-cleared\n' >&2
rm -f "$tmp/after-pid"
set +e
env PATH="$PATH" DUO_LAUNCH_AFTER_WAIT_PID="$tmp/after-pid" \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- true >/dev/null
cleared_code=$?
set -e
[[ $cleared_code -eq 0 ]] || fail "clear-cmd_pid run exited $cleared_code, want 0"
[[ -f $tmp/after-pid ]] || fail "cmd_pid was not recorded after the final wait"
[[ ! -s $tmp/after-pid ]] || fail "cmd_pid still set after the final wait: $(cat "$tmp/after-pid")"

# The three hooks above (signal-pid, signal-pgid, cmd-pid-cleared) run with
# the fake clock and must still take effect. Without the clock they are
# ignored: one skip line, and the real kill target / no pid file.
# A reverted gate honors FORCE_SIGNAL_*=bogus, does not signal the sleep,
# and the exit is not a signal death.
skip_count() {
  printf '%s\n' "$1" | grep -c -F "$2" || true
}
# The command must outlive a late kill, so it does not end on a timer it
# races. It used to be sleep 8. The copier dies at 1s and the watchdog then
# TERMs the real sleep, which exits 143. On a slow hosted Mac the kill can
# land after 8s: sleep 8 has already exited 0 on its own, the lost log turns
# that into exit 1, and the case read "exited 1" (iOS run 49514254255, Duo
# job 152438686492: 34s, exit 1; the same case was 4s, exit 143 on run
# 49510597789, job 152424088772). 300s is only a backstop: a watchdog that
# never kills it (a reverted gate honors FORCE_SIGNAL_PID=bogus and signals
# nothing) still fails here with exit 1, but not at a time a slow host can
# reach before the kill.
printf 'CASE force-pid-no-clock\n' >&2
fpid_t0=$SECONDS
set +e
fpid=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_FORCE_SIGNAL_PID=bogus \
  DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/force-sleep-cmd.sh" 2>&1)
fpid_code=$?
set -e
printf 'CASE force-pid-no-clock done %ss exit %s\n' "$((SECONDS - fpid_t0))" "$fpid_code" >&2
[[ $fpid_code -gt 128 ]] \
  || fail "FORCE_SIGNAL_PID was honored without the fake clock: exited $fpid_code"
[[ $(skip_count "$fpid" 'ui-launch-watchdog: skip DUO_LAUNCH_FORCE_SIGNAL_PID, fake clock is unset') -eq 1 ]] \
  || fail "FORCE_SIGNAL_PID was honored without the fake clock"
[[ $fpid != *'not a pid above 1 (bogus)'* ]] \
  || fail "FORCE_SIGNAL_PID was honored without the fake clock"

# ps exits immediately but a grandchild keeps the command-substitution
# stdout pipe open. The 2s cap must still return. Alarm 8; a pipe held
# open waits out the sleep and the alarm (exit 142).
printf 'CASE ps-orphan-stdout\n' >&2
orph_t0=$SECONDS
set +e
orph=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_PS_ORPHAN=1 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
orph_code=$?
set -e
orph_elapsed=$((SECONDS - orph_t0))
printf 'CASE ps-orphan-stdout done %ss exit %s\n' "$orph_elapsed" "$orph_code" >&2
[[ $orph_code -ne 142 ]] \
  || fail "ps orphan held the command substitution open (${orph_elapsed}s exit $orph_code)"

# Same backstop as force-pid-no-clock: the command is sleep 300 instead of
# sleep 8, so a slow host cannot let it exit 0 on its own before the kill.
# A reverted gate that honors FORCE_SIGNAL_PGID=bogus still fails here.
printf 'CASE force-pgid-no-clock\n' >&2
fpg_t0=$SECONDS
set +e
fpg=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_FORCE_SIGNAL_PGID=bogus \
  DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/force-sleep-cmd.sh" 2>&1)
fpg_code=$?
set -e
printf 'CASE force-pgid-no-clock done %ss exit %s\n' "$((SECONDS - fpg_t0))" "$fpg_code" >&2
[[ $fpg_code -gt 128 ]] \
  || fail "FORCE_SIGNAL_PGID was honored without the fake clock: exited $fpg_code"
[[ $(skip_count "$fpg" 'ui-launch-watchdog: skip DUO_LAUNCH_FORCE_SIGNAL_PGID, fake clock is unset') -eq 1 ]] \
  || fail "FORCE_SIGNAL_PGID was honored without the fake clock"
[[ $fpg != *'not a pid above 1 (bogus)'* ]] \
  || fail "FORCE_SIGNAL_PGID was honored without the fake clock"

printf 'CASE after-wait-no-clock\n' >&2
rm -f "$tmp/after-pid-noclock"
set +e
anoc=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_AFTER_WAIT_PID="$tmp/after-pid-noclock" \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
anoc_code=$?
set -e
[[ $anoc_code -eq 0 ]] || fail "AFTER_WAIT_PID was honored without the fake clock: exited $anoc_code"
[[ $(skip_count "$anoc" 'ui-launch-watchdog: skip DUO_LAUNCH_AFTER_WAIT_PID, fake clock is unset') -eq 1 ]] \
  || fail "AFTER_WAIT_PID was honored without the fake clock"
[[ ! -e $tmp/after-pid-noclock ]] \
  || fail "AFTER_WAIT_PID was honored without the fake clock"

# macOS bash 3.2: kill -0 stays true for an unreaped zombie, and a wedged
# ps makes cmd_alive stay true, so the parent reap loop never reached wait
# (Echo on #776, the kill -0 loop). Linux bash reaps in its SIGCHLD handler,
# so kill -0 already fails and the unfixed loop would not hang here.
# DUO_LAUNCH_REAP_HOLD is that pair. The command has already exited; without
# the 2s deadline the loop never continues, and with it wait still returns 0.
printf 'CASE reap-deadline\n' >&2
rm -f "$tmp/reap-deadline.slept" "$tmp/reap-deadline.pid"
reap_t0=$SECONDS
set +e
reap=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_REAP_HOLD=1 \
  DUO_LAUNCH_SLEEPER_MARK="$tmp/reap-deadline.slept" \
  DUO_LAUNCH_SLEEPER_PID="$tmp/reap-deadline.pid" \
  DUO_LAUNCH_SLEEPER_SECONDS=30 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/reap-exit-leave-sleeper.sh" 2>&1)
reap_code=$?
set -e
reap_elapsed=$((SECONDS - reap_t0))
printf 'CASE reap-deadline done %ss exit %s\n' "$reap_elapsed" "$reap_code" >&2
[[ ! -e $tmp/reap-deadline.slept ]] \
  || fail "reap deadline sleep finished; the group was not killed"
assert_sleeper_dead "$tmp/reap-deadline.pid" "reap deadline"
[[ $reap_code -eq 0 ]] || fail "reap deadline exited $reap_code, want 0"
[[ $(skip_count "$reap" 'ui-launch-watchdog: zombie reap loop hit the 2s monotonic deadline; continuing') -eq 1 ]] \
  || fail "reap deadline diagnostic missing"

# Same case with every ps taking the 2s cap, and kill -0 staying true
# after the leader has exited (macOS unreaped zombie). The deadline has
# to bound the loop: another state or pgid ps after it is a 2s cap, and
# the monitor repeats that cap while it still looks alive. Duo job
# 148850286354: 17s, exit 142, alarm 12. The bound and the alarm stay.
printf 'CASE reap-deadline-slow-ps\n' >&2
rm -f "$tmp/reap-slow.slept" "$tmp/reap-slow.pid"
reapslow_t0=$SECONDS
set +e
reapslow=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" DUO_LAUNCH_REAP_HOLD=1 DUO_LAUNCH_PS_SLOW=1 DUO_LAUNCH_MAC_ZOMBIE=1 \
  DUO_LAUNCH_SLEEPER_MARK="$tmp/reap-slow.slept" \
  DUO_LAUNCH_SLEEPER_PID="$tmp/reap-slow.pid" \
  DUO_LAUNCH_SLEEPER_SECONDS=30 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/reap-exit-leave-sleeper.sh" 2>&1)
reapslow_code=$?
set -e
reapslow_elapsed=$((SECONDS - reapslow_t0))
printf 'CASE reap-deadline-slow-ps done %ss exit %s\n' "$reapslow_elapsed" "$reapslow_code" >&2
[[ ! -e $tmp/reap-slow.slept ]] \
  || fail "slow-ps reap deadline sleep finished; the group was not killed"
assert_sleeper_dead "$tmp/reap-slow.pid" "slow-ps reap deadline"
[[ $reapslow_code -eq 0 ]] || fail "slow-ps reap deadline exited $reapslow_code, want 0"
[[ $(skip_count "$reapslow" 'ui-launch-watchdog: zombie reap loop hit the 2s monotonic deadline; continuing') -eq 1 ]] \
  || fail "slow-ps reap deadline diagnostic missing"

# The deadline must not fire while the leader is still running. Copier dies
# at 4s, after the 2s bound, during sleep 30. The loop has to keep the
# kill -0 poll, take the lost-log path, and kill the command (exit > 128).
# Without the fake_cmd_gone gate the loop breaks at 2s and wait sits out
# the sleep (or the outer alarm). The command sleeps 180s, then writes a
# mark. A missed kill leaves that mark. The 240s alarm is only a hang
# guard past the sleep. A pass is a signal death after the 4s copier
# kill, and no mark. Wall upper bounds do not survive a 10x host:
# this case is ~6s here, and < 28 failed a correct kill once ps was late
# (job 148994228707 was the missed-kill hang at 28s; a slow pass is the
# same shape).
printf 'CASE reap-live-copier\n' >&2
rm -f "$tmp/live.slept"
live_t0=$SECONDS
set +e
# Alarm outlasts the 180s sleep so a missed kill writes the mark instead
# of dying at the alarm with the file still absent.
live=$(env \
  PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=4 \
  DUO_LAUNCH_FAKE_CLOCK="$DUO_LAUNCH_FAKE_CLOCK" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  DUO_LAUNCH_SLEEPER_PID="$tmp/live.pid" \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/mark-after-sleep" 180 "$tmp/live.slept" 2>&1)
live_code=$?
set -e
live_elapsed=$((SECONDS - live_t0))
printf 'CASE reap-live-copier done %ss exit %s\n' "$live_elapsed" "$live_code" >&2
[[ ! -e $tmp/live.slept ]] \
  || fail "live copier sleep finished; the command was not killed"
assert_sleeper_dead "$tmp/live.pid" "live copier"
[[ $live_code -gt 128 && $live_code -ne 142 ]] \
  || fail "live copier death exited $live_code, want a signal death"
live_ticks=$(printf '%s\n' "$live" | sed -n 's/.*copier kill after \([0-9][0-9]*\) fake ticks.*/\1/p' | head -1)
[[ -n $live_ticks && $live_ticks -ge 4 ]] \
  || fail "live copier kill was not after 4 fake ticks (${live_ticks:-missing})"
[[ $live == *'::error::ui-launch-watchdog: command log was lost'* ]] \
  || fail "live copier death missed the lost-log path"
[[ $live != *'2s monotonic deadline'* ]] \
  || fail "live command hit the reap deadline"

# macOS kill -0 stays true after the copier is killed, and the jobs row is
# already gone, so one empty state ps used to give up. The parent never
# stops sleep 180. The harness alarm is deferred across that wait and the
# case exits 142 well after the alarm (iOS run 48500722007, Duo job
# 148994228707, 28s). Same 4s kill. The alarm is the hang guard; the
# signal exit is the proof the sleep was not waited out.
printf 'CASE reap-live-copier-zombie\n' >&2
rm -f "$tmp/zlive.slept"
zlive_t0=$SECONDS
set +e
zlive=$(env \
  DUO_LAUNCH_SLEEPER_PID="$tmp/zlive.pid" \
  PATH="$PATH" DUO_LAUNCH_MAC_ZOMBIE=1 DUO_LAUNCH_KILL_COPIER_SECONDS=4 \
  DUO_LAUNCH_FAKE_CLOCK="$DUO_LAUNCH_FAKE_CLOCK" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/mark-after-sleep" 180 "$tmp/zlive.slept" 2>&1)
zlive_code=$?
set -e
zlive_elapsed=$((SECONDS - zlive_t0))
printf 'CASE reap-live-copier-zombie done %ss exit %s\n' "$zlive_elapsed" "$zlive_code" >&2
[[ ! -e $tmp/zlive.slept ]] \
  || fail "live copier zombie sleep finished; the command was not killed"
assert_sleeper_dead "$tmp/zlive.pid" "live copier zombie"
[[ $zlive_code -gt 128 && $zlive_code -ne 142 ]] \
  || fail "live copier death exited $zlive_code, want a signal death"
zlive_ticks=$(printf '%s\n' "$zlive" | sed -n 's/.*copier kill after \([0-9][0-9]*\) fake ticks.*/\1/p' | head -1)
[[ -n $zlive_ticks && $zlive_ticks -ge 4 ]] \
  || fail "live copier zombie kill was not after 4 fake ticks (${zlive_ticks:-missing})"
[[ $zlive == *'::error::ui-launch-watchdog: command log was lost'* ]] \
  || fail "live copier death missed the lost-log path"
[[ $zlive != *'2s monotonic deadline'* ]] \
  || fail "live command hit the reap deadline"

# The hook file is created while the copier is still alive, and the signal
# is delayed. reap_copier_if_dead must not wait on that live pid: bash 3.2
# wait blocks, and the step cap is what ends it (iOS run 48432768393,
# CASE postkill jump=4 never printed done). Alarm 8. A blocking wait dies
# here (exit 142) before the delayed kill.
printf 'CASE reap-copier-still-alive\n' >&2
rca_t0=$SECONDS
set +e
rca=$(env -u DUO_LAUNCH_FAKE_CLOCK -u DUO_LAUNCH_FAKE_CLOCK_ACK \
  PATH="$PATH" \
  DUO_LAUNCH_KILL_COPIER_SECONDS=0.2 \
  DUO_LAUNCH_COPIER_KILL_DELAY=30 \
  DUO_LAUNCH_HANG_SECONDS=120 \
  DUO_LAUNCH_KILL_GRACE_SECONDS=30 \
  DUO_LAUNCH_MAX_RECOVERIES=1 \
  DUO_LAUNCH_POLL_SECONDS=2 \
  DUO_LAUNCH_DIAG_SECONDS=20 \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS=60 \
  DUO_LAUNCH_KILL_WAIT_SECONDS=0 \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  "$WATCHDOG" --udid FAKE-UDID -- sleep 1 2>&1)
rca_code=$?
set -e
rca_elapsed=$((SECONDS - rca_t0))
printf 'CASE reap-copier-still-alive done %ss exit %s\n' "$rca_elapsed" "$rca_code" >&2
[[ $rca_code -ne 142 ]] \
  || fail "reap wait blocked on a live copier (${rca_elapsed}s exit $rca_code)"

# macOS kill on a process group reports EPERM ("Operation not permitted"),
# not ESRCH, when the group has already exited or only zombies are left.
# Duo job 153036709736 (PR #807, 5592b82c) logged "##[error]ui-launch-
# watchdog: TERM (pgid) -24311 failed: ... Operation not permitted" in CASE
# wedged-ps-ax-grandchild, which still exited 143. Linux reports ESRCH
# there, so DUO_LAUNCH_TEST_PGID_KILL_ERR=eperm makes every pgid TERM and
# KILL report EPERM without sending the signal.
#
# Already exited: the command is true, so no member of its group is left
# when the killed copier makes the watchdog signal the group. The EPERM is
# done, like ESRCH: no "(pgid) ... failed" line, and the lost-log exit 1.
printf 'CASE pgid-eperm-exited\n' >&2
pex_t0=$SECONDS
set +e
pex=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_TEST_PGID_KILL_ERR=eperm \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- true 2>&1)
pex_code=$?
set -e
printf 'CASE pgid-eperm-exited done %ss exit %s\n' "$((SECONDS - pex_t0))" "$pex_code" >&2
[[ $pex_code -eq 1 ]] || fail "pgid-eperm-exited exited $pex_code, want 1 (lost log)"
[[ $pex == *'::error::ui-launch-watchdog: command log was lost'* ]] \
  || fail "pgid-eperm-exited printed no lost-log ::error::"
[[ $pex != *'(pgid) '*' failed'* ]] \
  || fail "pgid-eperm-exited reported a group kill failure for a group that had exited"

# Re-parented member still live: the command exits 0 but leaves a child
# that ignores TERM, stays in the command's group and holds the log fifo.
# The hook sends nothing, so that child is still live when the group kill
# reports EPERM. That EPERM is a real failure and must still be reported.
printf 'CASE pgid-eperm-reparented-live\n' >&2
rm -f "$tmp/rp-live.pid"
cat > "$tmp/reparent-cmd.sh" << 'EOF'
#!/usr/bin/env bash
perl -e '
  my $f = $ARGV[0];
  defined(my $c = fork) or exit 1;
  if ($c == 0) {
    $SIG{TERM} = "IGNORE";
    sleep 300;
    exit 0;
  }
  if (open my $o, ">", $f) { print $o "$c\n"; close $o; }
  exit 0;
' "$1"
EOF
chmod +x "$tmp/reparent-cmd.sh"
prl_t0=$SECONDS
set +e
prl=$(env PATH="$PATH" DUO_LAUNCH_KILL_COPIER_SECONDS=1 \
  DUO_LAUNCH_TEST_PGID_KILL_ERR=eperm \
  DUO_LAUNCH_HANG_SECONDS="$DUO_LAUNCH_HANG_SECONDS" \
  DUO_LAUNCH_KILL_GRACE_SECONDS="$DUO_LAUNCH_KILL_GRACE_SECONDS" \
  DUO_LAUNCH_MAX_RECOVERIES="$DUO_LAUNCH_MAX_RECOVERIES" \
  DUO_LAUNCH_POLL_SECONDS="$DUO_LAUNCH_POLL_SECONDS" \
  DUO_LAUNCH_DIAG_SECONDS="$DUO_LAUNCH_DIAG_SECONDS" \
  DUO_LAUNCH_SIMCTL_BOUND_SECONDS="$DUO_LAUNCH_SIMCTL_BOUND_SECONDS" \
  DUO_LAUNCH_KILL_WAIT_SECONDS="$DUO_LAUNCH_KILL_WAIT_SECONDS" \
  DUO_LAUNCH_SIMCTL="${DUO_LAUNCH_SIMCTL:-}" \
  DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
  DUO_LAUNCH_FAKE_CLOCK_ACK= \
  "$WATCHDOG" --udid FAKE-UDID -- "$tmp/reparent-cmd.sh" "$tmp/rp-live.pid" 2>&1)
prl_code=$?
set -e
printf 'CASE pgid-eperm-reparented-live done %ss exit %s\n' "$((SECONDS - prl_t0))" "$prl_code" >&2
prl_pid=$(tr -dc '0-9' < "$tmp/rp-live.pid" 2>/dev/null || true)
if [[ -n $prl_pid ]]; then
  # Only while it is still that perl child, never a reused pid.
  case $(ps -o args= -p "$prl_pid" 2>/dev/null) in
    *'sleep 300'*) kill -KILL "$prl_pid" 2>/dev/null || true ;;
  esac
fi
[[ -n $prl_pid ]] || fail "pgid-eperm-reparented-live: child never started"
[[ $prl_code -ne 142 ]] || fail "pgid-eperm-reparented-live hung (exit 142)"
[[ $prl == *'pgid) '*" failed: "*"Operation not permitted"* ]] \
  || fail "pgid-eperm-reparented-live: EPERM with a live re-parented member was not reported"

echo "OK: UI launch watchdog script tests"
