import Foundation
import XCTest
@testable import AeroDJCore

/// #377 (-Fry): edge cases of the shipped interruption path (#379, #563), pinned test-only.
/// The line boundary (a notice right as a line ends or the next starts), the last line, and a
/// stop or skip while the break is paused and not yet held. No production code changed here.
/// Linux green is not device evidence.
final class BreakInterruptionEdgeTests: XCTestCase {
    // MARK: Helpers

    /// A boundary break with `count` lines, `seconds` each, line 0 on air at t = 0.
    private func timeline(lines count: Int, seconds: Double = 5) -> BreakLineTimeline {
        var t = BreakLineTimeline()
        t.start(lineSeconds: Array(repeating: seconds, count: count), at: 0)
        return t
    }

    private func speaking(at line: Int, of count: Int) -> BreakInterruptionState {
        var s = BreakInterruptionState()
        s.breakStarted(.boundary)
        for i in 0...line { s.lineStarted(i) }
        XCTAssertLessThan(line, count)
        return s
    }

    private func appSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text between `signature`'s opening brace and its matching closing brace.
    private func body(_ source: String, _ signature: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: signature), "missing \(signature)")
        let open = try XCTUnwrap(source.range(of: "{", range: start.upperBound..<source.endIndex))
        var depth = 1
        var i = open.upperBound
        while i < source.endIndex {
            let c = source[i]
            if c == "{" { depth += 1 } else if c == "}" { depth -= 1; if depth == 0 { break } }
            i = source.index(after: i)
        }
        return String(source[open.upperBound..<i])
    }

    // MARK: Between lines

    /// A notice at the very instant a line ends belongs to the line that just started.
    func testBeganExactlyAtALineEndPausesTheNextLineAndResumesIt() {
        var t = timeline(lines: 3)
        t.advance(to: 5)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1)])
        XCTAssertEqual(t.began(at: 5), .pause(line: 1))
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 15), .playAcknowledgement(thenLine: 1))
        t.advance(to: 17)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1), .acknowledgement, .scriptLine(1)])
        XCTAssertFalse(t.events.contains(.scriptLine(2)), "never skips ahead")
        XCTAssertFalse(t.events.dropFirst().contains(.scriptLine(0)), "never restarts the whole break")
    }

    /// A notice just before a line ends: the line is still the interrupted one. The next line
    /// does not start while paused, however long the pause, and the resume replays this line.
    func testBeganJustBeforeALineEndsHoldsTheNextLineAndResumesTheInterruptedOne() {
        var t = timeline(lines: 3)
        t.advance(to: 4.9)
        XCTAssertEqual(t.began(at: 4.9), .pause(line: 0))
        t.advance(to: 500)
        XCTAssertEqual(t.events, [.scriptLine(0)], "the due next line does not start while paused")
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: false, at: 600), .resume(fromLine: 0))
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(0)])
        t.advance(to: 606)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(0), .scriptLine(1)], "then the script goes on in order")
    }

    /// The adapter's `clipFinished` guard covers a finish callback already in flight when the
    /// pause came in. Then the next `lineStarted` must not move the paused line.
    func testALateLineStartWhilePausedDoesNotMoveTheInterruptedLine() {
        var s = speaking(at: 1, of: 4)
        XCTAssertEqual(s.interruptionBegan(at: 0), .pause(line: 1))
        s.lineStarted(2)
        s.lineStarted(3)
        XCTAssertEqual(s.phase, .paused(line: 1))
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: false, at: 10), .resume(fromLine: 1))
    }

    func testALateLineStartWhileHeldDoesNotMoveTheHeldLineOrRestartAnything() {
        var s = speaking(at: 1, of: 4)
        _ = s.interruptionBegan(at: 0)
        XCTAssertEqual(s.interruptionEnded(shouldResume: false, acknowledgementReady: true, at: 10), .stayPaused(line: 1))
        s.lineStarted(2)
        XCTAssertEqual(s.phase, .held(line: 1))
        XCTAssertTrue(s.isHolding)
    }

    func testALateLineStartDuringTheAcknowledgementDoesNotMoveTheOwedLine() {
        var s = speaking(at: 2, of: 4)
        _ = s.interruptionBegan(at: 0)
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: true, at: 10),
                       .playAcknowledgement(thenLine: 2))
        s.lineStarted(3)
        XCTAssertEqual(s.phase, .acknowledging(resumeLine: 2))
        XCTAssertEqual(s.acknowledgementEnded(), .resume(fromLine: 2))
    }

    /// The notice arrives right after the next line started: that line is the interrupted one.
    func testBeganRightAfterTheNextLineStartedResumesThatLine() {
        var s = speaking(at: 1, of: 4)
        s.lineStarted(2)
        XCTAssertEqual(s.interruptionBegan(at: 0), .pause(line: 2))
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: false, at: 3), .resume(fromLine: 2))
    }

    // MARK: Last line

    func testAnInterruptionDuringTheLastLineResumesTheLastLineThenFinishesCleanly() {
        var t = timeline(lines: 3)
        t.advance(to: 10)
        XCTAssertEqual(t.phase, .speaking(line: 2))
        XCTAssertEqual(t.began(at: 12), .pause(line: 2))
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 30), .playAcknowledgement(thenLine: 2))
        t.advance(to: 32)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1), .scriptLine(2), .acknowledgement, .scriptLine(2)])
        XCTAssertEqual(t.phase, .speaking(line: 2))
        XCTAssertTrue(t.timerArmed, "the replayed last line is on air")
        t.advance(to: 1_000)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1), .scriptLine(2), .acknowledgement, .scriptLine(2)],
                       "no extra line after the last one")
        XCTAssertFalse(t.timerArmed)
        XCTAssertFalse(t.isHolding, "no stuck hold")
        XCTAssertEqual(t.events.filter { $0 == .acknowledgement }.count, 1)
    }

    func testAShortInterruptionDuringTheLastLineResumesItAtOnceWithNoAcknowledgement() {
        var t = timeline(lines: 2)
        t.advance(to: 5)
        XCTAssertEqual(t.began(at: 6), .pause(line: 1))
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 7), .resume(fromLine: 1))
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1), .scriptLine(1)])
        t.advance(to: 100)
        XCTAssertEqual(t.events, [.scriptLine(0), .scriptLine(1), .scriptLine(1)])
        XCTAssertFalse(t.isHolding)
    }

    func testASecondInterruptionDuringTheReplayedLastLineResumesItWithoutASecondApology() {
        var t = timeline(lines: 2)
        t.advance(to: 5)
        t.began(at: 6)
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 20), .playAcknowledgement(thenLine: 1))
        t.advance(to: 22)
        XCTAssertEqual(t.began(at: 23), .pause(line: 1))
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 60), .resume(fromLine: 1))
        t.advance(to: 1_000)
        XCTAssertEqual(t.events.filter { $0 == .acknowledgement }.count, 1)
        XCTAssertEqual(t.events.last, .scriptLine(1))
        XCTAssertFalse(t.events.contains(.scriptLine(2)))
        XCTAssertFalse(t.isHolding)
    }

    func testTheLastLineEndsTheBreakAndClearsTheMachine() {
        var s = speaking(at: 2, of: 3)
        _ = s.interruptionBegan(at: 0)
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: false, at: 5), .resume(fromLine: 2))
        s.breakEnded()   // the adapter's finishBreak(.finished) after the last clip
        XCTAssertEqual(s.phase, .idle)
        XCTAssertFalse(s.isHolding)
    }

    func testTheResumePlanFromTheLastLineIsOnlyTheLastLine() {
        let script = [BreakResumeLine(seconds: 3), BreakResumeLine(seconds: 4), BreakResumeLine(seconds: 5)]
        let plan = BreakResumePlan.plan(from: 2, lines: script, now: Date())
        XCTAssertEqual(plan.lines, [2])
        XCTAssertNil(plan.drop)
    }

    func testAnOutOfRangeResumeLineIsAnEmptyPlanWithNoDrop() {
        // `resumeScript` guards `line < count` and finishes the break instead of replaying.
        let script = [BreakResumeLine(seconds: 3), BreakResumeLine(seconds: 4)]
        let plan = BreakResumePlan.plan(from: 2, lines: script, now: Date())
        XCTAssertEqual(plan.lines, [])
        XCTAssertNil(plan.drop)
    }

    // MARK: Stop or skip while paused (not yet held)

    func testAStopWhilePausedClearsThePauseAndTheHold() {
        var s = speaking(at: 1, of: 3)
        _ = s.interruptionBegan(at: 0)
        XCTAssertEqual(s.phase, .paused(line: 1))
        XCTAssertTrue(s.isHolding)
        s.breakEnded()   // stop()/skip -> haltAudio -> finishBreak(.cancelled)
        XCTAssertEqual(s.phase, .idle)
        XCTAssertFalse(s.isHolding)
        XCTAssertFalse(s.apologized)
    }

    func testNothingRestartsOrIsAcknowledgedAfterAStopWhilePaused() {
        var s = speaking(at: 1, of: 3)
        _ = s.interruptionBegan(at: 0)
        s.breakEnded()
        // A late `.ended` (even with shouldResume, a ready acknowledgement and a long pause).
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: true, at: 100), .none)
        XCTAssertEqual(s.phase, .idle)
        // The 45 s pause limit firing after the stop does nothing.
        XCTAssertEqual(s.pauseExpired(), .none)
        // A late acknowledgement-finished callback does nothing either.
        XCTAssertEqual(s.acknowledgementEnded(), .none)
        // And a late `.began` does not pause a break that is gone.
        XCTAssertEqual(s.interruptionBegan(at: 101), .none)
        XCTAssertEqual(s.phase, .idle)
        XCTAssertFalse(s.isHolding)
    }

    func testAStopDuringTheAcknowledgementOfAResumeClearsEverything() {
        var s = speaking(at: 1, of: 3)
        _ = s.interruptionBegan(at: 0)
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: true, at: 10),
                       .playAcknowledgement(thenLine: 1))
        s.breakEnded()
        XCTAssertEqual(s.acknowledgementEnded(), .none, "the owed line does not resume after a stop")
        XCTAssertEqual(s.phase, .idle)
    }

    func testTheNextBreakAfterAStopWhilePausedStartsCleanAtLineZeroWithAFreshApology() {
        var s = speaking(at: 2, of: 3)
        _ = s.interruptionBegan(at: 0)
        s.breakEnded()
        s.breakStarted(.boundary)
        XCTAssertEqual(s.phase, .speaking(line: 0))
        XCTAssertEqual(s.interruptionBegan(at: 50), .pause(line: 0), "the stale line 2 is not remembered")
        XCTAssertEqual(s.interruptionEnded(shouldResume: true, acknowledgementReady: true, at: 60),
                       .playAcknowledgement(thenLine: 0))
    }

    func testARestartedTimelineAfterAStopWhilePausedPlaysFromLineZero() {
        var t = timeline(lines: 3)
        t.advance(to: 5)
        t.began(at: 6)
        XCTAssertTrue(t.isHolding)
        t.start(lineSeconds: [5, 5, 5], at: 100)   // a new break replaces the stopped one
        XCTAssertFalse(t.isHolding)
        XCTAssertEqual(t.events, [.scriptLine(0)])
        XCTAssertEqual(t.ended(shouldResume: true, acknowledgementReady: true, at: 200), .none)
        XCTAssertFalse(t.events.contains(.acknowledgement))
    }

    /// The app target does not build on Linux. A stop or skip reaches `finishBreak` through
    /// `haltAudio`, and that clears the interruption machine, the observable hold, the
    /// acknowledgement player and the pause-limit timer.
    func testTheAdapterClearsAPausedBreakOnStop() throws {
        let adapter = try appSource("InterludePlaybackAdapter.swift")
        let stop = try body(adapter, "func stop()")
        XCTAssertTrue(stop.contains("haltAudio()"))
        let halt = try body(adapter, "private func haltAudio()")
        XCTAssertTrue(halt.contains("player?.stop()"))
        XCTAssertTrue(halt.contains("finishBreak(.cancelled)"))
        let finish = try body(adapter, "private func finishBreak(_ result: BreakPlayerOutcome)")
        XCTAssertTrue(finish.contains("interruption.breakEnded()"))
        XCTAssertTrue(finish.contains("isHeldByInterruption = false"))
        XCTAssertTrue(finish.contains("ackPlayer = nil"))
        XCTAssertTrue(finish.contains("timeout?.cancel()"))
        // A late `.ended` acts only while a break is open and paused.
        let ended = try body(adapter, "private func interruptionEnded(shouldResume: Bool)")
        XCTAssertTrue(ended.contains("guard finish != nil, case .paused(let line) = interruption.phase else { return }"))
    }
}
