#!/usr/bin/env bash
# Run one UI-test xcodebuild. If it fails only because the app launch timed out,
# launch() left the app without a process ID, or launch() could not take a
# background assertion on the process it just started, or a test hit the per-test time
# allowance while stuck in launch(), reboot the simulator and rerun just those tests once.
# Also once, the whole run: the test runner crashed in XCTWaiter handleStalledWait while
# preparing to run tests and no test had started (nothing to cut down to, so nothing is
# passed to -only-testing).
# Also once: xcodebuild restarted the test runner mid-test and the only failing
# tests are the ones it cut off, with no error reported for any test.
# Also once: a test that hit the per-test allowance while its launch or its teardown was hanging, when
# xcodebuild then restarted the runner and listed that test under "Failing tests:" without ever
# printing "failed" for it (it printed nothing, or "passed" after the allowance). #551 run
# 47362972559, job 145145237779 (launch); #718 and #611 (teardown terminate). Only tests that
# have such an allowance record are retried, and only when nothing else failed.
# Also once: a test whose launch ui-launch-watchdog.sh found stuck and killed (its
# AERODJ-LAUNCH-WATCHDOG marker line), whatever error launch() then reported.
# Also once: a test that failed with the accessibility-snapshot error right after launch (#654:
# "Failed to get matching snapshots: Error getting main window kAXErrorServerNotFound" / "Timed out"),
# when every failed test failed with it. That error ends the test method at the first snapshot
# query, so the test's checks never ran; before, launchUntilAccessible recorded it as an expected
# failure and the aborted test passed unchecked. An assertion failure next to it blocks the retry.
# An assertion failure, or any other test failure, is not retried; neither is a run the watchdog
# gave up on (AERODJ-LAUNCH-WATCHDOG-FAILFAST).
#
#   ui-launch-timeout-retry.sh --udid UDID -- xcodebuild test-without-building ...
#   ui-launch-timeout-retry.sh --decide path/to/xcodebuild.log
set -euo pipefail

LAUNCH_TIMEOUT='Timed out while launching application'
# Run 45970436700: launch() hung about 162 s on a sick automation session, then failed.
NO_PID='does not have a process ID'
# Run 46448926255 attempt 1 (#629, Duo UI): after two no-PID launches, launch()
# started pid 18630 and then failed inside the same launch() (Terminate.swift:110).
BG_ASSERT='Failed to get background assertion for target app'
# Run 46713780904 attempt 1 (#578, Studio iPad): the runner's XPC connection was
# interrupted in setUp, xcodebuild restarted it about 3 min later, the other 87
# tests passed, and it exited 65 with 0 failures, listing only the test it cut off.
RESTART='Restarting after unexpected exit, crash, or test timeout'
# Refs #654: XCUIApplication.launch() blocks inside XCTest for 130-260 s before it reports a
# missing pid (runs 143208502048, 142282274705, 45970436700); neither this script nor the Swift
# helper waits there, so the only cap is the per-test allowance the Duo step passes to xcodebuild
# (180 s). A test that hits it is retried only when its last recorded step is the launch itself.
# Xcode reports it as "... exceeded the test execution time allowance of N seconds" / "Test
# exceeded the execution time allowance of N seconds", as an error: line or on its own line.
ALLOWANCE='execution time allowance'
# Run 47073013001 (#722), job 144137089986 (Duo UI counted step): after "Running tests..." and
# 415 s with no Test Case or Test Suite line, xcodebuild printed
#   Testing failed:
#   	AeroDJUITests-Runner (14051) encountered an error (The test runner crashed while preparing
#   to run tests: AeroDJUITests-Runner at -[XCTWaiter(StallHandling) handleStalledWait:])
# (all on one line). The kAXErrorServerNotFound of that job was in the warm-up step, a separate
# xcodebuild whose output this script never sees, so it cannot be a co-signal here.
STALL_CRASH='The test runner crashed while preparing to run tests'
STALL_FRAME='handleStalledWait'
ALL_TESTS='ALL-TESTS'
LAUNCH_STEP='Launch com.aerodj.app'
# The step XCTest records when a test's tearDown starts. An allowance hit after it is a teardown
# hang (the test body had finished), e.g. app.terminate() stuck (#718 job 144965156044, #611
# job 145030913449: "Tear Down" at 132-164 s, then the allowance at 180 s).
TEAR_STEP='Tear Down'
# ios/scripts/ui-launch-watchdog.sh prints these while xcodebuild runs. KILLED names the test whose
# launch was stuck past its bound (120 s) and whose app it killed; FAILFAST means it stopped xcodebuild.
WD_KILLED='AERODJ-LAUNCH-WATCHDOG: killed the app'
WD_FAILFAST='AERODJ-LAUNCH-WATCHDOG-FAILFAST'
# #654: the simulator's accessibility server is not reachable yet right after launch.
AX_SNAPSHOT='Failed to get matching snapshots'

usage() {
  echo "usage: ui-launch-timeout-retry.sh [--udid UDID] -- command..." >&2
  echo "       ui-launch-timeout-retry.sh --decide LOG" >&2
  exit 2
}

# Prints -only-testing identifiers, one per line. Exit 0 when a retry is allowed.
# A retry is allowed only when every failed test's error is a launch timeout,
# a missing process ID, a background-assertion failure during launch(), or the per-test
# allowance hit while the test's last recorded step was the launch; or
# when the runner was restarted, no test reported an error or a failed case, and
# every test under "Failing tests:" started and never finished before the restart.
decide() {
  awk -v launch="$LAUNCH_TIMEOUT" -v nopid="$NO_PID" -v bgassert="$BG_ASSERT" -v restart="$RESTART" \
    -v allow="$ALLOWANCE" -v launchstep="$LAUNCH_STEP" \
    -v stallcrash="$STALL_CRASH" -v stallframe="$STALL_FRAME" -v alltests="$ALL_TESTS" \
    -v wdkilled="$WD_KILLED" -v wdfailfast="$WD_FAILFAST" -v tearstep="$TEAR_STEP" -v axsnap="$AX_SNAPSHOT" '
    function testid(objc,    class, method, n, i, parts, target, rest) {
      class = objc
      sub(/ .*/, "", class)
      method = objc
      sub(/.* /, "", method)
      n = split(class, parts, "[.]")
      target = parts[1]
      rest = parts[2]
      for (i = 3; i <= n; i++) rest = rest "." parts[i]
      return target "/" rest "/" method
    }
    # "AeroDJUITests.RailDLayoutTests testX" -> "RailDLayoutTests.testX", the
    # form xcodebuild prints under "Failing tests:".
    function shortid(objc,    class, method, n, parts) {
      class = objc
      sub(/ .*/, "", class)
      method = objc
      sub(/.* /, "", method)
      n = split(class, parts, "[.]")
      return parts[n] "." method
    }
    BEGIN { other = 0; inteardown = 0; wdtests = ""; timeouts = ""; failed = ""; restarted = 0; listing = 0; listed = ""; act = ""; curobjc = ""; nstarted = 0; stalled = 0 }
    {
      if (listing) {
        line = $0
        sub(/^[ \t]+/, "", line)
        sub(/[ \t]+$/, "", line)
        if (line == "" || line ~ /^\*\*/) { listing = 0; next }
        if (line ~ /:$/) next
        if (line ~ /^[A-Za-z0-9_.]+\.[A-Za-z0-9_]+\(\)$/) {
          sub(/\(\)$/, "", line)
          listed = listed line "\n"
        } else {
          other = 1
        }
        next
      }
      # The current test and its last recorded step ("t =  12.33s     Launch com.aerodj.app").
      if ($0 ~ /Test Case '"'"'-\[[^]]+\]'"'"' started/) {
        line = $0
        sub(/^.*Test Case '"'"'-\[/, "", line)
        sub(/\].*/, "", line)
        curobjc = line
        act = ""
        inteardown = 0
        nstarted++
      }
      # The watchdog gave up (launch still stuck after its kill, or stuck again after its one
      # recovery): the simulator is shut down and xcodebuild was stopped. Never rerun.
      if (index($0, wdfailfast)) { other = 1; next }
      # The watchdog killed the app of the current test while its launch was stuck. Whatever launch()
      # reports next, that test is a launch hang: retry it (once, like the other launch hangs). An
      # assertion in any other test still blocks the retry through `failed`/`other`.
      if (index($0, wdkilled) && curobjc != "") {
        timeouts = timeouts testid(curobjc) "\n"
        wdtests = wdtests testid(curobjc) "\n"
        next
      }
      # The runner crash before any test: the crash wording and the frame, on one line.
      if (index($0, stallcrash) && index($0, stallframe)) { stalled = 1; next }
      if ($0 ~ /(^| )t = +[0-9.]+s /) {
        line = $0
        sub(/^(.* )?t = +[0-9.]+s +/, "", line)
        sub(/ +$/, "", line)
        act = line
        if (act == tearstep) inteardown = 1
      }
      # An allowance timeout reported on its own line, not as error: -[Class test] : text.
      if ($0 !~ /error: -\[[^]]+\] : / && index($0, allow) && $0 ~ /exceeded/) {
        if ((act == launchstep || inteardown) && curobjc != "") {
          timeouts = timeouts testid(curobjc) "\n"
        } else {
          other = 1
        }
        next
      }
      if (index($0, restart)) { restarted = 1; next }
      if ($0 ~ /^[ \t]*Failing tests:[ \t]*$/) { listing = 1; next }
      if ($0 ~ /Test Case '"'"'-\[[^]]+\]'"'"' started/) {
        line = $0
        sub(/^.*Test Case '"'"'-\[/, "", line)
        objc = line
        sub(/\].*/, "", objc)
        started[shortid(objc)] = testid(objc)
        next
      }
      if ($0 ~ /Test Case '"'"'-\[[^]]+\]'"'"' (passed|skipped)/) {
        line = $0
        sub(/^.*Test Case '"'"'-\[/, "", line)
        objc = line
        sub(/\].*/, "", objc)
        finished[shortid(objc)] = 1
        next
      }
      if ($0 ~ /error: -\[[^]]+\] : /) {
        line = $0
        sub(/^.*error: -\[/, "", line)
        objc = line
        sub(/\].*/, "", objc)
        msg = line
        sub(/^[^]]*\] : /, "", msg)
        if ((index(msg, launch) || index(msg, nopid) || index(msg, bgassert)) && index(msg, "XCTAssert") == 0) {
          timeouts = timeouts testid(objc) "\n"
        } else if (index(msg, axsnap) && (index(msg, "kAXError") || index(msg, "Timed out")) && index(msg, "XCTAssert") == 0) {
          # #654: the accessibility server was not reachable at the first snapshot after launch.
          timeouts = timeouts testid(objc) "\n"
        } else if (index(msg, allow) && (act == launchstep || inteardown)) {
          timeouts = timeouts testid(objc) "\n"
        } else if (index("\n" wdtests, "\n" testid(objc) "\n") && index(msg, "XCTAssert") == 0) {
          # launch() of this test was stuck and the watchdog killed its app; any non-assertion
          # error it reports now is the launch hang.
          timeouts = timeouts testid(objc) "\n"
        } else {
          other = 1
        }
        next
      }
      if ($0 ~ /Test Case '"'"'-\[[^]]+\]'"'"' failed/) {
        line = $0
        sub(/^.*Test Case '"'"'-\[/, "", line)
        objc = line
        sub(/\].*/, "", objc)
        failed = failed testid(objc) "\n"
      }
    }
    END {
      if (other) exit 1
      # The runner crashed in handleStalledWait while preparing to run tests and nothing else
      # happened: no test started, no error, no failed case, no restart. Retry the whole run.
      if (stalled && nstarted == 0 && timeouts == "" && failed == "" && !restarted && listed == "") {
        print alltests
        exit 0
      }
      if (restarted && timeouts == "" && failed == "") {
        # Nothing reported an error; the only failures are tests the restart cut off.
        if (listed == "") exit 1
        n = split(listed, l, "\n")
        out = ""
        for (i = 1; i <= n; i++) {
          if (l[i] == "") continue
          if (!(l[i] in started) || (l[i] in finished)) exit 1
          if (index("\n" out, "\n" started[l[i]] "\n") == 0) out = out started[l[i]] "\n"
        }
        printf "%s", out
        exit 0
      }
      if (timeouts == "") exit 1
      if (failed == "") {
        # Allowance in a launch or teardown, no "Test Case ... failed" line for anything (a restart
        # cuts the test off, or it printed "passed" after the allowance), so the "Failing tests:"
        # list is what xcodebuild failed. Retry exactly those tests, and only when each of them has
        # an allowance record from a launch or teardown (a listed test with none, or an empty list,
        # is not this case). `other` is already 0: no assertion or unknown error anywhere.
        if (listed == "") exit 1
        n = split(timeouts, t, "\n")
        for (i = 1; i <= n; i++) {
          if (t[i] == "") continue
          k = split(t[i], tp, "/")
          cls = tp[2]
          sub(/^.*[.]/, "", cls)
          tshort[cls "." tp[3]] = t[i]
        }
        n = split(listed, l, "\n")
        out = ""
        for (i = 1; i <= n; i++) {
          if (l[i] == "") continue
          if (!(l[i] in tshort)) exit 1
          if (index("\n" out, "\n" tshort[l[i]] "\n") == 0) out = out tshort[l[i]] "\n"
        }
        if (out == "") exit 1
        printf "%s", out
        exit 0
      }
      n = split(failed, f, "\n")
      for (i = 1; i <= n; i++) {
        if (f[i] == "") continue
        if (index("\n" timeouts, "\n" f[i] "\n") == 0) exit 1
      }
      seen = ""
      n = split(timeouts, t, "\n")
      for (i = 1; i <= n; i++) {
        if (t[i] == "") continue
        if (index("\n" seen, "\n" t[i] "\n") == 0) {
          print t[i]
          seen = seen t[i] "\n"
        }
      }
    }
  ' "$1"
}

if [[ ${1:-} == --decide ]]; then
  [[ $# -eq 2 && -f $2 ]] || usage
  decide "$2"
  exit $?
fi

udid=
if [[ ${1:-} == --udid ]]; then
  [[ $# -ge 2 ]] || usage
  udid=$2
  shift 2
fi
if [[ ${1:-} == -- ]]; then
  shift
fi
[[ $# -gt 0 ]] || usage

log=$(mktemp)
status_file=$(mktemp)
trap 'rm -f "$log" "$status_file"' EXIT

# The command's status, not tee's. PIPESTATUS[0] is wrong when bash has no
# job control (PIPESTATUS[0] can be 0 after exit 65 | tee). Write the status
# beside the pipe so bash 3.2 without job control, and macOS /bin/bash, agree.
# Fail closed: a missing, empty, or non-numeric status file is a lost result
# (the brace group can die before echo $?, or the write can fail) and must
# not become a green run. DUO_RETRY_LOST_STATUS is a test hook only.
run_logged() {
  : > "$status_file"
  { "$@" 2>&1; echo $? > "$status_file"; } | tee "$log"
  case ${DUO_RETRY_LOST_STATUS:-} in
    empty) : > "$status_file" ;;
    missing) rm -f "$status_file" ;;
    non-numeric) echo abc > "$status_file" ;;
  esac
  status=$(cat "$status_file" 2>/dev/null || true)
  case $status in
    ''|*[!0-9]*)
      echo "::error::ui-launch-timeout-retry: command status was lost"
      status=1
      ;;
  esac
}

set +e
set +o pipefail
run_logged "$@"
set -o pipefail
set -e
if [[ $status -eq 0 ]]; then
  exit 0
fi

set +e
ids=$(decide "$log")
decide_status=$?
set -e
if [[ $decide_status -ne 0 || -z $ids ]]; then
  exit "$status"
fi

warning=
while IFS= read -r id; do
  [[ -n $id ]] || continue
  if [[ $id == "$ALL_TESTS" ]]; then id="all tests (none had started)"; fi
  if [[ -z $warning ]]; then warning=$id; else warning="$warning, $id"; fi
done <<< "$ids"
parts=()
grep -qF "$LAUNCH_TIMEOUT" "$log" && parts+=("launch timeout")
grep -qF "$NO_PID" "$log" && parts+=("missing process ID")
grep -qF "$BG_ASSERT" "$log" && parts+=("background assertion")
grep -qF "$RESTART" "$log" && parts+=("test-runner restart")
grep -qF "$ALLOWANCE" "$log" && parts+=("launch hang past the test time allowance")
# Name AX only when a failed test's own error line was the accessibility-snapshot error,
# the same match decide() uses, not whenever the phrase appears anywhere in the log.
if grep -E 'error: -\[[^]]+\] : ' "$log" | grep -v 'XCTAssert' | grep -F "$AX_SNAPSHOT" \
    | grep -Eq 'kAXError|Timed out'; then
  parts+=("accessibility server not reachable after launch")
fi
if [[ $ids == "$ALL_TESTS" ]]; then parts+=("test-runner stall crash before any test started"); fi
case ${#parts[@]} in
  0) cause="launch timeout" ;;
  1) cause="${parts[0]}" ;;
  *)
    cause="${parts[0]}"
    last=$((${#parts[@]} - 1))
    for ((k = 1; k < last; k++)); do cause="$cause, ${parts[$k]}"; done
    cause="$cause or ${parts[$last]}"
    ;;
esac
echo "::warning::Retrying UI tests after a simulator ${cause}: ${warning}"

if [[ -n $udid ]]; then
  # A plain boot is a no-op on an already-booted simulator and keeps a sick
  # automation session, so shut it down first.
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b
fi

args=("$@")
i=0
while [[ $i -lt ${#args[@]} ]]; do
  if [[ ${args[$i]} == -resultBundlePath && $((i + 1)) -lt ${#args[@]} ]]; then
    bundle=${args[$((i + 1))]}
    case $bundle in
      # xcodebuild will not write over an existing bundle. Keep the first attempt beside
      # the rerun's bundle as NAME-attempt1.xcresult instead of deleting it: the rerun only
      # holds the retried tests, and a "tests actually ran" guard needs the first attempt's
      # count too (run 46541822640: the retried test skipped, so the rerun alone had 0
      # executed and the guard failed a run the retry had rescued). Refs #654.
      *.xcresult)
        attempt1="${bundle%.xcresult}-attempt1.xcresult"
        rm -rf "$attempt1"
        if [[ -e $bundle ]]; then mv "$bundle" "$attempt1"; fi
        ;;
    esac
  fi
  i=$((i + 1))
done

only_args=()
# A runner crash before any test started has no test to narrow to: rerun the whole command.
if [[ $ids != "$ALL_TESTS" ]]; then
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    only_args+=("-only-testing:${id}")
  done <<< "$ids"
  if [[ ${#only_args[@]} -eq 0 ]]; then
    exit "$status"
  fi
fi

set +e
set +o pipefail
run_logged "$@" ${only_args[@]+"${only_args[@]}"}
set -o pipefail
set -e
exit "$status"
