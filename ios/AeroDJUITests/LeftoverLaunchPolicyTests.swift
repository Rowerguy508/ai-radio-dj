import XCTest

/// Pure policy tests for leftover launch/terminate decisions. They do not
/// launch the app or touch a simulator.
final class LeftoverLaunchPolicyTests: XCTestCase {
    func testNotRunningLaunchesImmediatelyEvenAfterAPriorFailedTerminate() {
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: true, isRunningForeground: false, afterFailedTerminate: false),
            .launchImmediately
        )
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: true, isRunningForeground: false, afterFailedTerminate: true),
            .launchImmediately
        )
    }

    func testForegroundLeftoverTerminatesOnceThenWaits() {
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: false, isRunningForeground: true, afterFailedTerminate: false),
            .terminateThenWait
        )
    }

    func testStuckForegroundLeftoverSkipsLaunchAndDoesNotTerminateAgain() {
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: false, isRunningForeground: true, afterFailedTerminate: true),
            .skipLaunch
        )
    }

    func testNonForegroundLeftoverWaitsWithoutTerminate() {
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: false, isRunningForeground: false, afterFailedTerminate: false),
            .waitForNonForegroundExit
        )
    }

    func testStuckNonForegroundLeftoverSkipsLaunch() {
        XCTAssertEqual(
            LeftoverLaunchPolicy.decide(isNotRunning: false, isRunningForeground: false, afterFailedTerminate: true),
            .skipLaunch
        )
    }

    // MARK: - Teardown terminate (bounded)

    func testHealthyForegroundSessionStillTerminatesAtTeardown() {
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: 12, relaunched: false),
            .terminate
        )
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: TeardownTerminatePolicy.slowLaunchSeconds, relaunched: false),
            .terminate,
            "exactly at the threshold is still healthy"
        )
    }

    func testUnknownLaunchTimeKeepsTheOldTerminate() {
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: nil, relaunched: false),
            .terminate
        )
    }

    func testSlowForegroundSessionLeavesTheProcessForTheNextLaunch() {
        // #718 job 144965156044 launched in about 43 s; #611 job 145030913449 in about 64 s.
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: 43, relaunched: false),
            .leaveForNextLaunch
        )
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: 64, relaunched: false),
            .leaveForNextLaunch
        )
    }

    func testAccessibilityRelaunchLeavesTheProcessEvenWhenFast() {
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: true, launchSeconds: 5, relaunched: true),
            .leaveForNextLaunch
        )
    }

    func testNonForegroundProcessIsStillTerminatedAtTeardown() {
        // launchAfterLeftoverExits() only evicts a foreground leftover, so a backgrounded one must go now.
        XCTAssertEqual(
            TeardownTerminatePolicy.decide(isRunningForeground: false, launchSeconds: 64, relaunched: true),
            .terminate
        )
    }
}
