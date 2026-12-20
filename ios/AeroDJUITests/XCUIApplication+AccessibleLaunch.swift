import Foundation
import XCTest

extension XCUIApplication {
    /// #654 hosted-Mac Duo UI flake: right after launch the simulator's accessibility server is
    /// sometimes not reachable yet, and the first snapshot query fails with
    /// "Failed to get matching snapshots: Timed out / Error getting main window kAXError…".
    ///
    /// Launches (via `launchAfterLeftoverExits`), waits for the app to reach the foreground, then
    /// waits for its main window and `readyIdentifier` before any test query runs.
    ///
    /// The accessibility-snapshot error ends the test method where it happens, so nothing after it
    /// in this helper, or in the test body, runs. Until this change that error was recorded as an
    /// expected failure, which turned the aborted test into a pass that had checked nothing: in
    /// every stored Duo/iPad job log with the error (179 absorbed errors, 0 relaunches) the next
    /// lines are "Capturing element debug description" and "Tear Down", then "passed". The error is
    /// now left as a failure. The test fails, visibly, and ios/scripts/ui-launch-timeout-retry.sh
    /// reruns just that test once (after a simulator reboot) when every failed test failed with
    /// this error. A failure on the rerun still fails the job. Nothing is skipped.
    ///
    /// A plain timeout (no accessibility error) still fails here with no retry from this helper.
    @MainActor
    func launchUntilAccessible(readyIdentifier: String, in test: XCTestCase,
                               timeout: TimeInterval = 30) {
        launchUntilAccessible(readyIdentifiers: [readyIdentifier], in: test, timeout: timeout)
    }

    /// Same as `launchUntilAccessible(readyIdentifier:in:timeout:)`, but the probe is ready
    /// when any of `readyIdentifiers` is present. For a launch helper shared across capture
    /// scenarios or layouts that do not share one identifier.
    @MainActor
    func launchUntilAccessible(readyIdentifiers: [String], in test: XCTestCase,
                               timeout: TimeInterval = 30) {
        let readyLabel = readyIdentifiers.joined(separator: ", ")
        // Cleanup (`terminateAtTeardown()`) reads this to tell a degraded session from a healthy one.
        let started = Date()
        defer { LaunchHealth.record(self, seconds: Date().timeIntervalSince(started), relaunched: false) }
        launchAfterLeftoverExits(in: test)
        if !probe(readyIdentifiers: readyIdentifiers, timeout: timeout) {
            XCTFail("App not accessible after launch (\(readyLabel)): not ready within \(Int(timeout)) s, state \(state.rawValue)")
        }
    }

    /// True once the app is in the foreground with its main window and any of
    /// `readyIdentifiers` present. A single identifier uses `waitForExistence`, same as before.
    @MainActor
    private func probe(readyIdentifiers: [String], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        guard wait(for: .runningForeground, timeout: timeout) else { return false }
        guard windows.firstMatch.waitForExistence(timeout: max(1, deadline.timeIntervalSinceNow)) else { return false }
        let remaining = max(1, deadline.timeIntervalSinceNow)
        let query = descendants(matching: .any)
        if readyIdentifiers.count == 1 {
            return query[readyIdentifiers[0]].waitForExistence(timeout: remaining)
        }
        let end = Date().addingTimeInterval(remaining)
        while Date() < end {
            if readyIdentifiers.contains(where: { query[$0].exists }) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return readyIdentifiers.contains(where: { query[$0].exists })
    }
}
