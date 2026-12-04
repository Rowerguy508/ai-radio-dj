#!/usr/bin/env bash
# A launch-timeout log may be retried. An assertion failure may not,
# including when a launch timeout is in the same log.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RETRY="$SCRIPT_DIR/ui-launch-timeout-retry.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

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

echo "OK: UI launch-timeout retry script tests"
