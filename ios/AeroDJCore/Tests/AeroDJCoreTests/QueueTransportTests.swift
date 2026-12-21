import XCTest
@testable import AeroDJCore

/// J-rail Shuffle, Repeat and Previous (-Atlas). The buttons are disabled stubs on
/// #784. These tests pin the queue decisions the buttons should drive. The queue
/// stays the one `MusicKitService` already owns; playability is #780's rule
/// (a song and a track id that is not blank once whitespace is trimmed).
final class QueueTransportTests: XCTestCase {
    private func entry(_ id: String, song: Bool = true) -> QueueTransport.Entry {
        QueueTransport.Entry(trackID: id, hasSong: song)
    }

    private func ids(_ entries: [QueueTransport.Entry]) -> [String] {
        entries.map(\.trackID)
    }

    /// No existing playback constant is this window. `AirPlayGapEndWatch.leadSeconds`
    /// is also 3, and it means "watch the end", not "restart the song".
    func testRestartThresholdIsThreeSeconds() {
        XCTAssertEqual(QueueTransport.restartThreshold, 3)
    }

    func testASongWithABlankOrMissingIdIsNotResolvable() {
        XCTAssertFalse(entry("   ", song: true).isResolvable, "a blank track id is not a song")
        XCTAssertFalse(entry(" \n", song: true).isResolvable, "whitespace is not a track id")
        XCTAssertFalse(entry("catalog-only", song: false).isResolvable, "a track id with no song cannot start")
        XCTAssertFalse(entry("", song: false).isResolvable)
        XCTAssertTrue(entry(" play-me ", song: true).isResolvable)
        XCTAssertTrue(entry("play-me").isResolvable)
    }

    func testShuffleOnPermutesOnlyTheUpcomingEntriesAndKeepsTheSeed() {
        var transport = QueueTransport()
        let upcoming = ["a", "b", "c", "d"].map { entry($0) }
        let shuffled = transport.toggleShuffle(upcoming: upcoming, seed: 7)
        XCTAssertTrue(transport.shuffleEnabled)
        XCTAssertEqual(ids(shuffled), ["b", "c", "a", "d"])
        XCTAssertEqual(ids(shuffled).sorted(), ["a", "b", "c", "d"], "the current item is not in this list, and nothing is added or dropped")
        XCTAssertEqual(transport.repeatMode, .off, "shuffle does not change repeat")
    }

    func testTheSameSeedShufflesTheSameWay() {
        let upcoming = ["a", "b", "c", "d"].map { entry($0) }
        var first = QueueTransport()
        var second = QueueTransport()
        XCTAssertEqual(ids(first.toggleShuffle(upcoming: upcoming, seed: 1)), ["c", "a", "d", "b"])
        XCTAssertEqual(ids(second.toggleShuffle(upcoming: upcoming, seed: 1)), ["c", "a", "d", "b"])
        var other = QueueTransport()
        XCTAssertNotEqual(ids(other.toggleShuffle(upcoming: upcoming, seed: 7)), ["c", "a", "d", "b"])
    }

    func testShuffleOffRestoresTheUpcomingOrder() {
        var transport = QueueTransport()
        let upcoming = ["a", "b", "c", "d"].map { entry($0) }
        let shuffled = transport.toggleShuffle(upcoming: upcoming, seed: 7)
        XCTAssertEqual(ids(shuffled), ["b", "c", "a", "d"])
        let restored = transport.toggleShuffle(upcoming: shuffled, seed: 7)
        XCTAssertFalse(transport.shuffleEnabled)
        XCTAssertEqual(ids(restored), ["a", "b", "c", "d"])
    }

    func testShuffleOffAfterASkipRestoresWhatIsStillUpcoming() {
        var transport = QueueTransport()
        let upcoming = ["a", "b", "c", "d"].map { entry($0) }
        let shuffled = transport.toggleShuffle(upcoming: upcoming, seed: 7)
        XCTAssertEqual(ids(shuffled), ["b", "c", "a", "d"])
        // The caller moved onto "b". What is still upcoming is the shuffled tail.
        let restored = transport.toggleShuffle(upcoming: Array(shuffled.dropFirst()), seed: 0)
        XCTAssertEqual(ids(restored), ["a", "c", "d"])
        XCTAssertFalse(transport.shuffleEnabled)
    }

    func testAnAppendedFillStaysAfterTheRestoredOrder() {
        var transport = QueueTransport()
        let upcoming = ["a", "b", "c", "d"].map { entry($0) }
        let shuffled = transport.toggleShuffle(upcoming: upcoming, seed: 7)
        let withFill = shuffled + [entry("e")]
        let restored = transport.toggleShuffle(upcoming: withFill, seed: 0)
        XCTAssertEqual(ids(restored), ["a", "b", "c", "d", "e"])
    }

    func testAReplacedStationQueueReshufflesTheNewTailAndDropsTheOldOrder() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        XCTAssertEqual(transport.repeatMode, .all)
        _ = transport.toggleShuffle(upcoming: ["a", "b", "c", "d"].map { entry($0) }, seed: 7)
        let replaced = transport.noteQueueReplaced(upcoming: ["w", "x", "y", "z"].map { entry($0) }, seed: 1)
        XCTAssertTrue(transport.shuffleEnabled)
        XCTAssertEqual(transport.repeatMode, .all, "repeat is a listener preference and survives a new station queue")
        XCTAssertEqual(ids(replaced), ["y", "w", "z", "x"])
        let restored = transport.toggleShuffle(upcoming: replaced, seed: 0)
        XCTAssertEqual(ids(restored), ["w", "x", "y", "z"], "off restores the new queue, not the one the station replaced")
    }

    func testReplacingTheQueueWhileShuffleIsOffDoesNotReorderIt() {
        var transport = QueueTransport()
        let upcoming = ["w", "x", "y"].map { entry($0) }
        XCTAssertEqual(ids(transport.noteQueueReplaced(upcoming: upcoming, seed: 1)), ["w", "x", "y"])
        XCTAssertFalse(transport.shuffleEnabled)
    }

    func testOneUpcomingEntryCanBeMarkedShuffledWithoutMoving() {
        var transport = QueueTransport()
        let only = [entry("a")]
        XCTAssertEqual(ids(transport.toggleShuffle(upcoming: only, seed: 7)), ["a"])
        XCTAssertTrue(transport.shuffleEnabled)
        XCTAssertEqual(ids(transport.toggleShuffle(upcoming: only, seed: 7)), ["a"])
        XCTAssertFalse(transport.shuffleEnabled)
    }

    func testRepeatCyclesOffAllOneAndBackToOff() {
        var transport = QueueTransport()
        XCTAssertEqual(transport.repeatMode, .off)
        XCTAssertEqual(transport.cycleRepeat(), .all)
        XCTAssertEqual(transport.cycleRepeat(), .one)
        XCTAssertEqual(transport.cycleRepeat(), .off)
        XCTAssertFalse(transport.shuffleEnabled)
    }

    func testPreviousPastTheThresholdRestartsAndDoesNotMove() {
        let queue = [entry("a"), entry("b"), entry("c")]
        let decision = QueueTransport().previous(queue: queue, index: 1, position: 3.01, canSeek: true)
        XCTAssertEqual(decision, .restartCurrent)
        XCTAssertTrue(decision.seeksInPlace)
        XCTAssertFalse(decision.admitsDJBreak, "a restart is a seek, not a break and not a skip")
    }

    func testPreviousAtTheThresholdGoesToThePreviousPlayableEntry() {
        let queue = [entry("a"), entry("b")]
        let at = QueueTransport().previous(queue: queue, index: 1, position: 3, canSeek: true)
        XCTAssertEqual(at, .play(index: 0))
        XCTAssertFalse(at.admitsDJBreak, "leaving the song is a user move, like skip(), and skip never airs a break")
        XCTAssertFalse(at.seeksInPlace)
        let under = QueueTransport().previous(queue: queue, index: 1, position: 0, canSeek: false)
        XCTAssertEqual(under, .play(index: 0), "a move does not need the scrubber; canSeek only gates a restart")
    }

    func testPreviousSkipsEmptyAndUnresolvableEntries() {
        let queue = [
            entry("play-me"),
            entry("", song: false),
            entry("   ", song: true),
            entry("catalog-only", song: false),
            entry("current"),
        ]
        let decision = QueueTransport().previous(queue: queue, index: 4, position: 0, canSeek: true)
        XCTAssertEqual(decision, .play(index: 0))
    }

    func testPreviousOnTheFirstPlayableEntryRestartsIt() {
        let queue = [entry("", song: false), entry("first"), entry("second")]
        let decision = QueueTransport().previous(queue: queue, index: 1, position: 0, canSeek: true)
        XCTAssertEqual(decision, .restartCurrent)
    }

    func testPreviousDoesNotWrapToTheEndWhenRepeatIsAll() {
        var transport = QueueTransport()
        XCTAssertEqual(transport.cycleRepeat(), .all)
        let decision = transport.previous(queue: [entry("a"), entry("b"), entry("c")],
                                          index: 0, position: 1, canSeek: true)
        XCTAssertEqual(decision, .restartCurrent)
    }

    func testRepeatOneDoesNotTrapPrevious() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        transport.cycleRepeat()
        XCTAssertEqual(transport.repeatMode, .one)
        let decision = transport.previous(queue: [entry("a"), entry("b")], index: 1, position: 0, canSeek: true)
        XCTAssertEqual(decision, .play(index: 0))
    }

    func testARestartIsBlockedWhileTheSongCannotBeSeeked() {
        let queue = [entry("a"), entry("b")]
        let duringBreak = QueueTransport().previous(queue: queue, index: 1, position: 10, canSeek: false)
        XCTAssertEqual(duringBreak, .blocked, "past the threshold wants a seek, and a DJ break blocks seeks")
        XCTAssertFalse(duringBreak.admitsDJBreak)
        let firstSong = QueueTransport().previous(queue: [entry("only")], index: 0, position: 0, canSeek: false)
        XCTAssertEqual(firstSong, .blocked)
    }

    func testPreviousDoesNotRestartAnEntryThatCannotPlay() {
        let queue = [entry("earlier"), entry("   ", song: true)]
        let decision = QueueTransport().previous(queue: queue, index: 1, position: 40, canSeek: true)
        XCTAssertEqual(decision, .play(index: 0))
        let nowhere = QueueTransport().previous(queue: [entry("", song: false)], index: 0, position: 0, canSeek: true)
        XCTAssertEqual(nowhere, .unavailable)
    }

    func testAMissingOrNonFinitePositionIsNotPastTheThreshold() {
        let queue = [entry("a"), entry("b")]
        XCTAssertEqual(QueueTransport().previous(queue: queue, index: 1, position: nil, canSeek: true), .play(index: 0))
        XCTAssertEqual(QueueTransport().previous(queue: queue, index: 1, position: .nan, canSeek: true), .play(index: 0))
        XCTAssertEqual(QueueTransport().previous(queue: queue, index: 1, position: -.infinity, canSeek: true), .play(index: 0))
        XCTAssertEqual(QueueTransport().previous(queue: [], index: 0, position: 0, canSeek: true), .unavailable)
    }

    func testNaturalEndRepeatOffKeepsTodaysBoundaryIncludingABreak() {
        let end = QueueTransport().naturalEnd(queue: [entry("a"), entry("", song: false)], index: 0)
        XCTAssertEqual(end, .existingBoundary)
        XCTAssertTrue(end.admitsDJBreak, "repeat off does not take the boundary away from the DJ")
    }

    func testNaturalEndRepeatOneReloadsTheCurrentEntryAndAdmitsNoBreak() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        transport.cycleRepeat()
        let end = transport.naturalEnd(queue: [entry("a"), entry("b")], index: 0)
        XCTAssertEqual(end, .reloadCurrent)
        XCTAssertFalse(end.admitsDJBreak, "the following song's break stays prepared; this song did not give way to it")
    }

    func testNaturalEndRepeatOneOnAnUnresolvableEntryKeepsTodaysBoundary() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        transport.cycleRepeat()
        let end = transport.naturalEnd(queue: [entry("", song: false), entry("b")], index: 0)
        XCTAssertEqual(end, .existingBoundary)
    }

    func testNaturalEndRepeatAllKeepsTheBoundaryUntilTheQueueActuallyEnds() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        let mid = transport.naturalEnd(queue: [entry("a"), entry("", song: false), entry("c")], index: 0)
        XCTAssertEqual(mid, .existingBoundary, "a later slot still exists; #780 skips the empty one on that path")
        XCTAssertTrue(mid.admitsDJBreak)
        let ended = transport.naturalEnd(queue: [entry("a"), entry("b")], index: 1)
        XCTAssertEqual(ended, .wrap(index: 0))
        XCTAssertFalse(ended.admitsDJBreak, "nothing was prepared for a wrap back to the front")
    }

    func testNaturalEndRepeatAllReloadsWhenTheCurrentEntryIsTheOnlyPlayableOne() {
        var transport = QueueTransport()
        transport.cycleRepeat()
        let end = transport.naturalEnd(queue: [entry("", song: false), entry("only")], index: 1)
        XCTAssertEqual(end, .reloadCurrent)
        XCTAssertFalse(end.admitsDJBreak)
    }

    func testUserNextKeepsTheExistingSkipUntilThereIsNoLaterIndex() {
        var transport = QueueTransport()
        let queue = [entry("a"), entry("", song: false)]
        XCTAssertEqual(transport.userNext(queue: queue, index: 0), .existingSkip)
        transport.cycleRepeat()
        transport.cycleRepeat()
        XCTAssertEqual(transport.repeatMode, .one)
        XCTAssertEqual(transport.userNext(queue: queue, index: 0), .existingSkip,
                       "repeat one does not trap Next")
        XCTAssertFalse(transport.userNext(queue: queue, index: 0).admitsDJBreak)
    }

    func testUserNextAtTheEndWrapsOnlyForRepeatAll() {
        var off = QueueTransport()
        let queue = [entry("a"), entry("b")]
        XCTAssertEqual(off.userNext(queue: queue, index: 1), .endOfQueue)
        var one = QueueTransport()
        one.cycleRepeat()
        one.cycleRepeat()
        XCTAssertEqual(one.userNext(queue: queue, index: 1), .endOfQueue)
        var all = QueueTransport()
        all.cycleRepeat()
        let wrap = all.userNext(queue: queue, index: 1)
        XCTAssertEqual(wrap, .wrap(index: 0))
        XCTAssertFalse(wrap.admitsDJBreak)
        let only = all.userNext(queue: [entry("solo")], index: 0)
        XCTAssertEqual(only, .wrap(index: 0))
    }

    func testForwardExhaustedFinishesWhenRepeatIsOffAndWrapsWhenRepeatIsAll() {
        let queue = [entry("a"), entry("", song: false), entry("   ", song: true)]
        XCTAssertEqual(QueueTransport().forwardExhausted(queue: queue, index: 0), .finish)
        var all = QueueTransport()
        all.cycleRepeat()
        XCTAssertEqual(all.forwardExhausted(queue: queue, index: 0), .reloadCurrent)
        var one = QueueTransport()
        one.cycleRepeat()
        one.cycleRepeat()
        XCTAssertEqual(one.forwardExhausted(queue: queue, index: 0), .reloadCurrent)
        XCTAssertFalse(one.forwardExhausted(queue: queue, index: 0).admitsDJBreak)
        let longer = [entry("a"), entry("b"), entry("", song: false)]
        XCTAssertEqual(all.forwardExhausted(queue: longer, index: 1), .wrap(index: 0))
        XCTAssertEqual(QueueTransport().forwardExhausted(queue: [entry("", song: false)], index: 0), .finish)
    }

    func testTheValueCanCrossToTheMainActor() async {
        let transport = QueueTransport()
        let mode = await Task { @MainActor in
            transport.repeatMode
        }.value
        XCTAssertEqual(mode, .off)
        XCTAssertFalse(transport.shuffleEnabled)
    }
}

/// The snapshot the UI already reads publishes the mode. The order change is the
/// tail behind the current track. Preferences survive a new queue.
final class QueueTransportEngineTests: XCTestCase {
    private func track(_ id: String) -> TrackInfo {
        TrackInfo(id: id, title: id, artistName: "A")
    }

    func testShuffleAndRepeatStayOnTheSnapshotAcrossANewQueue() {
        var engine = PlaybackEngine()
        engine.apply(.queueStarted(tracks: [track("a"), track("b"), track("c")], startIndex: 0, station: nil))
        engine.apply(.playbackConfirmed)
        engine.apply(.shuffleSet(true))
        engine.apply(.repeatModeSet(.all))
        XCTAssertTrue(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.repeatMode, .all)
        XCTAssertEqual(engine.snapshot.nowPlaying, track("a"))
        XCTAssertEqual(engine.snapshot.transport, .playing)

        engine.apply(.queueStarted(tracks: [track("w"), track("x")], startIndex: 0, station: nil))
        XCTAssertTrue(engine.snapshot.shuffleEnabled, "a new station queue does not clear the listener's shuffle")
        XCTAssertEqual(engine.snapshot.repeatMode, .all)
        XCTAssertEqual(engine.snapshot.nowPlaying, track("w"))

        engine.apply(.queueStarted(tracks: [], startIndex: 0, station: nil))
        XCTAssertTrue(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.repeatMode, .all)
        XCTAssertEqual(engine.snapshot.transport, .stopped)
        XCTAssertNil(engine.snapshot.nowPlaying)

        engine.apply(.queueFinished)
        XCTAssertTrue(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.repeatMode, .all)
    }

    func testUpcomingReorderReplacesOnlyTheTail() {
        var engine = PlaybackEngine()
        engine.apply(.queueStarted(tracks: [track("a"), track("b"), track("c"), track("d")], startIndex: 1, station: nil))
        engine.apply(.djStarted(line: "Up next, c."))
        engine.apply(.upcomingReordered([track("d"), track("c")]))
        XCTAssertEqual(engine.snapshot.nowPlaying, track("b"), "the current item stays")
        XCTAssertEqual(engine.snapshot.upNext, [track("d"), track("c")])
        XCTAssertEqual(engine.snapshot.dj, .speaking(line: "Up next, c."), "reordering does not itself cut a break")
        XCTAssertEqual(engine.snapshot.transport, .preparing)

        engine.apply(.userSkipped(nextIndex: 2))
        XCTAssertEqual(engine.snapshot.nowPlaying, track("d"))
        XCTAssertEqual(engine.snapshot.upNext, [track("c")])
    }

    func testUpcomingReorderDoesNothingWhenNothingIsQueued() {
        var engine = PlaybackEngine()
        engine.apply(.upcomingReordered([track("a")]))
        XCTAssertNil(engine.snapshot.nowPlaying)
        XCTAssertEqual(engine.snapshot.upNext, [])
        XCTAssertFalse(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.repeatMode, .off)
    }
}
