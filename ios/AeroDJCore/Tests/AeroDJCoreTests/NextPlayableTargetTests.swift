import Foundation
import XCTest
@testable import AeroDJCore

/// #302 follow-up (-Atlas), Sentinel's edge: two consecutive queue entries with no resolvable
/// song (no song, or no track id) must be skipped before the single start retry is spent.
/// A later playable track still starts. When every remaining entry is empty, the run ends
/// the queue and does not keep retrying.
///
/// Today `NextSongStartFailure.decide` treats a nil-song throw like any other failure: the
/// first empty entry spends the one retry by advancing onto the second empty entry, and that
/// second throw returns `.stop` with the banner. The playable track after them never starts.
final class NextPlayableTargetTests: XCTestCase {

    private struct Entry {
        var slot: NextPlayableTarget.Slot
        var failsToPlay: Bool
    }

    private struct Drive {
        var started: Int?
        var attempted: [Int]
        var retriesUsed: Int
        var endOfQueue: Bool
        var banner: String?
        var steps: Int
    }

    /// No song and no track id.
    private func empty() -> Entry {
        Entry(slot: NextPlayableTarget.Slot(trackID: "", hasSong: false), failsToPlay: false)
    }

    /// A track id with no song, or a song flag with a blank track id. Neither can start.
    private func unresolved(trackID: String, hasSong: Bool) -> Entry {
        Entry(slot: NextPlayableTarget.Slot(trackID: trackID, hasSong: hasSong), failsToPlay: false)
    }

    private func playable(_ id: String, failsToPlay: Bool = false) -> Entry {
        Entry(slot: NextPlayableTarget.Slot(trackID: id, hasSong: true), failsToPlay: failsToPlay)
    }

    /// The `runNextStart` loop: skip empty entries first (no retry), then start the playable
    /// index. A song that is present and throws still goes through `NextSongStartFailure.decide`.
    private func drive(_ entries: [Entry], from start: Int = 0) -> Drive {
        var attempts = PlaybackAttempts()
        var run = NextSongStartRun(target: start, generation: attempts.queueGeneration)
        let slots = entries.map(\.slot)
        let code = PlaybackErrorCode(typeName: "MusicKitError", domain: "AeroDJ", code: 1)
        var attempted: [Int] = []
        var banner: String?
        let cap = entries.count + 2
        var steps = 0
        while !run.isFinished {
            steps += 1
            if steps > cap {
                return Drive(started: nil, attempted: attempted, retriesUsed: run.retriesUsed,
                             endOfQueue: false, banner: banner, steps: steps)
            }
            switch run.skipUnresolvableEntries(in: slots) {
            case .endOfQueue:
                return Drive(started: nil, attempted: attempted, retriesUsed: run.retriesUsed,
                             endOfQueue: true, banner: banner, steps: steps)
            case let .start(index):
                attempted.append(index)
                let attempt = attempts.beginStart()
                run.began(attempt)
                guard entries[index].failsToPlay else {
                    run.confirmed(attempt)
                    return Drive(started: index, attempted: attempted, retriesUsed: run.retriesUsed,
                                 endOfQueue: false, banner: nil, steps: steps)
                }
                let recovery = run.failed(
                    .threw(code),
                    attempt: attempt,
                    attemptIsCurrent: attempts.ownsLoad(attempt: attempt, generation: run.generation),
                    queueCount: entries.count
                )
                switch recovery {
                case .ignore:
                    return Drive(started: nil, attempted: attempted, retriesUsed: run.retriesUsed,
                                 endOfQueue: false, banner: nil, steps: steps)
                case .retry:
                    XCTAssertEqual(NextSongStartRun.advanceEvent(for: recovery),
                                   .naturalBoundary(nextIndex: run.target))
                case let .stop(message):
                    banner = message
                    return Drive(started: nil, attempted: attempted, retriesUsed: run.retriesUsed,
                                 endOfQueue: false, banner: banner, steps: steps)
                }
            }
        }
        return Drive(started: nil, attempted: attempted, retriesUsed: run.retriesUsed,
                     endOfQueue: run.isFinished, banner: banner, steps: steps)
    }

    /// Queue [empty, empty, playable]. The playable track starts. Skipping the empties does
    /// not spend the retry.
    func testTwoEmptyEntriesThenAPlayableTrackStartsItWithoutSpendingTheRetry() {
        let entries = [
            unresolved(trackID: "   ", hasSong: true),
            unresolved(trackID: "catalog-only", hasSong: false),
            playable("play-me"),
        ]
        let slots = entries.map(\.slot)
        XCTAssertEqual(NextPlayableTarget.firstPlayable(from: 0, queue: slots), 2)
        XCTAssertEqual(NextPlayableTarget.select(from: 0, queue: slots), .start(index: 2))
        XCTAssertFalse(slots[0].isResolvable, "a blank track id is not a song")
        XCTAssertFalse(slots[1].isResolvable, "a track id with no song cannot start")
        XCTAssertTrue(slots[2].isResolvable)

        let result = drive(entries)
        XCTAssertEqual(result.started, 2)
        XCTAssertEqual(result.attempted, [2], "empty entries are not started")
        XCTAssertEqual(result.retriesUsed, 0, "skipping empties happens before the retry is spent")
        XCTAssertLessThanOrEqual(result.retriesUsed, NextSongStartFailure.maxRetries)
        XCTAssertFalse(result.endOfQueue)
        XCTAssertNil(result.banner)
        XCTAssertLessThanOrEqual(result.steps, entries.count + 2)
    }

    /// Every remaining entry is empty. The run finishes, reports end of queue, and does not
    /// loop or spend a retry.
    func testEveryRemainingEntryEmptyEndsTheQueueWithoutRetrying() {
        let entries = [
            empty(),
            unresolved(trackID: "catalog-only", hasSong: false),
            unresolved(trackID: " \n", hasSong: true),
        ]
        let result = drive(entries)
        XCTAssertNil(result.started)
        XCTAssertEqual(result.attempted, [], "an empty entry is never handed to start")
        XCTAssertTrue(result.endOfQueue)
        XCTAssertEqual(result.retriesUsed, 0)
        XCTAssertNil(result.banner)
        XCTAssertLessThanOrEqual(result.steps, 2, "one decision ends the queue; the loop does not spin")

        var attempts = PlaybackAttempts()
        var run = NextSongStartRun(target: 0, generation: attempts.queueGeneration)
        let slots = entries.map(\.slot)
        XCTAssertEqual(run.skipUnresolvableEntries(in: slots), .endOfQueue)
        XCTAssertTrue(run.isFinished)
        XCTAssertEqual(run.retriesUsed, 0)
        XCTAssertEqual(run.skipUnresolvableEntries(in: slots), .endOfQueue,
                       "a finished run does not retry")
        XCTAssertEqual(run.retriesUsed, 0)
        XCTAssertTrue(run.isFinished)
    }

    /// A song that is present and throws still costs the one retry. Empty entries after that
    /// failure are skipped, and the later playable track starts. No second retry.
    func testAThrownStartStillSpendsOneRetryThenSkipsLaterEmptyEntries() {
        let result = drive([
            playable("fails", failsToPlay: true),
            empty(),
            unresolved(trackID: "also-empty", hasSong: false),
            playable("later"),
        ])
        XCTAssertEqual(result.started, 3)
        XCTAssertEqual(result.attempted, [0, 3])
        XCTAssertEqual(result.retriesUsed, 1)
        XCTAssertLessThanOrEqual(result.retriesUsed, NextSongStartFailure.maxRetries)
        XCTAssertFalse(result.endOfQueue)
        XCTAssertNil(result.banner)
    }

    /// Two present songs that throw still stop. The third song is not a free extra retry.
    func testTwoPlayableFailuresStillStopWithoutAdvancingPastTheRetry() {
        let result = drive([
            playable("a", failsToPlay: true),
            playable("b", failsToPlay: true),
            playable("c"),
        ])
        XCTAssertNil(result.started)
        XCTAssertEqual(result.attempted, [0, 1])
        XCTAssertEqual(result.retriesUsed, 1)
        XCTAssertFalse(result.endOfQueue)
        XCTAssertEqual(
            result.banner,
            "Could not start the next song: MusicKitError AeroDJ code 1. attempt=2"
        )
    }

    /// `runNextStart` asks the run to skip empty entries before `startTrack`, and before a
    /// throw can spend the retry. An all-empty remainder reports end of queue. Cancellation
    /// is checked on that same loop.
    func testRunNextStartSkipsUnresolvableEntriesBeforeStarting() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let music = try String(contentsOf: repoRoot.appendingPathComponent("AeroDJ/MusicKitService.swift"),
                               encoding: .utf8)
        let start = try XCTUnwrap(music.range(of: "private func runNextStart("))
        let rest = music[start.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n    }\n"))
        let body = String(rest[..<end.lowerBound])
        let skip = try XCTUnwrap(body.range(of: "skipUnresolvableEntries"))
        let startTrack = try XCTUnwrap(body.range(of: "try await startTrack(at: target"))
        let failed = try XCTUnwrap(body.range(of: "failed(.threw"))
        XCTAssertLessThan(skip.lowerBound, startTrack.lowerBound)
        XCTAssertLessThan(skip.lowerBound, failed.lowerBound)
        XCTAssertTrue(body.contains("send(.queueFinished)"))
        XCTAssertTrue(body.contains("Task.isCancelled"))
    }
}
