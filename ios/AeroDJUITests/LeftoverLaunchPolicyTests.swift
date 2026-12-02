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
}
