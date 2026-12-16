import Foundation
import XCTest
@testable import AeroDJCore

/// #727 (-Fry): a next-song start that never reaches `.playing` (the confirm watchdog's 8 s
/// deadline) gets the same recovery as a thrown start (#302 / #610): advance once to `k + 2`
/// with no new intro; a second failure (thrown or timed out), or no `k + 2`, stops with the
/// existing banner. A superseded start is ignored, a late `.playing` after the advance does not
/// advance again, and a start that plays is unchanged. Logic only; Device: NOT TESTED.
final class NextSongConfirmTimeoutAdvanceTests: XCTestCase {

    private let thrown = PlaybackErrorCode(typeName: "MPError", domain: "MPErrorDomain", code: 5)

    /// Polls `.paused` while preparing until the watchdog reports the deadline.
    private func timeOut(_ watchdog: inout PlaybackConfirmWatchdog, current: PlaybackAttemptID?) -> ConfirmStep {
        var step = ConfirmStep.keepWaiting
        for _ in 0..<PlaybackConfirmPolicy.maxPolls {
            step = watchdog.observe(status: .paused, transportIsPreparing: true, currentAttempt: current)
            if step != .keepWaiting { break }
        }
        return step
    }

    /// startNextTrack after song 0: `k + 1` is index 1, in a queue of `count` songs.
    private func run(count: Int, attempts: inout PlaybackAttempts) -> (NextSongStartRun, PlaybackAttemptID) {
        var run = NextSongStartRun(target: 1, generation: attempts.queueGeneration)
        let a = attempts.beginStart()
        run.began(a)
        return (run, a)
    }

    // 1. The watchdog timeout on the first start advances once, with no intro.
    func testWatchdogTimeoutOnFirstNextStartAdvancesOnceToKPlus2() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 4, attempts: &attempts)
        var watchdog = PlaybackConfirmWatchdog(attempt: a1)
        XCTAssertEqual(timeOut(&watchdog, current: attempts.current), .reportTimeoutKeepPlayer)

        let recovery = run.failed(.confirmTimedOut, attempt: a1,
                                  attemptIsCurrent: attempts.ownsLoad(attempt: a1, generation: run.generation),
                                  queueCount: 4)
        XCTAssertEqual(recovery, .retry(nextIndex: 2))
        XCTAssertEqual(run.target, 2)
        XCTAssertEqual(run.retriesUsed, 1)
        XCTAssertFalse(run.isFinished)
        // The advance is a plain `.naturalBoundary` to k+2: no break and no new intro.
        XCTAssertEqual(NextSongStartRun.advanceEvent(for: recovery), .naturalBoundary(nextIndex: 2))
    }

    // 2. A watchdog timeout on the advanced song stops with the banner.
    func testWatchdogTimeoutOnTheAdvancedSongStops() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 5, attempts: &attempts)
        _ = run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 5)
        let a2 = attempts.beginStart()
        run.began(a2)
        var watchdog = PlaybackConfirmWatchdog(attempt: a2)
        XCTAssertEqual(timeOut(&watchdog, current: attempts.current), .reportTimeoutKeepPlayer)

        let recovery = run.failed(.confirmTimedOut, attempt: a2,
                                  attemptIsCurrent: attempts.ownsLoad(attempt: a2, generation: run.generation),
                                  queueCount: 5)
        guard case .stop = recovery else { return XCTFail("expected stop, got \(recovery)") }
        XCTAssertTrue(run.isFinished)
        XCTAssertEqual(run.target, 2, "no second advance to k+3")
        XCTAssertNil(NextSongStartRun.advanceEvent(for: recovery))
    }

    func testWatchdogTimeoutWithNoKPlus2Stops() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 2, attempts: &attempts)
        let recovery = run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 2)
        guard case .stop = recovery else { return XCTFail("expected stop, got \(recovery)") }
        XCTAssertTrue(run.isFinished)
    }

    // 3. A thrown failure then a watchdog timeout counts as 2 (and the reverse).
    func testThrownThenWatchdogTimeoutCountsAsTwoAndStops() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 6, attempts: &attempts)
        XCTAssertEqual(run.failed(.threw(thrown), attempt: a1, attemptIsCurrent: true, queueCount: 6),
                       .retry(nextIndex: 2))
        let a2 = attempts.beginStart()
        run.began(a2)
        let recovery = run.failed(.confirmTimedOut, attempt: a2, attemptIsCurrent: true, queueCount: 6)
        guard case .stop = recovery else { return XCTFail("expected stop, got \(recovery)") }
        XCTAssertEqual(run.retriesUsed, 1)
    }

    func testWatchdogTimeoutThenThrownCountsAsTwoAndStopsWithTheThrownBanner() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 6, attempts: &attempts)
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 6),
                       .retry(nextIndex: 2))
        let a2 = attempts.beginStart()
        run.began(a2)
        XCTAssertEqual(run.failed(.threw(thrown), attempt: a2, attemptIsCurrent: true, queueCount: 6),
                       .stop(banner: "Could not start the next song: MPError MPErrorDomain code 5. attempt=\(a2.number)"))
    }

    // 4. A superseded start is ignored.
    func testSupersededTimeoutIsIgnored() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 4, attempts: &attempts)
        attempts.userChangedQueue()          // a song tap or skip replaced the queue
        _ = attempts.beginStart()
        let recovery = run.failed(.confirmTimedOut, attempt: a1,
                                  attemptIsCurrent: attempts.ownsLoad(attempt: a1, generation: run.generation),
                                  queueCount: 4)
        XCTAssertEqual(recovery, .ignore)
        XCTAssertEqual(run.retriesUsed, 0)
        XCTAssertNil(NextSongStartRun.advanceEvent(for: recovery))
    }

    func testTimeoutForAnAttemptThisRunDoesNotOwnIsIgnored() {
        var attempts = PlaybackAttempts()
        var (run, _) = run(count: 4, attempts: &attempts)
        let other = attempts.beginStart()   // e.g. a user resume, not this next-song start
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: other, attemptIsCurrent: true, queueCount: 4), .ignore)
        XCTAssertEqual(run.target, 1)
    }

    // 5. A late reach-playing after the timeout does not double-advance.
    func testLatePlayingAfterTheTimeoutAdvanceDoesNotAdvanceAgain() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 5, attempts: &attempts)
        var old = PlaybackConfirmWatchdog(attempt: a1)
        XCTAssertEqual(timeOut(&old, current: attempts.current), .reportTimeoutKeepPlayer)
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 5),
                       .retry(nextIndex: 2))
        let a2 = attempts.beginStart()
        run.began(a2)

        // k+1 finally plays: its watchdog is superseded, and the run ignores it.
        XCTAssertEqual(old.observe(status: .playing, transportIsPreparing: true, currentAttempt: attempts.current),
                       .superseded)
        run.confirmed(a1)
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: false, queueCount: 5), .ignore)
        XCTAssertEqual(run.target, 2)
        XCTAssertEqual(run.retriesUsed, 1)
        XCTAssertFalse(run.isFinished, "k+2 is still the start in flight")
    }

    // 6. An already-playing start is unchanged.
    func testAStartThatPlaysIsUnchangedAndNeverAdvances() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 4, attempts: &attempts)
        var watchdog = PlaybackConfirmWatchdog(attempt: a1)
        XCTAssertEqual(watchdog.observe(status: .playing, transportIsPreparing: true, currentAttempt: attempts.current),
                       .confirmed)
        run.confirmed(a1)
        XCTAssertTrue(run.isFinished)
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 4), .ignore)
        XCTAssertEqual(run.target, 1)
        XCTAssertEqual(run.retriesUsed, 0)
    }

    /// Both failure kinds go through the one policy (`NextSongStartFailure.decide`).
    func testBothFailureKindsShareTheOneRetryPolicy() {
        XCTAssertEqual(NextSongStartFailure.maxRetries, 1)
        for failure in [NextSongStartRun.Failure.threw(thrown), .confirmTimedOut] {
            var attempts = PlaybackAttempts()
            var (run, a1) = run(count: 4, attempts: &attempts)
            XCTAssertEqual(run.failed(failure, attempt: a1, attemptIsCurrent: true, queueCount: 4),
                           NextSongStartFailure.decide(code: failure.code, attempt: a1.number, attemptIsCurrent: true,
                                                       failedIndex: 1, queueCount: 4, retriesUsed: 0))
        }
    }

    // #727 nit 5 (Atlas): after a retry the run owns no attempt until the next start begins, so a
    // late timeout for the old attempt is ignored and does not spend or finish anything.
    func testTimeoutForTheOldAttemptAfterARetryIsIgnoredAndKeepsTheRun() {
        var attempts = PlaybackAttempts()
        var (run, a1) = run(count: 5, attempts: &attempts)
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 5),
                       .retry(nextIndex: 2))
        XCTAssertNil(run.attempt, "no attempt is owned between a retry and the next start")
        XCTAssertEqual(run.failed(.confirmTimedOut, attempt: a1, attemptIsCurrent: true, queueCount: 5), .ignore)
        XCTAssertEqual(run.retriesUsed, 1)
        XCTAssertEqual(run.target, 2)
        XCTAssertFalse(run.isFinished, "the ignored late timeout must not end the run")
    }

    // App wiring, Atlas nits 1-4 (source checks: these live in the app target).
    private func musicSource() throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repoRoot.appendingPathComponent("AeroDJ/MusicKitService.swift"), encoding: .utf8)
    }

    private func body(of signature: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: signature), "missing \(signature)")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// Nit 1: the stalled song's break and talk-over do not survive the advance, as in `skip()`.
    func testTheTimeoutAdvanceStopsTheStalledSongsBreakLikeSkip() throws {
        let b = try body(of: "private func nextStartTimedOut(_ attempt: PlaybackAttemptID, fellBack: Bool) -> Bool {", in: try musicSource())
        let stop = try XCTUnwrap(b.range(of: "onBreakMustStop?(nil)"))
        let skipped = try XCTUnwrap(b.range(of: "onSongSkipped?(failedIndex)"))
        let send = try XCTUnwrap(b.range(of: "send(advance)"))
        XCTAssertLessThan(stop.lowerBound, send.lowerBound)
        XCTAssertLessThan(skipped.lowerBound, send.lowerBound)
    }

    /// Nit 2: a new attempt and a user pause cancel the next-start watch (not the shared cancel).
    func testNewAttemptAndPauseCancelTheNextStartWatch() throws {
        let src = try musicSource()
        XCTAssertTrue(try body(of: "private func beginAttempt(userChangedQueue: Bool) -> PlaybackAttemptID {", in: src)
            .contains("cancelNextStartConfirm()"))
        XCTAssertTrue(try body(of: "    func pause() {", in: src).contains("cancelNextStartConfirm()"))
        XCTAssertFalse(try body(of: "private func cancelPlaybackConfirmTimeout() {", in: src)
            .contains("nextStartConfirmTask"), "applyStartFailure calls cancelPlaybackConfirmTimeout")
    }

    /// Nit 3: a DJ break leaves transport `.playing`, so the owed check also requires no break.
    func testTheOwedCheckExcludesAnActiveBreak() throws {
        let b = try body(of: "private func armNextStartConfirm(for attempt: PlaybackAttemptID", in: try musicSource())
        XCTAssertTrue(b.contains("&& !self.isBreakActive"))
    }

    /// Nit 4: the retry carries the real fell-back-to-old-queue flag.
    func testTheRetryCarriesTheRealFellBackFlag() throws {
        let src = try musicSource()
        XCTAssertFalse(src.contains("runNextStart(fellBackToOldQueue: false, resumingAfter: attempt)"))
        XCTAssertTrue(src.contains("runNextStart(fellBackToOldQueue: fellBack, resumingAfter: attempt)"))
    }

    // App wiring (source check: the watchdog and the loop live in the app target).
    func testAppRoutesTheWatchdogTimeoutThroughTheNextSongRun() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let music = try String(contentsOf: repoRoot.appendingPathComponent("AeroDJ/MusicKitService.swift"), encoding: .utf8)
        XCTAssertTrue(music.contains("case .reportTimeoutKeepPlayer:\n                    if self.nextStartTimedOut(attempt, fellBack: fellBack) { return }\n                    self.reportConfirmProblem(.confirmDeadline(last: status), attempt: attempt)"))
        XCTAssertTrue(music.contains("run.failed(.confirmTimedOut"))
        XCTAssertTrue(music.contains("failedRun.failed(.threw(code)"))
    }
}
