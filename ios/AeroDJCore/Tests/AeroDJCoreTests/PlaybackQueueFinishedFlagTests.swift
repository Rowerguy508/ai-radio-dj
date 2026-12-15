import XCTest
@testable import AeroDJCore

/// #804 (-Fry): `PlaybackSnapshot.queueFinished` tells a queue that ran to its end from the
/// two states that look the same (fresh launch, empty start): `nowPlaying` nil, `upNext`
/// empty, transport `.stopped`, station kept.
final class PlaybackQueueFinishedFlagTests: XCTestCase {
    private func track(_ n: Int) -> TrackInfo {
        TrackInfo(id: "t\(n)", title: "Song \(n)", artistName: "Artist \(n)")
    }
    private var queue: [TrackInfo] { (1...3).map(track) }
    private let station = StationRef(id: "morning-calm", name: "Morning Calm")

    private func started() -> PlaybackEngine {
        var e = PlaybackEngine()
        e.apply(.queueStarted(tracks: queue, startIndex: 0, station: station))
        e.apply(.playbackConfirmed)
        return e
    }

    private func finished() -> PlaybackEngine {
        var e = started()
        e.apply(.naturalBoundary(nextIndex: 1))
        e.apply(.naturalBoundary(nextIndex: 2))
        e.apply(.naturalBoundary(nextIndex: 3))
        return e
    }

    private func assertLookAlike(_ s: PlaybackSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(s.nowPlaying, file: file, line: line)
        XCTAssertEqual(s.upNext, [], file: file, line: line)
        XCTAssertEqual(s.transport, .stopped, file: file, line: line)
    }

    func testFreshEngineIsNotFinished() {
        let s = PlaybackEngine().snapshot
        XCTAssertFalse(s.queueFinished)
        XCTAssertFalse(PlaybackSnapshot().queueFinished)
        assertLookAlike(s)
    }

    func testEmptyQueueStartIsNotFinished() {
        var e = PlaybackEngine()
        let s = e.apply(.queueStarted(tracks: [], startIndex: 0, station: station))
        XCTAssertFalse(s.queueFinished)
        XCTAssertEqual(s.station, station)
        assertLookAlike(s)
    }

    func testNaturalBoundaryPastTheEndIsFinished() {
        let s = finished().snapshot
        XCTAssertTrue(s.queueFinished)
        XCTAssertEqual(s.station, station, "the station stays selected after the queue ends")
        assertLookAlike(s)
    }

    func testExplicitQueueFinishedIsFinished() {
        var e = started()
        let s = e.apply(.queueFinished)
        XCTAssertTrue(s.queueFinished)
        XCTAssertEqual(s.station, station)
        assertLookAlike(s)
    }

    func testUserSkipPastTheEndIsFinished() {
        var e = started()
        e.apply(.userSkipped(nextIndex: 2))
        let s = e.apply(.userSkipped(nextIndex: 3))
        XCTAssertTrue(s.queueFinished)
        XCTAssertEqual(s.station, station)
        assertLookAlike(s)
    }

    func testNewNonEmptyQueueStartAfterFinishClearsIt() {
        var e = finished()
        XCTAssertTrue(e.snapshot.queueFinished)
        let s = e.apply(.queueStarted(tracks: [track(9)], startIndex: 0, station: station))
        XCTAssertFalse(s.queueFinished)
        XCTAssertEqual(s.nowPlaying, track(9))
    }

    func testEmptyQueueStartAfterFinishClearsIt() {
        var e = finished()
        XCTAssertTrue(e.snapshot.queueFinished)
        let s = e.apply(.queueStarted(tracks: [], startIndex: 0, station: station))
        XCTAssertFalse(s.queueFinished)
        XCTAssertEqual(s.station, station)
        assertLookAlike(s)
    }

    func testQueueExtendedAfterFinishChangesNothing() {
        var e = finished()
        let before = e.snapshot
        XCTAssertTrue(before.queueFinished)
        let s = e.apply(.queueExtended(tracks: [track(4)]))
        XCTAssertTrue(s.queueFinished, "nothing is queued after the end, so the extend is ignored")
        XCTAssertEqual(s, before)
    }

    func testQueueExtendedWhilePlayingKeepsItFalse() {
        var e = started()
        let s = e.apply(.queueExtended(tracks: [track(4)]))
        XCTAssertFalse(s.queueFinished)
        XCTAssertEqual(s.upNext, [track(2), track(3), track(4)])
    }

    func testOtherEventsAfterFinishKeepIt() {
        var e = finished()
        for event: PlaybackEvent in [
            .djStarted(line: "That's the show."), .djFinished, .djStarted(line: "x"), .djCancelled,
            .djFailed(message: "no voice"), .errorRaised(PlaybackError(kind: .playbackFailed, message: "m", isRecoverable: true)),
            .errorCleared, .shuffleSet(true), .repeatModeSet(.all), .userPaused, .userResumed,
            .playbackConfirmed, .playbackStartRefused, .startConfirmTimedOut, .songStarted(duration: 100, seekable: true),
            .upcomingReordered([track(5)]), .upNextEdited(.remove(id: "t5")), .queueFinished,
        ] {
            XCTAssertTrue(e.apply(event).queueFinished, "\(event) must not clear queueFinished")
        }
    }

    func testPlayingQueueIsNotFinished() {
        var e = started()
        XCTAssertFalse(e.snapshot.queueFinished)
        e.apply(.naturalBoundary(nextIndex: 1))
        e.apply(.userSkipped(nextIndex: 2))
        XCTAssertFalse(e.snapshot.queueFinished)
    }
}
