#!/usr/bin/env bash
# A launch-timeout log may be retried. An assertion failure may not,
# including when a launch timeout is in the same log.
# No wall clock: fixtures and a fake xcodebuild that exits immediately.
# Nothing in this file sleeps or reads the time.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RETRY="$SCRIPT_DIR/ui-launch-timeout-retry.sh"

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
  dump_captured lost "${lost:-}"
  dump_captured timeout_ids "${timeout_ids:-}"
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Shape copied from iOS run 40417687802 (iPad Studio UI), including later passes.
cat > "$tmp/timeout.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testAX5DarkAppearance]' started.
<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testAX5DarkAppearance] : Failed to launch <XCUIApplicationImpl: 0x600001754dc0 com.aerodj.app at /Users/runner/work/ai-radio-dj/ai-radio-dj/ios/build/DerivedData-ui/Build/Products/Debug-iphonesimulator/AeroDJ.app> via Xcode: Timed out while launching application via Xcode.
Test Case '-[AeroDJUITests.StudioScreenTests testAX5DarkAppearance]' failed (85.018 seconds).
Test Case '-[AeroDJUITests.StudioScreenTests testAX5LightAppearance]' started.
<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testAX5LightAppearance] : Failed to launch <XCUIApplicationImpl: 0x600001754dc0 com.aerodj.app at /Users/runner/work/ai-radio-dj/ai-radio-dj/ios/build/DerivedData-ui/Build/Products/Debug-iphonesimulator/AeroDJ.app> via Xcode: Timed out while launching application via Xcode.
Test Case '-[AeroDJUITests.StudioScreenTests testAX5LightAppearance]' failed (61.072 seconds).
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' passed (10.266 seconds).
2026-10-27 00:04:21.019 xcodebuild[14338:87053]  IDELaunchReport: Finished with error: Failed to send signal 19 to process 26113: 3
Testing failed:
** TEST EXECUTE FAILED **
EOF

timeout_ids=$("$RETRY" --decide "$tmp/timeout.log") || fail "launch-timeout log should be retried"
expected=$'AeroDJUITests/StudioScreenTests/testAX5DarkAppearance\nAeroDJUITests/StudioScreenTests/testAX5LightAppearance'
[[ $timeout_ids == "$expected" ]] || fail "retry ids were:
$timeout_ids"

# Shape from iOS run 45970436700 (#656, Duo UI): launch() never got a pid.
cat > "$tmp/nopid.log" << 'EOF'
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' started.
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:29: error: -[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane] : Application 'com.aerodj.app' does not have a process ID
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' failed (173.169 seconds).
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' passed (73.400 seconds).
** TEST EXECUTE FAILED **
EOF

nopid_ids=$("$RETRY" --decide "$tmp/nopid.log") || fail "missing-pid log should be retried"
[[ $nopid_ids == 'AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane' ]] \
  || fail "missing-pid retry ids were:
$nopid_ids"

# A missing pid next to an assertion failure is not retried.
cat > "$tmp/nopid-assert.log" << 'EOF'
/Users/runner/XCUIApplication+Terminate.swift:29: error: -[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane] : Application 'com.aerodj.app' does not have a process ID
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' failed (173.169 seconds).
/Users/runner/AppWideLayoutTests.swift:40: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn] : XCTAssertEqual failed: ("1") is not equal to ("2")
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn]' failed (9.000 seconds).
EOF

set +e
nopid_assert_ids=$("$RETRY" --decide "$tmp/nopid-assert.log")
nopid_assert_code=$?
set -e
[[ $nopid_assert_code -ne 0 ]] || fail "missing pid plus assertion was retried: $nopid_assert_ids"
[[ -z $nopid_assert_ids ]] || fail "missing pid plus assertion printed retry ids: $nopid_assert_ids"

# The phrase appears, but the failure is an assertion. Must not retry.
cat > "$tmp/assert.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' started.
note: Timed out while launching application via Xcode
/Users/runner/StudioScreenTests.swift:72: error: -[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom] : XCTAssertLessThanOrEqual failed: ("678.5") is greater than ("436.0") - Zones do not overlap
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' failed (8.813 seconds).
** TEST EXECUTE FAILED **
EOF

set +e
assert_ids=$("$RETRY" --decide "$tmp/assert.log" 2>"$tmp/assert.err")
assert_code=$?
set -e
[[ $assert_code -ne 0 ]] || fail "assertion-failure log was retried: $assert_ids"
[[ -z $assert_ids ]] || fail "assertion-failure log printed retry ids: $assert_ids"

cat > "$tmp/mixed.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testAX5DarkAppearance]' started.
<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testAX5DarkAppearance] : Failed to launch com.aerodj.app via Xcode: Timed out while launching application via Xcode.
Test Case '-[AeroDJUITests.StudioScreenTests testAX5DarkAppearance]' failed (85.018 seconds).
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' started.
/Users/runner/StudioScreenTests.swift:72: error: -[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom] : XCTAssertLessThanOrEqual failed: ("678.5") is greater than ("436.0")
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' failed (8.813 seconds).
EOF

set +e
mixed_ids=$("$RETRY" --decide "$tmp/mixed.log")
mixed_code=$?
set -e
[[ $mixed_code -ne 0 ]] || fail "assertion plus launch timeout was retried: $mixed_ids"
[[ -z $mixed_ids ]] || fail "mixed log printed retry ids: $mixed_ids"

# A failed test with no launch-timeout error blocks the retry.
cat > "$tmp/other.log" << 'EOF'
<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testAX5DarkAppearance] : Failed to launch com.aerodj.app via Xcode: Timed out while launching application via Xcode.
Test Case '-[AeroDJUITests.StudioScreenTests testAX5DarkAppearance]' failed (85.018 seconds).
Test Case '-[AeroDJUITests.StudioScreenTests testReadyStateShowsNoBreakText]' failed (2.000 seconds).
EOF

set +e
other_ids=$("$RETRY" --decide "$tmp/other.log")
other_code=$?
set -e
[[ $other_code -ne 0 ]] || fail "unclassified failure was retried: $other_ids"
[[ -z $other_ids ]] || fail "unclassified failure printed retry ids: $other_ids"

# Refs #654: launch() blocks inside XCTest for 130-260 s (runs 143208502048, 142282274705); the Duo
# step caps each test at 180 s. A test that hits the allowance while its last recorded step is the
# launch is retried, in either report shape. Step lines copied from run 142282274705 (with timestamps).
cat > "$tmp/allow-line.log" << 'EOF'
2026-12-01T07:56:56.3395890Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideStationsIsAGridOfTheCarouselCards]' started.
2026-12-01T07:57:05.5398660Z     t =    12.33s Open com.aerodj.app
2026-12-01T07:57:05.5400970Z     t =    12.33s     Launch com.aerodj.app
2026-12-01T07:57:09.4820040Z 2026-12-01 07:57:08.750 xcodebuild[15294:49566] [MT] IDESchemeActionDeviceRecord: versionAndBuild = 27.2 (24B91016s), error = invalidDigitCount(91016).
2026-12-01T08:00:12.0000000Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideStationsIsAGridOfTheCarouselCards]' failed (180.100 seconds).
2026-12-01T08:00:12.0000001Z Test exceeded the execution time allowance of 180 seconds.
2026-12-01T08:00:30.0000000Z Test Case '-[AeroDJUITests.AppWideLayoutTests testNarrowSplitLibraryKeepsThePhoneList]' passed (17.000 seconds).
EOF
allow_line_ids=$("$RETRY" --decide "$tmp/allow-line.log") || fail "allowance timeout in launch (own line) should be retried"
[[ $allow_line_ids == 'AeroDJUITests/AppWideLayoutTests/testDuoWideStationsIsAGridOfTheCarouselCards' ]] \
  || fail "allowance (own line) retry ids were: $allow_line_ids"

cat > "$tmp/allow-error.log" << 'EOF'
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' started.
    t =     1.65s Open com.aerodj.app
    t =     1.65s     Launch com.aerodj.app
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/AppWideLayoutTests.swift:1: error: -[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane] : Test exceeded the execution time allowance of 180 seconds
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' failed (180.200 seconds).
EOF
allow_error_ids=$("$RETRY" --decide "$tmp/allow-error.log") || fail "allowance timeout in launch (error: line) should be retried"
[[ $allow_error_ids == 'AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane' ]] \
  || fail "allowance (error: line) retry ids were: $allow_error_ids"

# xcodebuild restarts the runner after a timeout kill (#706's restart path); the allowance
# timeout is still what gets retried, and only that test.
{ cat "$tmp/allow-line.log"; echo "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches."; } > "$tmp/allow-restart.log"
allow_restart_ids=$("$RETRY" --decide "$tmp/allow-restart.log") || fail "allowance timeout plus runner restart should be retried"
[[ $allow_restart_ids == 'AeroDJUITests/AppWideLayoutTests/testDuoWideStationsIsAGridOfTheCarouselCards' ]] \
  || fail "allowance plus restart retry ids were: $allow_restart_ids"

# The same timeout while the test was doing something else (a real hang) is not retried.
cat > "$tmp/allow-hang.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testClosedStatesDark]' started.
    t =     1.65s Open com.aerodj.app
    t =     1.65s     Launch com.aerodj.app
    t =     9.10s         Setting up automation session
    t =    20.00s         Wait for com.aerodj.app to idle
Test Case '-[AeroDJUITests.StudioScreenTests testClosedStatesDark]' failed (180.100 seconds).
Test exceeded the execution time allowance of 180 seconds.
EOF
set +e
allow_hang_ids=$("$RETRY" --decide "$tmp/allow-hang.log")
allow_hang_code=$?
set -e
[[ $allow_hang_code -ne 0 && -z $allow_hang_ids ]] || fail "allowance timeout outside launch was retried: $allow_hang_ids"

# A timeout with no recorded step at all is not retried either.
cat > "$tmp/allow-nostep.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testClosedStatesDark]' failed (180.100 seconds).
Test exceeded the execution time allowance of 180 seconds.
EOF
set +e
allow_nostep_ids=$("$RETRY" --decide "$tmp/allow-nostep.log")
allow_nostep_code=$?
set -e
[[ $allow_nostep_code -ne 0 && -z $allow_nostep_ids ]] || fail "allowance timeout with no step was retried: $allow_nostep_ids"

# An allowance timeout next to an assertion failure is not retried.
{ cat "$tmp/allow-line.log"; cat << 'EOF'
/Users/runner/AppWideLayoutTests.swift:40: error: -[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom] : XCTAssertEqual failed: ("1") is not equal to ("2")
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' failed (9.000 seconds).
EOF
} > "$tmp/allow-assert.log"
set +e
allow_assert_ids=$("$RETRY" --decide "$tmp/allow-assert.log")
allow_assert_code=$?
set -e
[[ $allow_assert_code -ne 0 && -z $allow_assert_ids ]] || fail "allowance timeout plus assertion was retried: $allow_assert_ids"

# Refs #654, run 47073013001 / job 144137089986 (#722, Duo UI counted step): the runner crashed in
# XCTWaiter handleStalledWait 415 s in, before any test started. Lines copied from the job log
# (timestamps kept). The kAXErrorServerNotFound of that job was in the warm-up step, a separate
# xcodebuild, so it is not in this log and is not a co-signal.
cat > "$tmp/stall.log" << 'EOF'
2026-12-03T13:35:37.5962870Z Command line invocation:
2026-12-03T13:36:17.9845480Z Writing result bundle at path:
2026-12-03T13:36:19.5366920Z 2026-12-03 13:36:19.534 xcodebuild[12196:41960] [MT] IDESchemeActionDeviceRecord: versionAndBuild = 27.2 (24B91016s), error = invalidDigitCount(91016).
2026-12-03T13:36:43.7412530Z 2026-12-03 13:36:42.949982+0000 AeroDJUITests-Runner[14051:47059] [Default] Running tests...
2026-12-03T13:39:13.0014410Z 2026-12-03 13:39:12.889 xcodebuild[12196:41960] [MT] IDESchemeActionDeviceRecord: versionAndBuild = 27.2 (24B91016s), error = invalidDigitCount(91016).
2026-12-03T13:43:13.7142740Z 2026-12-03 13:43:13.695 xcodebuild[12196:41960] [MT] IDETestOperationsObserverDebug: 414.972 elapsed -- Testing started completed.
2026-12-03T13:43:14.0684260Z 
2026-12-03T13:43:14.0940480Z Testing failed:
2026-12-03T13:43:14.0943770Z 	AeroDJUITests-Runner (14051) encountered an error (The test runner crashed while preparing to run tests: AeroDJUITests-Runner at -[XCTWaiter(StallHandling) handleStalledWait:])
2026-12-03T13:43:14.1120820Z 
2026-12-03T13:43:14.1418920Z ** TEST EXECUTE FAILED **
EOF
stall_ids=$("$RETRY" --decide "$tmp/stall.log") || fail "runner stall crash before any test should be retried"
[[ $stall_ids == 'ALL-TESTS' ]] || fail "stall retry ids were: $stall_ids"

# Tests started and one failed for real, then the same crash line: not retried.
{ cat << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' started.
/Users/runner/StudioScreenTests.swift:72: error: -[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom] : XCTAssertLessThanOrEqual failed: ("678.5") is greater than ("436.0") - Zones do not overlap
Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' failed (8.813 seconds).
EOF
cat "$tmp/stall.log"; } > "$tmp/stall-real-failure.log"
set +e
stall_real_ids=$("$RETRY" --decide "$tmp/stall-real-failure.log")
stall_real_code=$?
set -e
[[ $stall_real_code -ne 0 && -z $stall_real_ids ]] || fail "stall crash after a real failure was retried: $stall_real_ids"

# A test had started (and passed) before the crash: not this case.
{ printf "Test Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' started.\nTest Case '-[AeroDJUITests.StudioScreenTests testOpenDuoIsTwoZoneControlRoom]' passed (8.813 seconds).\n"; cat "$tmp/stall.log"; } > "$tmp/stall-started.log"
set +e
stall_started_ids=$("$RETRY" --decide "$tmp/stall-started.log")
stall_started_code=$?
set -e
[[ $stall_started_code -ne 0 && -z $stall_started_ids ]] || fail "stall crash after a test started was retried: $stall_started_ids"

# handleStalledWait named without the runner-crash wording (a sampled stack in a failing run's
# output), and 0 tests started: not retried.
cat > "$tmp/stall-frame-only.log" << 'EOF'
2026-12-03T13:36:43.7412530Z 2026-12-03 13:36:42.949982+0000 AeroDJUITests-Runner[14051:47059] [Default] Running tests...
2026-12-03T13:41:00.0000000Z 0   AeroDJUITests-Runner   -[XCTWaiter(StallHandling) handleStalledWait:] + 120
2026-12-03T13:43:14.0940480Z Testing failed:
2026-12-03T13:43:14.1418920Z ** TEST EXECUTE FAILED **
EOF
set +e
stall_frame_ids=$("$RETRY" --decide "$tmp/stall-frame-only.log")
stall_frame_code=$?
set -e
[[ $stall_frame_code -ne 0 && -z $stall_frame_ids ]] || fail "handleStalledWait without the crash wording was retried: $stall_frame_ids"

# The crash wording for some other frame, 0 tests started: not retried either.
sed 's/handleStalledWait:/someOtherFrame:/' "$tmp/stall.log" > "$tmp/stall-other-frame.log"
set +e
stall_other_ids=$("$RETRY" --decide "$tmp/stall-other-frame.log")
stall_other_code=$?
set -e
[[ $stall_other_code -ne 0 && -z $stall_other_ids ]] || fail "crash in another frame was retried: $stall_other_ids"

cat > "$tmp/fake-xcodebuild" << 'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >> "$CALLS"
echo >> "$CALLS"
echo x >> "$COUNT"
n=$(( $(wc -l < "$COUNT") ))
if [[ ${MODE:-} == always ]]; then
  mkdir -p "$BUNDLE"
  cat "$FIXTURE"
  exit 65
fi
if [[ $n -eq 1 ]]; then
  mkdir -p "$BUNDLE"
  cat "$FIXTURE"
  exit 65
fi
printf '%s\n' "$@" | grep -q -- '-only-testing:AeroDJUITests/StudioScreenTests/testAX5DarkAppearance'
printf '%s\n' "$@" | grep -q -- '-only-testing:AeroDJUITests/StudioScreenTests/testAX5LightAppearance'
[[ ! -d $BUNDLE ]]
exit 0
EOF
chmod +x "$tmp/fake-xcodebuild"

: > "$tmp/count"
: > "$tmp/calls"
out=$("$RETRY" -- \
  env MODE=retry FIXTURE="$tmp/timeout.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/phone.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/phone.xcresult" CODE_SIGNING_ALLOWED=NO)
[[ $out == *'::warning::Retrying UI tests after a simulator launch timeout: AeroDJUITests/StudioScreenTests/testAX5DarkAppearance, AeroDJUITests/StudioScreenTests/testAX5LightAppearance'* ]] \
  || fail "missing retry warning:
$out"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "timeout run was not retried exactly once"
# The first attempt's bundle is kept as NAME-attempt1.xcresult, not deleted, so the "tests
# actually ran" guard can count it (the rerun's bundle only holds the retried tests).
[[ -d "$tmp/phone-attempt1.xcresult" ]] || fail "first attempt's bundle was not kept as phone-attempt1.xcresult"
[[ ! -e "$tmp/phone.xcresult" ]] || fail "first attempt's bundle is still in the way of the rerun"

: > "$tmp/count"
set +e
assert_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/assert.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/unused.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/unused.xcresult")
assert_run=$?
set -e
[[ $assert_run -eq 65 ]] || fail "assertion run exited $assert_run, want the original status"
[[ $assert_out != *'::warning::'* ]] || fail "assertion run printed a retry warning"
[[ $(wc -l < "$tmp/count") -eq 1 ]] || fail "assertion run was retried"

: > "$tmp/count"
set +e
always_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/timeout.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/again.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/again.xcresult")
always_run=$?
set -e
[[ $always_run -eq 65 ]] || fail "second timeout exited $always_run"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "launch timeout was retried more than once"
[[ $always_out == *'::warning::'* ]] || fail "second-timeout run did not warn"
[[ -d "$tmp/again-attempt1.xcresult" ]] || fail "second-timeout run lost the first attempt's bundle"

# A missing pid is retried once, after a reboot, and the warning names the real cause.
: > "$tmp/count"
set +e
nopid_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/nopid.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/nopid.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/nopid.xcresult")
nopid_run=$?
set -e
[[ $nopid_run -eq 65 ]] || fail "missing-pid rerun exited $nopid_run"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "missing pid was not retried exactly once"
[[ $nopid_out == *'::warning::Retrying UI tests after a simulator missing process ID: AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane'* ]] \
  || fail "missing-pid warning was:
$nopid_out"
[[ $nopid_out != *'launch timeout'* ]] || fail "missing-pid warning still says launch timeout"

# A launch hang that hit the allowance is retried once, and the warning names that cause.
: > "$tmp/count"
set +e
allow_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/allow-line.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/allow.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/allow.xcresult")
allow_run=$?
set -e
[[ $allow_run -eq 65 ]] || fail "allowance rerun exited $allow_run"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "allowance timeout was not retried exactly once"
[[ $allow_out == *'launch hang past the test time allowance: AeroDJUITests/AppWideLayoutTests/testDuoWideStationsIsAGridOfTheCarouselCards'* ]] \
  || fail "allowance warning was:
$allow_out"

# Shape from iOS run 46448926255 attempt 1 (#629, Duo UI): two no-PID launches,
# then launch() got a pid but could not take a background assertion. GitHub
# Actions timestamps are kept, as in the job log the script tees.
cat > "$tmp/bgassert.log" << 'EOF'
2026-11-30T20:50:05.3631130Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' started.
2026-11-30T20:53:45.6306580Z /Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:110: error: -[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane] : Application 'com.aerodj.app' does not have a process ID
2026-11-30T20:53:50.8289560Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' failed (225.882 seconds).
2026-11-30T20:53:50.8395770Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' started.
2026-11-30T20:55:34.7343030Z /Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:110: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns] : Application 'com.aerodj.app' does not have a process ID
2026-11-30T20:55:34.7974380Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' failed (103.963 seconds).
2026-11-30T20:55:35.1290080Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn]' started.
2026-11-30T20:56:35.5222800Z /Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/XCUIApplication+Terminate.swift:110: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn] : Failed to get background assertion for target app with pid 18630: No failure details provided
2026-11-30T20:56:35.5703980Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn]' failed (60.745 seconds).
2026-11-30T20:57:05.2493680Z Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideSettingsIsOneReadableColumnWithDoneInTheBar]' skipped (28.875 seconds).
** TEST EXECUTE FAILED **
EOF

bg_ids=$("$RETRY" --decide "$tmp/bgassert.log") || fail "background-assertion log should be retried"
bg_expected=$'AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane\nAeroDJUITests/AppWideLayoutTests/testDuoWideLibraryIsTwoReadableColumns\nAeroDJUITests/AppWideLayoutTests/testDuoWideLocalAreaPromptIsTheReadableColumn'
[[ $bg_ids == "$bg_expected" ]] || fail "background-assertion retry ids were:
$bg_ids"

# A background assertion next to an assertion failure is not retried.
cat > "$tmp/bgassert-assert.log" << 'EOF'
/Users/runner/XCUIApplication+Terminate.swift:110: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn] : Failed to get background assertion for target app with pid 18630: No failure details provided
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLocalAreaPromptIsTheReadableColumn]' failed (60.745 seconds).
/Users/runner/AppWideLayoutTests.swift:40: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns] : XCTAssertEqual failed: ("1") is not equal to ("2")
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' failed (9.000 seconds).
EOF

set +e
bg_assert_ids=$("$RETRY" --decide "$tmp/bgassert-assert.log")
bg_assert_code=$?
set -e
[[ $bg_assert_code -ne 0 ]] || fail "background assertion plus assertion was retried: $bg_assert_ids"
[[ -z $bg_assert_ids ]] || fail "background assertion plus assertion printed retry ids: $bg_assert_ids"

: > "$tmp/count"
set +e
bg_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/bgassert.log" COUNT="$tmp/count" CALLS="$tmp/calls" BUNDLE="$tmp/bgassert.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/bgassert.xcresult")
bg_run=$?
set -e
[[ $bg_run -eq 65 ]] || fail "background-assertion rerun exited $bg_run"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "background assertion was not retried exactly once"
[[ $bg_out == *'::warning::Retrying UI tests after a simulator missing process ID or background assertion: AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane, AeroDJUITests/AppWideLayoutTests/testDuoWideLibraryIsTwoReadableColumns, AeroDJUITests/AppWideLayoutTests/testDuoWideLocalAreaPromptIsTheReadableColumn'* ]] \
  || fail "background-assertion warning was:
$bg_out"

# Shape from iOS run 46713780904 attempt 1 (#578, Studio iPad): the runner was
# restarted mid-setUp, the other tests passed, and xcodebuild exited 65 with
# 0 failures, listing only the test it cut off. Retry just that test.
cat > "$tmp/restart.log" << 'EOF'
Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeCentredOnAir]' started.
Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeCentredOnAir]' passed (49.121 seconds).
Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeCentredVoiceUnavailable]' started.
    t =     0.40s Setting device orientation to Landscape Left
2026-12-01 20:08:56.389893+0000 AeroDJUITests-Runner[75469:211327] [XPCErrors] [C:2] Error received: Connection interrupted.

Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.

Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeRegularAccessibilityTextKeepsTheRail]' started.
Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeRegularAccessibilityTextKeepsTheRail]' passed (22.270 seconds).
Test Case '-[AeroDJUITests.RailDLayoutTests testDeviceWindowRegularPlayer]' started.
Test Case '-[AeroDJUITests.RailDLayoutTests testDeviceWindowRegularPlayer]' skipped (10.917 seconds).
	 Executed 87 tests, with 11 tests skipped and 0 failures (0 unexpected) in 2016.666 (2016.785) seconds

Test session results, code coverage, and logs:
	/Users/runner/work/_temp/pad.xcresult

Failing tests:
	RailDLayoutTests.testOpenLandscapeCentredVoiceUnavailable()

** TEST EXECUTE FAILED **
EOF

restart_ids=$("$RETRY" --decide "$tmp/restart.log") || fail "runner-restart log should be retried"
[[ $restart_ids == 'AeroDJUITests/RailDLayoutTests/testOpenLandscapeCentredVoiceUnavailable' ]] \
  || fail "runner-restart retry ids were:
$restart_ids"

# Each of these must not be retried.
refuse() {
  local name=$1 out code
  set +e
  out=$("$RETRY" --decide "$tmp/$name.log")
  code=$?
  set -e
  [[ $code -ne 0 ]] || fail "$name was retried: $out"
  [[ -z $out ]] || fail "$name printed retry ids: $out"
}

# A restart next to an assertion failure.
{
  cat "$tmp/restart.log"
  echo "/Users/runner/RailDLayoutTests.swift:500: error: -[AeroDJUITests.RailDLayoutTests testOpenLandscapeSpread] : XCTAssertTrue failed - On Air missing"
  echo "Test Case '-[AeroDJUITests.RailDLayoutTests testOpenLandscapeSpread]' failed (9.000 seconds)."
} > "$tmp/restart-assert.log"
refuse restart-assert

# A test that hit its execution-time allowance reports an error; not a runner crash.
awk '{ print } /^Restarting after/ { print "/Users/runner/RailDLayoutTests.swift:0: error: -[AeroDJUITests.RailDLayoutTests testOpenLandscapeCentredVoiceUnavailable] : Test exceeded execution time allowance of 10 minutes" }' \
  "$tmp/restart.log" > "$tmp/restart-allowance.log"
refuse restart-allowance

# A listed test that passed before the restart is not a cut-off test.
awk '{ print } /^\tRailDLayoutTests\.testOpenLandscapeCentredVoiceUnavailable\(\)$/ { print "\tRailDLayoutTests.testOpenLandscapeCentredOnAir()" }' \
  "$tmp/restart.log" > "$tmp/restart-finished.log"
grep -q 'testOpenLandscapeCentredOnAir()' "$tmp/restart-finished.log" || fail "restart-finished fixture not built"
refuse restart-finished

# A listed test that never started.
awk '{ if ($0 ~ /^\tRailDLayoutTests\.testOpenLandscapeCentredVoiceUnavailable\(\)$/) print "\tRailDLayoutTests.testNeverStarted()"; else print }' \
  "$tmp/restart.log" > "$tmp/restart-unstarted.log"
grep -q 'testNeverStarted()' "$tmp/restart-unstarted.log" || fail "restart-unstarted fixture not built"
refuse restart-unstarted

# The same "Failing tests:" list without a restart line.
grep -v '^Restarting after' "$tmp/restart.log" > "$tmp/no-restart.log"
refuse no-restart

# The wrapper reruns only the cut-off test, once, and names the cause.
: > "$tmp/count"
: > "$tmp/restart-calls"
set +e
restart_out=$("$RETRY" -- \
  env MODE=always FIXTURE="$tmp/restart.log" COUNT="$tmp/count" CALLS="$tmp/restart-calls" BUNDLE="$tmp/restart.xcresult" \
  "$tmp/fake-xcodebuild" -resultBundlePath "$tmp/restart.xcresult")
restart_run=$?
set -e
[[ $restart_run -eq 65 ]] || fail "runner-restart rerun exited $restart_run"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "runner restart was not retried exactly once"
grep -qx -- '-only-testing:AeroDJUITests/RailDLayoutTests/testOpenLandscapeCentredVoiceUnavailable' "$tmp/restart-calls" \
  || fail "runner-restart rerun did not pass -only-testing for the cut-off test"
[[ $restart_out == *'::warning::Retrying UI tests after a simulator test-runner restart: AeroDJUITests/RailDLayoutTests/testOpenLandscapeCentredVoiceUnavailable'* ]] \
  || fail "runner-restart warning was:
$restart_out"

# End to end: the stall crash reruns the whole command once (no -only-testing), after the reboot,
# and the warning names the cause.
cat > "$tmp/fake-stall-xcodebuild" << 'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >> "$CALLS"
echo "--" >> "$CALLS"
echo x >> "$COUNT"
if [[ ${MODE:-} == always || $(wc -l < "$COUNT") -eq 1 ]]; then
  mkdir -p "$BUNDLE"
  cat "$FIXTURE"
  exit 65
fi
exit 0
EOF
chmod +x "$tmp/fake-stall-xcodebuild"
: > "$tmp/count"; : > "$tmp/stall-calls"
stall_out=$("$RETRY" -- \
  env FIXTURE="$tmp/stall.log" COUNT="$tmp/count" CALLS="$tmp/stall-calls" BUNDLE="$tmp/stall.xcresult" \
  "$tmp/fake-stall-xcodebuild" -resultBundlePath "$tmp/stall.xcresult" CODE_SIGNING_ALLOWED=NO)
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "stall crash was not retried exactly once"
! grep -q -- '-only-testing' "$tmp/stall-calls" || fail "stall rerun was narrowed with -only-testing"
[[ -d "$tmp/stall-attempt1.xcresult" ]] || fail "stall run's first bundle was not kept"
[[ $stall_out == *'::warning::Retrying UI tests after a simulator test-runner stall crash before any test started: all tests (none had started)'* ]] \
  || fail "stall warning was:
$stall_out"
# A second crash is not retried again, and the original status comes back.
: > "$tmp/count"
set +e
env MODE=always FIXTURE="$tmp/stall.log" COUNT="$tmp/count" CALLS="$tmp/stall-calls" BUNDLE="$tmp/stall2.xcresult" \
  "$RETRY" -- env MODE=always FIXTURE="$tmp/stall.log" COUNT="$tmp/count" CALLS="$tmp/stall-calls" BUNDLE="$tmp/stall2.xcresult" \
  "$tmp/fake-stall-xcodebuild" -resultBundlePath "$tmp/stall2.xcresult" >/dev/null 2>&1
stall2_code=$?
set -e
[[ $stall2_code -eq 65 ]] || fail "second stall crash exited $stall2_code, want 65"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "stall crash was retried more than once"

# ---- Allowance in a launch or teardown hang, runner restart, no "failed" line (#551, #718, #611) ----
# Real excerpts live under ios/scripts/testdata (see its README). The listing under "Failing tests:" is
# what xcodebuild failed; only a listed test that has an allowance record from its launch or its
# teardown is retried, and only when no assertion or other error was recorded anywhere.
DATA="$SCRIPT_DIR/testdata"
T551='AeroDJUITests/ArrangementPaneTests/testAccessibilitySizeAtTheDuoIsNotTheArrangement'
T718='AeroDJUITests/LiquidGlassTransportTests/testAllAccessibilitySettingsTransport'
[[ -f $DATA/ui-launch-551-allowance-restart.log && -f $DATA/ui-launch-718-teardown-allowance.log ]] || fail "fixtures missing"

expect_ids() { # expect_ids FILE WANT
  local got code
  set +e; got=$("$RETRY" --decide "$1"); code=$?; set -e
  [[ $code -eq 0 ]] || fail "$1 was not retryable (exit $code)"
  [[ $got == "$2" ]] || fail "$1 retry ids were:
$got
want:
$2"
}
expect_none() { # expect_none FILE WHY
  local got code
  set +e; got=$("$RETRY" --decide "$1"); code=$?; set -e
  [[ $code -ne 0 ]] || fail "$2 was retried: $got"
  [[ -z $got ]] || fail "$2 printed retry ids: $got"
}

# The real #551 log: exactly that one test (launch hang, "does not have a process ID", restart).
expect_ids "$DATA/ui-launch-551-allowance-restart.log" "$T551"
# The real #718 / #611 shape: the allowance hit in Tear Down, the test printed "passed" after it, restart, listed.
expect_ids "$DATA/ui-launch-718-teardown-allowance.log" "$T718"

# Same #551 log, listing removed: nothing says what xcodebuild failed, so not retried.
awk '/^Failing tests:/ {skip=1} /^\*\* TEST EXECUTE FAILED/ {skip=0} !skip' "$DATA/ui-launch-551-allowance-restart.log" > "$tmp/n-nolist.log"
expect_none "$tmp/n-nolist.log" "allowance + restart without a Failing tests listing"

# Listing names a different test than the one with the allowance record.
sed 's/ArrangementPaneTests.testAccessibilitySizeAtTheDuoIsNotTheArrangement()/ArrangementPaneTests.testCompactCaptureDoesNotShowArrangementPanes()/' \
  "$DATA/ui-launch-551-allowance-restart.log" > "$tmp/n-otherlist.log"
expect_none "$tmp/n-otherlist.log" "a listed test without an allowance record"

# Listing names the hung test and another one that has no record at all.
{ cat "$DATA/ui-launch-551-allowance-restart.log"; } | sed 's/^\tArrangementPaneTests.testAccessibilitySizeAtTheDuoIsNotTheArrangement()$/&\n\tStudioScreenTests.testSomethingElse()/' > "$tmp/n-extra.log"
expect_none "$tmp/n-extra.log" "a hung test listed next to an unexplained failing test"

# An assertion failure anywhere next to the hang: not retried (either test).
{ sed '/^Test Suite .Selected tests. passed/,$d' "$DATA/ui-launch-551-allowance-restart.log"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testOther]' started."
  echo "/Users/runner/StudioScreenTests.swift:9: error: -[AeroDJUITests.StudioScreenTests testOther] : XCTAssertEqual failed: (\"1\") is not equal to (\"2\")"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testOther]' failed (1.000 seconds)."
  sed -n '/^Test Suite .Selected tests. passed/,$p' "$DATA/ui-launch-551-allowance-restart.log"
} > "$tmp/n-assert-other.log"
expect_none "$tmp/n-assert-other.log" "hang next to an assertion failure in another test"

# A real crash reported for another test next to the hang: not retried.
{ sed '/^Test Suite .Selected tests. passed/,$d' "$DATA/ui-launch-551-allowance-restart.log"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testY]' started."
  echo "<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testY] : Crash: AeroDJ (4321): Fatal error: Index out of range"
  sed -n '/^Test Suite .Selected tests. passed/,$p' "$DATA/ui-launch-551-allowance-restart.log"
} > "$tmp/n-crash.log"
expect_none "$tmp/n-crash.log" "hang next to a crash report in another test"

# An allowance hit in a test BODY (last step is a body step, no Tear Down yet) with a recorded
# assertion failure for the same test: never retried, whatever the listing says.
cat > "$tmp/n-body-assert.log" << 'EOF2'
Test Case '-[AeroDJUITests.StudioScreenTests testBody]' started.
    t =     0.04s Start Test at 2026-12-04 17:30:53.578
    t =     0.17s Set Up
    t =     0.19s Open com.aerodj.app
    t =     0.19s     Launch com.aerodj.app
    t =     5.00s Find the "transport.playPause" Button
/Users/runner/StudioScreenTests.swift:72: error: -[AeroDJUITests.StudioScreenTests testBody] : XCTAssertTrue failed - play button missing
Test Case '-[AeroDJUITests.StudioScreenTests testBody]' exceeded execution time allowance of 3 minutes. The test may have hung; check Xcode's test report for additional diagnostics.
Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.

Failing tests:
	StudioScreenTests.testBody()

** TEST EXECUTE FAILED **
EOF2
expect_none "$tmp/n-body-assert.log" "body allowance with an assertion failure"

# The same body hang without any assertion: a real hang in the test, not retried.
grep -v 'XCTAssertTrue failed' "$tmp/n-body-assert.log" > "$tmp/n-body-hang.log"
expect_none "$tmp/n-body-hang.log" "allowance in a test body (last step not launch or teardown)"

# #718 shape but the allowance came before any Tear Down step (a hang in the body's own terminate):
# the teardown rule does not apply.
grep -v 't =   132.55s Tear Down' "$DATA/ui-launch-718-teardown-allowance.log" > "$tmp/n-noteardown.log"
expect_none "$tmp/n-noteardown.log" "allowance before the Tear Down step"

# #718 shape with an assertion failure recorded for the same test: not retried.
{ sed '/exceeded execution time allowance/,$d' "$DATA/ui-launch-718-teardown-allowance.log"
  echo "/Users/runner/LiquidGlassTransportTests.swift:50: error: -[AeroDJUITests.LiquidGlassTransportTests testAllAccessibilitySettingsTransport] : XCTAssertTrue failed - glass missing"
  sed -n '/exceeded execution time allowance/,$p' "$DATA/ui-launch-718-teardown-allowance.log"
} > "$tmp/n-td-assert.log"
expect_none "$tmp/n-td-assert.log" "teardown allowance with an assertion failure"

# #718 shape where another test genuinely failed (Test Case ... failed): not retried.
{ cat "$DATA/ui-launch-718-teardown-allowance.log"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testOther]' failed (3.000 seconds)."
} > "$tmp/n-td-failed.log"
expect_none "$tmp/n-td-failed.log" "teardown allowance next to a failed test"

# The watchdog's fail-fast marker keeps the real #551 log non-retryable.
{ cat "$DATA/ui-launch-551-allowance-restart.log"
  echo "AERODJ-LAUNCH-WATCHDOG-FAILFAST: launch still stuck 31 s after the app was killed"
} > "$tmp/n-failfast.log"
expect_none "$tmp/n-failfast.log" "fail-fast marker"

# A runner restart alone, with a listing but no allowance record, still goes through the existing
# cut-off rule only (unchanged): a listed test that finished is not retried.
cat > "$tmp/n-restart-finished.log" << 'EOF2'
Test Case '-[AeroDJUITests.StudioScreenTests testDone]' started.
Test Case '-[AeroDJUITests.StudioScreenTests testDone]' passed (3.000 seconds).
Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.

Failing tests:
	StudioScreenTests.testDone()

** TEST EXECUTE FAILED **
EOF2
expect_none "$tmp/n-restart-finished.log" "a restart listing of a finished test with no allowance record"

# End to end: the real #551 log reruns exactly that test once, after a reboot, and names the cause.
cat > "$tmp/fake-551-xcodebuild" << 'EOF2'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >> "$CALLS"
echo "--" >> "$CALLS"
echo x >> "$COUNT"
if [[ ${MODE:-} == always || $(wc -l < "$COUNT") -eq 1 ]]; then
  mkdir -p "$BUNDLE"
  cat "$FIXTURE"
  exit 65
fi
exit 0
EOF2
chmod +x "$tmp/fake-551-xcodebuild"
: > "$tmp/count"; : > "$tmp/calls551"
e551=$("$RETRY" -- \
  env FIXTURE="$DATA/ui-launch-551-allowance-restart.log" COUNT="$tmp/count" CALLS="$tmp/calls551" BUNDLE="$tmp/r551.xcresult" \
  "$tmp/fake-551-xcodebuild" -resultBundlePath "$tmp/r551.xcresult" CODE_SIGNING_ALLOWED=NO)
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "#551 shape was not retried exactly once"
grep -qx -- "-only-testing:$T551" "$tmp/calls551" || fail "#551 rerun was not narrowed to the hung test"
[[ $(grep -c -- '-only-testing' "$tmp/calls551") -eq 1 ]] || fail "#551 rerun narrowed to more than one test"
[[ $e551 == *"::warning::Retrying UI tests after a simulator "*"launch hang past the test time allowance: $T551"* ]] \
  || fail "#551 warning was:
$e551"
# A second hang of that shape is not retried again; the original status comes back.
: > "$tmp/count"
set +e
env MODE=always "$RETRY" -- \
  env MODE=always FIXTURE="$DATA/ui-launch-551-allowance-restart.log" COUNT="$tmp/count" CALLS="$tmp/calls551" BUNDLE="$tmp/r551b.xcresult" \
  "$tmp/fake-551-xcodebuild" -resultBundlePath "$tmp/r551b.xcresult" >/dev/null 2>&1
r551b=$?
set -e
[[ $r551b -eq 65 ]] || fail "second #551-shape hang exited $r551b, want 65"
[[ $(wc -l < "$tmp/count") -eq 2 ]] || fail "#551 shape was retried more than once"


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

# #654: the accessibility-snapshot error right after launch ends the test method, so the test's
# checks never ran. Once launchUntilAccessible stops recording it as an expected failure, the test
# fails; rerun just that test once. Lines copied from run 45761387034 (Duo UI, before #655).
cat > "$tmp/ax.log" << 'EOF'
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' started.
    t =    95.85s Waiting 10.0s for Window (First Match) to exist
    t =    96.95s             Requesting snapshot of accessibility hierarchy for app with pid 13417
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/AppWideLayoutTests.swift:27: error: -[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane] : Failed to get matching snapshots: Error getting main window kAXErrorServerNotFound
    t =    99.83s         Capturing element debug description
    t =    99.84s Tear Down
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoLandscapeLibraryTwoPane]' failed (100.195 seconds).
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' started.
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/AppWideLayoutTests.swift:27: error: -[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns] : Failed to get matching snapshots: Timed out while evaluating UI query.
Test Case '-[AeroDJUITests.AppWideLayoutTests testDuoWideLibraryIsTwoReadableColumns]' failed (40.000 seconds).
Test Case '-[AeroDJUITests.LiquidGlassTransportTests testStandardGlassTransport]' passed (14.524 seconds).
** TEST EXECUTE FAILED **
EOF
ax_ids=$("$RETRY" --decide "$tmp/ax.log") || fail "accessibility-snapshot failures should be retried"
expected=$'AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane\nAeroDJUITests/AppWideLayoutTests/testDuoWideLibraryIsTwoReadableColumns'
[[ $ax_ids == "$expected" ]] || fail "AX retry ids were:
$ax_ids"

# An accessibility-snapshot failure next to an assertion failure is not retried.
{ cat "$tmp/ax.log"; cat << 'EOF'
Test Case '-[AeroDJUITests.LiquidGlassTransportTests testReduceMotionTransport]' started.
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/LiquidGlassTransportTests.swift:66: error: -[AeroDJUITests.LiquidGlassTransportTests testReduceMotionTransport] : XCTAssertTrue failed - Play/Pause not hittable (reduce-motion)
Test Case '-[AeroDJUITests.LiquidGlassTransportTests testReduceMotionTransport]' failed (11.000 seconds).
EOF
} > "$tmp/ax-assert.log"
set +e
ax_assert_ids=$("$RETRY" --decide "$tmp/ax-assert.log")
ax_assert_code=$?
set -e
[[ $ax_assert_code -ne 0 && -z $ax_assert_ids ]] || fail "AX failure plus assertion failure must not be retried (code $ax_assert_code, ids $ax_assert_ids)"

# The snapshot phrase inside an assertion message is not the accessibility-server error.
cat > "$tmp/ax-in-assert.log" << 'EOF'
Test Case '-[AeroDJUITests.StudioScreenTests testClosedDarkAppearance]' started.
/Users/runner/work/ai-radio-dj/ai-radio-dj/ios/AeroDJUITests/StudioScreenTests.swift:320: error: -[AeroDJUITests.StudioScreenTests testClosedDarkAppearance] : XCTAssertTrue failed - Failed to get matching snapshots: kAXError
Test Case '-[AeroDJUITests.StudioScreenTests testClosedDarkAppearance]' failed (12.000 seconds).
EOF
set +e
ax_in_assert_ids=$("$RETRY" --decide "$tmp/ax-in-assert.log")
ax_in_assert_code=$?
set -e
[[ $ax_in_assert_code -ne 0 && -z $ax_in_assert_ids ]] || fail "snapshot phrase in an assertion must not be retried (code $ax_in_assert_code)"

# The old absorbed shape (expected failure, test passed, exit 0) is not a failure to classify.
cat > "$tmp/ax-expected.log" << 'EOF'
Test Case '-[AeroDJUITests.LiquidGlassTransportTests testStandardGlassTransport]' started.
XCTExpectFailure: matcher accepted UI Automation Failure: Failed to get matching snapshots: Error getting main window kAXErrorServerNotFound
XCUIApplication+AccessibleLaunch.swift:111: Expected failure in -[AeroDJUITests.LiquidGlassTransportTests testStandardGlassTransport]: Failed to get matching snapshots: Error getting main window kAXErrorServerNotFound
    t =    85.37s Tear Down
Test Case '-[AeroDJUITests.LiquidGlassTransportTests testStandardGlassTransport]' passed (85.969 seconds).
EOF
set +e
ax_expected_ids=$("$RETRY" --decide "$tmp/ax-expected.log")
ax_expected_code=$?
set -e
[[ $ax_expected_code -ne 0 && -z $ax_expected_ids ]] || fail "an expected-failure pass has no failed test to retry (code $ax_expected_code)"

# Pre-review nits (Echo): AX next to a crash report, and AX next to the watchdog's fail-fast.
{ cat "$tmp/ax.log"
  echo "Test Case '-[AeroDJUITests.StudioScreenTests testY]' started."
  echo "<unknown>:0: error: -[AeroDJUITests.StudioScreenTests testY] : Crash: AeroDJ (4321): Fatal error: Index out of range"
} > "$tmp/ax-crash.log"
expect_none "$tmp/ax-crash.log" "AX failure next to a crash report in another test"

{ cat "$tmp/ax.log"
  echo "AERODJ-LAUNCH-WATCHDOG-FAILFAST: launch still stuck 31 s after the app was killed"
} > "$tmp/ax-failfast.log"
expect_none "$tmp/ax-failfast.log" "AX failure next to the watchdog fail-fast marker"

# Warning text: name AX only when an AX error line was there.
cat > "$tmp/fake-xcodebuild-once" << 'EOF'
#!/usr/bin/env bash
set -eu
echo x >> "$COUNT"
n=$(( $(wc -l < "$COUNT") ))
if [[ $n -eq 1 ]]; then
  cat "$FIXTURE"
  exit 65
fi
exit 0
EOF
chmod +x "$tmp/fake-xcodebuild-once"

: > "$tmp/count"
ax_out=$("$RETRY" -- env FIXTURE="$tmp/ax.log" COUNT="$tmp/count" "$tmp/fake-xcodebuild-once")
[[ $ax_out == *'::warning::Retrying UI tests after a simulator accessibility server not reachable after launch: AeroDJUITests/AppWideLayoutTests/testDuoLandscapeLibraryTwoPane, AeroDJUITests/AppWideLayoutTests/testDuoWideLibraryIsTwoReadableColumns'* ]] \
  || fail "AX warning was:
$ax_out"
[[ $ax_out != *'launch timeout'* ]] || fail "AX-only warning also says launch timeout"

# A launch timeout whose log mentions the snapshot phrase outside an error line (for example an
# absorbed warm-up-style expected failure) keeps the plain launch-timeout wording.
{ cat "$tmp/timeout.log"
  echo "XCTExpectFailure: matcher accepted UI Automation Failure: Failed to get matching snapshots: Error getting main window kAXErrorServerNotFound"
} > "$tmp/timeout-ax-mention.log"
: > "$tmp/count"
mention_out=$("$RETRY" -- env FIXTURE="$tmp/timeout-ax-mention.log" COUNT="$tmp/count" "$tmp/fake-xcodebuild-once")
[[ $mention_out == *'::warning::Retrying UI tests after a simulator launch timeout: AeroDJUITests/StudioScreenTests/testAX5DarkAppearance, AeroDJUITests/StudioScreenTests/testAX5LightAppearance'* ]] \
  || fail "launch-timeout warning with an AX mention was:
$mention_out"
[[ $mention_out != *'accessibility server'* ]] || fail "launch-timeout warning names AX although no AX error line matched"

# A launch timeout and an AX failure in the same log: the warning names both.
{ sed '/^\*\* TEST EXECUTE FAILED \*\*/d' "$tmp/timeout.log"
  sed -n '1,20p' "$tmp/ax.log"
  echo "** TEST EXECUTE FAILED **"
} > "$tmp/timeout-ax.log"
: > "$tmp/count"
both_out=$("$RETRY" -- env FIXTURE="$tmp/timeout-ax.log" COUNT="$tmp/count" "$tmp/fake-xcodebuild-once")
[[ $both_out == *'::warning::Retrying UI tests after a simulator launch timeout or accessibility server not reachable after launch: '* ]] \
  || fail "launch-timeout plus AX warning was:
$both_out"

echo "OK: UI launch-timeout retry script tests"
