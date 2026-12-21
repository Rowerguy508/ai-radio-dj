import Foundation
import XCTest
@testable import AeroDJCore

/// #304 R2, written as the issue states the claim (Echo, on integration/device-duo at 00b12bb8, after
/// #645 landed the foreground retry and #302 the k+2 advance).
///
/// - R2 claim: an audio start that fails in the background after a break (`setActive` or `play` throws)
///   must get a bounded retry or a visible error, never a silent one. The issue's test: a session-step
///   policy test.
///
/// `ForegroundResumeRetryTests` pins each rule of the policy alone. This file adds (1) the whole
/// lifecycle through the real Core types and (2) the pins on how `MusicKitService` drives the policy,
/// which nothing pinned: the policy is only as good as its call sites. The visible error itself is
/// `reportError` in the same catch. Device: NOT TESTED (whether iOS actually throws in the background
/// is not reproducible on Linux).
final class Issue304R2ClaimTests: XCTestCase {

    // MARK: - The claim, end to end, through the real policy and attempt counter

    /// What `MusicKitService` holds for R2: the attempt counter, the retry policy, and the visible error.
    private struct Phone {
        var attempts = PlaybackAttempts()
        var retry = ForegroundResumeRetry()
        var visibleError: String?
        var resumeStarts = 0

        /// `completeNarration`: the break ended and the music should come back.
        mutating func breakEnds() {
            retry.breakEnded(resumesMusic: NarrationResumeDecision(resumeMusic: true, audioEvent: nil,
                                                                   playbackEvent: .finished).resumeMusic)
        }

        /// `resumeIfAllowed` that throws: the error is shown, and the policy decides about a retry.
        mutating func resumeThrows() -> ForegroundResumeRetry.FailureDecision {
            let afterBreak = retry.takeBreakResume()
            let attempt = attempts.beginStart()
            retry.attemptBegan(attempt)
            resumeStarts += 1
            visibleError = "Couldn't start playback"
            return retry.resumeFailed(attempt: attempt, generation: attempts.queueGeneration, afterBreak: afterBreak)
        }

        /// `sceneBecameActive` -> `retryFailedBreakResumeIfArmed`.
        mutating func foregrounds() -> ForegroundResumeRetry.ForegroundDecision {
            retry.sceneBecameActive(current: attempts.current, generation: attempts.queueGeneration, mayAutoResume: true)
        }

        /// The retry's `resumeIfAllowed` begins a start; MusicKit confirms it or it throws.
        mutating func retryRuns(confirmed: Bool) -> ForegroundResumeRetry.FailureDecision? {
            let afterBreak = retry.takeBreakResume()
            let attempt = attempts.beginStart()
            retry.attemptBegan(attempt)
            resumeStarts += 1
            if confirmed {
                if retry.confirmed(attempt) { visibleError = nil }
                return nil
            }
            return retry.resumeFailed(attempt: attempt, generation: attempts.queueGeneration, afterBreak: afterBreak)
        }
    }

    /// Backgrounded through a break whose resume throws: the error is visible at once, one retry is
    /// armed, and when the app returns it runs once and, confirmed, clears the error.
    func testR2ABackgroundPostBreakFailureIsVisibleThenRetriedOnceAndHeals() {
        var phone = Phone()
        phone.retry.sceneEnteredBackground()
        phone.breakEnds()
        XCTAssertEqual(phone.resumeThrows(), .keepErrorRetryInForeground)
        XCTAssertNotNil(phone.visibleError, "never silent: the error is shown the moment the resume throws")

        XCTAssertEqual(phone.foregrounds(), .retryResume)
        XCTAssertNil(phone.retryRuns(confirmed: true))
        XCTAssertNil(phone.visibleError, "a confirmed retry clears the error it retried")
        XCTAssertEqual(phone.resumeStarts, 2, "one failed start and exactly one retry")

        phone.retry.sceneEnteredBackground()
        XCTAssertEqual(phone.foregrounds(), .none, "nothing is left to retry on the next foreground")
        XCTAssertEqual(phone.resumeStarts, 2)
    }

    /// The retry is bounded: when it throws too, the error stays and no third start is ever armed,
    /// however often the app goes back and forth.
    func testR2AFailedRetryIsFinalAndTheErrorStaysVisible() {
        var phone = Phone()
        phone.retry.sceneEnteredBackground()
        phone.breakEnds()
        _ = phone.resumeThrows()
        XCTAssertEqual(phone.foregrounds(), .retryResume)
        XCTAssertEqual(phone.retryRuns(confirmed: false), .keepError)
        XCTAssertNotNil(phone.visibleError, "a failed retry keeps the visible error")
        for _ in 0..<3 {
            phone.retry.sceneEnteredBackground()
            XCTAssertEqual(phone.foregrounds(), .none)
        }
        XCTAssertEqual(phone.resumeStarts, 2, "bounded: one failure and one retry")
    }

    /// A failure that is not a background post-break resume is visible but not retried
    /// (a foreground failure is already in front of the listener).
    func testR2AForegroundFailureIsVisibleAndNotRetried() {
        var phone = Phone()
        phone.breakEnds()
        XCTAssertEqual(phone.resumeThrows(), .keepError)
        XCTAssertNotNil(phone.visibleError)
        XCTAssertEqual(phone.foregrounds(), .none)
    }

    /// The retry never overrides the listener: a pause, a skip or a new song since the failure drops it.
    func testR2TheRetryNeverOverridesAListenerWhoMovedOn() {
        var paused = Phone()
        paused.retry.sceneEnteredBackground()
        paused.breakEnds()
        _ = paused.resumeThrows()
        paused.retry.userIntervened()
        XCTAssertEqual(paused.foregrounds(), .none)

        var skipped = Phone()
        skipped.retry.sceneEnteredBackground()
        skipped.breakEnds()
        _ = skipped.resumeThrows()
        skipped.attempts.userChangedQueue()
        XCTAssertEqual(skipped.foregrounds(), .dropped(.queueChanged))

        var newSong = Phone()
        newSong.retry.sceneEnteredBackground()
        newSong.breakEnds()
        _ = newSong.resumeThrows()
        let started = newSong.attempts.beginStart()
        newSong.retry.attemptBegan(started)
        XCTAssertEqual(newSong.foregrounds(), .none, "a newer start clears the armed retry")
    }

    // MARK: - How MusicKitService drives the policy (source pins; no device)

    private static let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func service() throws -> String {
        try String(contentsOf: Self.ios.appendingPathComponent("AeroDJ/MusicKitService.swift"), encoding: .utf8)
    }

    /// The text of the member that starts at `signature`, up to the next member at the same indent.
    private func body(_ signature: String, in text: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(text.range(of: signature), "missing \(signature)", file: file, line: line)
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// The resume asks whether it follows a break before any early return, so a skipped
    /// or refused resume still consumes the flag.
    func testR2TheResumeAsksIfItFollowsABreakBeforeAnyEarlyReturn() throws {
        let resume = try body("func resumeIfAllowed() async {", in: try service())
        let ask = try XCTUnwrap(resume.range(of: "foregroundRetry.takeBreakResume()"))
        let firstReturn = try XCTUnwrap(resume.range(of: "return"))
        XCTAssertLessThan(ask.lowerBound, firstReturn.lowerBound)
    }

    /// A thrown resume shows the error first, then reports to the policy with the break flag, the
    /// attempt and the queue generation. The error is never conditional on the retry.
    func testR2AThrownResumeShowsTheErrorAndReportsToThePolicy() throws {
        let resume = try body("func resumeIfAllowed() async {", in: try service())
        let catchBlock = try XCTUnwrap(resume.range(of: "} catch {"))
        let tail = String(resume[catchBlock.lowerBound...])
        let shown = try XCTUnwrap(tail.range(of: "reportError(Self.playbackFailureMessage(error, attempt: attempt))"))
        let reported = try XCTUnwrap(tail.range(of: "foregroundRetry.resumeFailed(attempt: attempt, generation: attempts.queueGeneration,"))
        XCTAssertLessThan(shown.lowerBound, reported.lowerBound)
        XCTAssertTrue(tail.contains("afterBreak: afterBreak)"))
        XCTAssertFalse(tail[..<shown.lowerBound].contains("foregroundRetry"),
                       "nothing about the retry can return before the error is shown")
    }

    /// The break's end tells the policy whether music resumes, from the same decision `completeNarration` acts on.
    func testR2ABreakEndTellsThePolicyWhetherTheMusicResumes() throws {
        let end = try body("func completeNarration(_ decision: NarrationResumeDecision, deactivate: Bool = true) {", in: try service())
        XCTAssertTrue(end.contains("foregroundRetry.breakEnded(resumesMusic: decision.resumeMusic)"))
    }

    /// The scene hooks reach the policy, and the retry runs the ordinary resume once, then hands back.
    func testR2TheSceneHooksReachThePolicyAndTheRetryRunsTheOrdinaryResumeOnce() throws {
        let text = try service()
        XCTAssertTrue(try body("func sceneEnteredBackground() {", in: text).contains("foregroundRetry.sceneEnteredBackground()"))
        XCTAssertTrue(try body("func sceneBecameActive() {", in: text).contains("retryFailedBreakResumeIfArmed()"))
        let retry = try body("private func retryFailedBreakResumeIfArmed() {", in: text)
        XCTAssertTrue(retry.contains("foregroundRetry.sceneBecameActive(current: attempts.current, generation: attempts.queueGeneration,"))
        XCTAssertTrue(retry.contains("mayAutoResume: sessionPolicy.mayAutoResume) == .retryResume else { return }"))
        let run = try XCTUnwrap(retry.range(of: "await self.resumeIfAllowed()"))
        let back = try XCTUnwrap(retry.range(of: "self.foregroundRetry.retryReturned()"))
        XCTAssertLessThan(run.lowerBound, back.lowerBound)
        XCTAssertEqual(retry.components(separatedBy: "resumeIfAllowed()").count - 1, 1, "one resume per armed retry")
    }

    /// A pause and a new queue both drop an armed retry.
    func testR2APauseAndANewQueueDropTheArmedRetry() throws {
        let text = try service()
        XCTAssertTrue(try body("func pause() {", in: text).contains("foregroundRetry.userIntervened()"))
        XCTAssertTrue(try body("func play(_ tracks: [Track], station: StationRef? = nil) async throws {", in: text)
            .contains("foregroundRetry.userIntervened()"))
    }

    /// Every start is reported to the policy (so a newer start supersedes the armed retry), and a
    /// confirmed retry clears the visible error it was retrying.
    func testR2EveryStartIsReportedAndAConfirmedRetryClearsTheError() throws {
        let text = try service()
        XCTAssertTrue(try body("private func beginAttempt(userChangedQueue: Bool) -> PlaybackAttemptID {", in: text)
            .contains("foregroundRetry.attemptBegan(attempt)"))
        let confirm = try body("private func confirmStart(_ attempt: PlaybackAttemptID) {", in: text)
        let asked = try XCTUnwrap(confirm.range(of: "let retryConfirmed = foregroundRetry.confirmed(attempt)"))
        let cleared = try XCTUnwrap(confirm.range(of: "} else if retryConfirmed {\n            lastError = nil\n            send(.errorCleared)"))
        XCTAssertLessThan(asked.lowerBound, cleared.lowerBound)
    }
}
