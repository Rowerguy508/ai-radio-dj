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
  dump_captured nest "${nest:-}"
  exit 1
}

tmp=$(mktemp -d)
trap 'if [[ -n ${sleep_pidfile:-} && -s ${sleep_pidfile:-} ]]; then kill -KILL "$(tr -d " \n" < "$sleep_pidfile")" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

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
export PATH="$tmp/bin:$PATH"
# Cap on fake-clock ticks a command will ack while staying in Launch.
# Fail-fast is a handful of ticks; this only stops a leaked child.
FAKE_WAIT=$((DUO_LAUNCH_HANG_SECONDS + DUO_LAUNCH_KILL_GRACE_SECONDS + 20))
export FAKE_WAIT

cat > "$tmp/fake-simctl" << 'EOF2'
#!/usr/bin/env bash
# FAKE_SIMCTL_DELAY is the 1.2s stall repro. Unset, simctl returns at once.
# A 1s bound used to SIGALRM this process before KILLED was written.
if [[ -n ${FAKE_SIMCTL_DELAY:-} ]]; then
  sleep "$FAKE_SIMCTL_DELAY"
fi
# Handles every simctl subcommand the watchdog invokes:
#   spawn <udid> launchctl list  — launchctl diag line
#   terminate <udid> <bundle>    — recovery (writes KILLED)
#   shutdown <udid>              — fail-fast (no-op here)
echo "$*" >> "$SIM_CALLS"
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
ack() { clock_get > "$DUO_LAUNCH_FAKE_CLOCK_ACK"; }
hold_until() {
  local n=$1 seen cur count=0 spins=0
  seen=$(clock_get)
  echo "$seen" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
  while [[ $count -lt $n ]]; do
    cur=$(clock_get)
    if [[ $cur != "$seen" ]]; then
      seen=$cur
      count=$((count + 1))
      if [[ $count -ge $n ]]; then
        return 0
      fi
      echo "$seen" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
      spins=0
    else
      spins=$((spins + 1))
      [[ $spins -lt 800 ]] || return 1
      sleep 0.01
    fi
  done
}
wait_killed() {
  local cur spins=0
  while [[ ! -e $KILLED ]]; do
    cur=$(clock_get)
    echo "$cur" > "$DUO_LAUNCH_FAKE_CLOCK_ACK"
    spins=$((spins + 1))
    [[ $spins -lt 800 ]] || return 1
    sleep 0.01
  done
  ack
}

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
    DUO_LAUNCH_FAKE_CLOCK="${DUO_LAUNCH_FAKE_CLOCK:-}" \
    DUO_LAUNCH_FAKE_CLOCK_ACK="${DUO_LAUNCH_FAKE_CLOCK_ACK:-}" \
    FAKE_AFTER_KILL_SLEEP="${FAKE_AFTER_KILL_SLEEP:-}" \
    FAKE_POSTKILL_EXIT_AFTER="${FAKE_POSTKILL_EXIT_AFTER:-}" \
    FAKE_SPAWN_DELAY="${FAKE_SPAWN_DELAY:-}" \
    FAKE_TERMINATE_HOLD="${FAKE_TERMINATE_HOLD:-}" \
    FAKE_SIMCTL_DELAY="${FAKE_SIMCTL_DELAY:-}" \
    DUO_LAUNCH_CLOCK_JUMP_SECONDS="${DUO_LAUNCH_CLOCK_JUMP_SECONDS:-}" \
    SPAWN_PIDFILE="${SPAWN_PIDFILE:-}" \
    "$WATCHDOG" --udid FAKE-UDID "$@" -- "$tmp/fake-xcodebuild" -scheme X)
  code=$?
  set -e
  printf 'CASE %s done %ss exit %s\n' "$label" "$((SECONDS - t0))" "$code" >&2
}

# 1. Healthy run: output passes through, status 0, the simulator is never touched.
run_wd healthy
[[ $code -eq 0 ]] || fail "healthy run exited $code"
[[ $out == *"passed (1.700 seconds)"* ]] || fail "healthy output not passed through: $out"
[[ ! -s $tmp/sim ]] || fail "healthy run touched the simulator: $(cat "$tmp/sim")"
[[ $out != *WATCHDOG* ]] || fail "healthy run printed a watchdog line"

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
FAKE_SIMCTL_DELAY=1.2
case_label=simctl-delay
run_wd hang --state-file "$tmp/state-delay"
unset case_label FAKE_SIMCTL_DELAY
[[ $code -eq 65 ]] || fail "1.2s simctl delay exited $code, want 65"
[[ $out != *'::error::'* && $out != *FAILFAST* ]] || fail "1.2s simctl delay fail-fasted"

# 3f. simctl spawn that never exits. bounded() runs on the monitor, so
# pace() is not moving the injected clock, and a macOS zombie still answers
# kill -0. The wait has to end on its own (run 47777726925 job 146490189847
# sat here until the 5 minute step timeout, with no FAIL line).
# bounded() already kills when that clock has moved by its bound (the same
# number perl's alarm uses) or after 200 wall-clock yields. A plain
# `sleep 60` never moves the clock, so only the yields ended the wait:
# ~2s here, then 23s, 28s, and 36s on the Duo runner, against the 50s cap.
# Each yield below adds one second to the injected clock until that bound,
# then sleep 60 keeps the spawn from exiting on its own. The cap stays 50.
# The pid is recorded before the clock moves: a bounded() that returns as
# soon as the clock moves, without killing, still finishes under 50s and
# still exits 65, and would leave this sleep running.
cat > "$tmp/fake-simctl-block" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SIM_CALLS"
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
    exec sleep 60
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
# The sleep is 60s and the cap is 50s. A bounded() that lets the sleep
# finish cannot pass. Exit stays 65. The pid assertion is the other half:
# the child has to be dead, not merely orphaned while the case returns.
[[ $((SECONDS - block_t0)) -lt 50 ]] || fail "blocking spawn took $((SECONDS - block_t0))s"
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
[[ $e2e_code -eq 0 ]] || fail "end to end exited $e2e_code: $e2e"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "end to end ran xcodebuild $(wc -l < "$tmp/count") times, want 2"
grep -qx -- "-only-testing:$TEST_ID" "$tmp/calls" || fail "rerun was not narrowed to the killed test"
[[ $(grep -c -- '-only-testing' "$tmp/calls") -eq 1 ]] || fail "rerun narrowed to more than the killed test"
[[ $e2e == *'::warning::Retrying UI tests after a simulator launch hang'* || $e2e == *'::warning::Retrying UI tests after'* ]] || fail "no retry warning: $e2e"

# 7b. End to end, the hang repeats in the rerun: second hang fails fast, exit 124, not retried again.
require_fake_clock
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
[[ $e2e2_code -eq 124 ]] || fail "repeated hang exited $e2e2_code, want 124"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "repeated hang ran xcodebuild $(wc -l < "$tmp/count") times, want 2"
[[ $e2e2 == *'::error::Duo UI launch watchdog'* ]] || fail "repeated hang printed no ::error::"
! kill -0 "$(cat "$tmp/pid")" 2>/dev/null || fail "fake xcodebuild survived the second hang"



# Command already exited when the grace timer would fire: the parent waits on
# the skip-file handshake (not a sleep race) so the monitor actually reaches
# the fail-fast / cmd_alive skip and records it. Keep 65, not 124.
# Production DUO_LAUNCH_GRACE_SKIP_FILE is unset (no wait).
require_fake_clock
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
[[ $inf_code -ne 0 ]] || fail "infinite writer exited 0 after a dead copier"
[[ $inf == *'::error::ui-launch-watchdog: command log was lost'* ]] || fail "infinite writer printed no ::error::"

# A non-writing member of the command group must not survive the leader.
# `sleep 300 & exec yes`: yes is the leader (SIGPIPE or the group kill),
# sleep is reparented once the leader is gone, and pkill -P cannot see it.
# It holds the log fifo unless stop_command_tree runs when cmd_alive is
# already false (copier gone, or recovery already ended).
sleep_pidfile=$tmp/sleep300.pid
rm -f "$sleep_pidfile"
require_fake_clock
printf 'CASE nested-sleep\n' >&2
nest_t0=$SECONDS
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
  "$WATCHDOG" --udid FAKE-UDID -- sh -c 'sleep 300 & echo $! > "$1"; exec yes' sh "$sleep_pidfile")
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

echo "OK: UI launch watchdog script tests"
