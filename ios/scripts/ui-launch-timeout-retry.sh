#!/usr/bin/env bash
# Run one UI-test xcodebuild. If it fails only because the app launch timed out,
# launch() left the app without a process ID, or a test hit the per-test time allowance
# while stuck in launch(), reboot the simulator and rerun just those tests once.
# An assertion failure, or any other test failure, is not retried.
#
#   ui-launch-timeout-retry.sh --udid UDID -- xcodebuild test-without-building ...
#   ui-launch-timeout-retry.sh --decide path/to/xcodebuild.log
set -euo pipefail

LAUNCH_TIMEOUT='Timed out while launching application'
# Run 45970436700: launch() hung about 162 s on a sick automation session, then failed.
NO_PID='does not have a process ID'
# Refs #654: XCUIApplication.launch() blocks inside XCTest for 130-260 s before it reports a
# missing pid (runs 143208502048, 142282274705, 45970436700); neither this script nor the Swift
# helper waits there, so the only cap is the per-test allowance the Duo step passes to xcodebuild
# (180 s). A test that hits it is retried only when its last recorded step is the launch itself.
# Xcode reports it as "... exceeded the test execution time allowance of N seconds" / "Test
# exceeded the execution time allowance of N seconds", as an error: line or on its own line.
ALLOWANCE='execution time allowance'
LAUNCH_STEP='Launch com.aerodj.app'

usage() {
  echo "usage: ui-launch-timeout-retry.sh [--udid UDID] -- command..." >&2
  echo "       ui-launch-timeout-retry.sh --decide LOG" >&2
  exit 2
}

# Prints -only-testing identifiers, one per line. Exit 0 when a retry is allowed.
# A retry is allowed only when every failed test's error is a launch timeout
# or a missing process ID.
decide() {
  awk -v launch="$LAUNCH_TIMEOUT" -v nopid="$NO_PID" -v allow="$ALLOWANCE" -v launchstep="$LAUNCH_STEP" '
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
    BEGIN { other = 0; timeouts = ""; failed = ""; act = ""; curobjc = "" }
    {
      # The current test and its last recorded step ("t =  12.33s     Launch com.aerodj.app").
      if ($0 ~ /Test Case '"'"'-\[[^]]+\]'"'"' started/) {
        line = $0
        sub(/^.*Test Case '"'"'-\[/, "", line)
        sub(/\].*/, "", line)
        curobjc = line
        act = ""
      }
      if ($0 ~ /(^| )t = +[0-9.]+s /) {
        line = $0
        sub(/^(.* )?t = +[0-9.]+s +/, "", line)
        sub(/ +$/, "", line)
        act = line
      }
      # An allowance timeout reported on its own line, not as error: -[Class test] : text.
      if ($0 !~ /error: -\[[^]]+\] : / && index($0, allow) && $0 ~ /exceeded/) {
        if (act == launchstep && curobjc != "") {
          timeouts = timeouts testid(curobjc) "\n"
        } else {
          other = 1
        }
        next
      }
      if ($0 ~ /error: -\[[^]]+\] : /) {
        line = $0
        sub(/^.*error: -\[/, "", line)
        objc = line
        sub(/\].*/, "", objc)
        msg = line
        sub(/^[^]]*\] : /, "", msg)
        if ((index(msg, launch) || index(msg, nopid)) && index(msg, "XCTAssert") == 0) {
          timeouts = timeouts testid(objc) "\n"
        } else if (index(msg, allow) && act == launchstep) {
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
      if (other || timeouts == "" || failed == "") exit 1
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
trap 'rm -f "$log"' EXIT

set +e
set +o pipefail
"$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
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
  if [[ -z $warning ]]; then warning=$id; else warning="$warning, $id"; fi
done <<< "$ids"
cause="launch timeout"
if grep -qF "$NO_PID" "$log"; then
  if grep -qF "$LAUNCH_TIMEOUT" "$log"; then cause="launch timeout or missing process ID"; else cause="missing process ID"; fi
fi
if grep -qF "$ALLOWANCE" "$log"; then cause="$cause or launch hang past the test time allowance"; fi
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
while IFS= read -r id; do
  [[ -n $id ]] || continue
  only_args+=("-only-testing:${id}")
done <<< "$ids"
if [[ ${#only_args[@]} -eq 0 ]]; then
  exit "$status"
fi

set +e
set +o pipefail
"$@" "${only_args[@]}" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
set -o pipefail
set -e
exit "$status"
