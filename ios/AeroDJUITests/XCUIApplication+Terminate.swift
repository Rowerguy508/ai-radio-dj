import XCTest

/// Set when `terminateIfRunning()` times out with the process still running.
/// `launchAfterLeftoverExits()` consults this so a later `launch()` does not
/// hit XCTest's un-retried "Failed to terminate" path on a leftover that is
/// still `.runningForeground` (Refs #693).
@MainActor
private enum StuckProcess {
    static var afterFailedTerminate = false
}

/// Thread-safe flag for the expected-failure issue matcher (Swift 6: the matcher may run off the
/// main actor, so it must not capture a plain `var`).
private final class TerminateIssueFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var matched = false
    func set() { lock.lock(); matched = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return matched }
}

/// How `launchAfterLeftoverExits()` should treat the current process, isolated
/// so it can be unit-tested without a simulator.
enum LeftoverLaunchDecision: Equatable {
    /// No process is running; `launch()` is safe.
    case launchImmediately
    /// A non-foreground leftover may still be exiting; wait, then launch or fail closed.
    case waitForNonForegroundExit
    /// A foreground leftover will not exit on its own; terminate once, wait, then launch or fail closed.
    case terminateThenWait
    /// A prior terminate already failed and the process is still running; do not terminate or launch again.
    case skipLaunch
}

enum LeftoverLaunchPolicy {
    static func decide(isNotRunning: Bool, isRunningForeground: Bool,
                       afterFailedTerminate: Bool) -> LeftoverLaunchDecision {
        if isNotRunning { return .launchImmediately }
        if afterFailedTerminate { return .skipLaunch }
        if isRunningForeground { return .terminateThenWait }
        return .waitForNonForegroundExit
    }
}

extension XCUIApplication {
    /// How long to wait for a leftover or just-terminated process to leave.
    /// One such wait is used per evict attempt; the total added wait is 10 s.
    private static let exitWait: TimeInterval = 10

    /// Terminates only when the app is still running, then waits up to 10 s for
    /// `.notRunning` so the next `launch()` does not find a leftover process.
    /// Use this in place of `terminate()`. It calls `terminate()` at most once
    /// per stuck process: a second call would hit XCTest's un-retried
    /// "Failed to terminate" path.
    ///
    /// `terminate()` itself XCTFails when it cannot evict the process. That
    /// failure is absorbed only when the process then reaches `.notRunning`
    /// within `exitWait` (the process did leave; the XCTest error is stale).
    /// If the wait times out, the test fails and this returns `false` so
    /// callers do not launch into the leftover (Refs #693).
    ///
    /// `terminate()`'s "Failed to terminate" is an XCTFail. XCTExpectFailure
    /// records it as expected, but when the running test's
    /// `continueAfterFailure` is false (AppWideLayoutTests, StudioScreenTests,
    /// ArrangementPaneTests, LiquidGlassTransportTests, and the other layout
    /// classes) that XCTFail still ends the test method. `waitUntilNotRunning()`
    /// never runs, a later `launch()` is skipped, and XCTest can record a pass
    /// (run 46448926255, testDuoWideStationsIsAGridOfTheCarouselCards).
    /// Raise `continueAfterFailure` only around that expected `terminate()`,
    /// on the `test` the caller passes (`self`), then restore it before
    /// `waitUntilNotRunning()` and before the "Process did not exit" XCTFail,
    /// so those still stop the test. Do not raise it around
    /// `launchAfterLeftoverExits()`: `.skipLaunch`'s XCTFail must still return
    /// out of the helper (#703 fail-closed).
    @MainActor
    @discardableResult
    func terminateIfRunning(in test: XCTestCase) -> Bool {
        guard state != .notRunning else {
            StuckProcess.afterFailedTerminate = false
            return true
        }
        if StuckProcess.afterFailedTerminate {
            return false
        }
        let flag = TerminateIssueFlag()
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { issue in
            let isTerm = issue.compactDescription.contains("Failed to terminate")
            if isTerm { flag.set() }
            return isTerm
        }
        let previous = test.continueAfterFailure
        do {
            test.continueAfterFailure = true
            defer { test.continueAfterFailure = previous }
            XCTExpectFailure("XCTest may report Failed to terminate while the process is still leaving", options: options) {
                terminate()
            }
        }
        if waitUntilNotRunning() {
            StuckProcess.afterFailedTerminate = false
            return true
        }
        StuckProcess.afterFailedTerminate = true
        XCTFail("Process did not exit within \(Int(Self.exitWait)) s after terminate() (bundle com.aerodj.app, state \(state.rawValue)); launch skipped")
        return false
    }

    /// If a leftover process is already on its way out (not in the foreground),
    /// waits up to 10 s for it to exit, then calls `launch()`. A live foreground
    /// leftover never exits on its own, so this terminates once (via
    /// `terminateIfRunning()`) and waits the same bound, instead of calling
    /// `launch()` and hitting XCTest's un-retried ~60 s "Failed to terminate"
    /// path (Terminate.swift:34 on f1b67e9a; Refs #693).
    /// If that wait times out, the leftover is still running: the test fails
    /// and `launch()` is not called.
    /// If a prior `terminateIfRunning()` already failed to evict the process,
    /// this fails immediately and does not call `terminate()` or `launch()`,
    /// including when the leftover is `.runningForeground`.
    @MainActor
    func launchAfterLeftoverExits(in test: XCTestCase) {
        switch LeftoverLaunchPolicy.decide(
            isNotRunning: state == .notRunning,
            isRunningForeground: state == .runningForeground,
            afterFailedTerminate: StuckProcess.afterFailedTerminate
        ) {
        case .launchImmediately:
            StuckProcess.afterFailedTerminate = false
            launch()
        case .waitForNonForegroundExit:
            if !waitUntilNotRunning() {
                XCTFail("Leftover process did not exit within \(Int(Self.exitWait)) s (bundle com.aerodj.app, state \(state.rawValue)); launch skipped")
                return
            }
            launch()
        case .terminateThenWait:
            guard terminateIfRunning(in: test) else { return }
            launch()
        case .skipLaunch:
            XCTFail("A prior terminate() left a stuck process (bundle com.aerodj.app, state \(state.rawValue)); launch skipped")
        }
    }

    @MainActor
    private func waitUntilNotRunning() -> Bool {
        let deadline = Date().addingTimeInterval(Self.exitWait)
        while state != .notRunning {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }
}
