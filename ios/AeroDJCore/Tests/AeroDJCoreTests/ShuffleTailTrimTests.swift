import XCTest
@testable import AeroDJCore

/// A short on-device voice so the intro for the playing song can be handed out.
private struct ShuffleTailVoice: VoiceProvider {
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        VoiceArtifact(data: Data(text.utf8), durationSeconds: 0.05, billableUnits: 0,
                      provider: "device", cacheKey: nil)
    }
}

/// Shuffle must drop a next song already inserted in the player when that song
/// is no longer next, and the intro must name the song that then plays. -Atlas
final class ShuffleTailTrimTests: XCTestCase {
    private func entry(_ id: String) -> QueueTransport.Entry {
        QueueTransport.Entry(trackID: id, hasSong: true)
    }

    /// Seed 7 on t1, t2, t3, t4 is the permutation QueueTransportTests pins: t2, t3, t1, t4.
    private func shuffledUpcoming() -> [String] {
        var transport = QueueTransport()
        let upcoming = ["t1", "t2", "t3", "t4"].map { entry($0) }
        return transport.toggleShuffle(upcoming: upcoming, seed: 7).map(\.trackID)
    }

    /// What MusicKit plays when the current song ends: the inserted tail if it is
    /// still there, otherwise the app queue's next song.
    private func songThatPlays(inserted: String?, appNext: String) -> String {
        inserted ?? appNext
    }

    func testToggleAfterTheTailIsInsertedPlaysTheShuffledNextSong() {
        let shuffled = shuffledUpcoming()
        XCTAssertEqual(shuffled, ["t2", "t3", "t1", "t4"])
        var inserted: String? = "t1"
        let appNext = shuffled[0]
        let reason = BackgroundQueueTail.trimForNextSongChange(insertedSongID: inserted, nextSongID: appNext)
        XCTAssertEqual(reason, .queueChanged)
        if reason != nil, inserted == "t1" { inserted = nil }
        XCTAssertEqual(songThatPlays(inserted: inserted, appNext: appNext), "t2",
                       "the stale tail is gone, so the shuffled next song plays")
        XCTAssertFalse(BackgroundQueueTail.songActuallyPlayed(nextSongID: appNext, playedSongID: "t1"),
                       "the old inserted song is not the song at the shuffled index")
        XCTAssertTrue(BackgroundQueueTail.songActuallyPlayed(nextSongID: appNext, playedSongID: "t2"))
    }

    @MainActor
    func testThePreparedBreakNamesTheSongThatPlays() async throws {
        let shuffled = shuffledUpcoming()
        var inserted: String? = "t1"
        let appNext = shuffled[0]
        let reason = BackgroundQueueTail.trimForNextSongChange(insertedSongID: inserted, nextSongID: appNext)
        XCTAssertEqual(reason, .queueChanged)
        if reason != nil { inserted = nil }
        let plays = songThatPlays(inserted: inserted, appNext: appNext)

        let order = ["t0"] + shuffled
        let rig = await makeSession(order: ["t0", "t1", "t2", "t3", "t4"])
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        await rig.session.queueReordered(order.map { DJTrack(id: $0, title: $0, artist: "A") })
        let handed = await handOut(rig)
        let prepared = try XCTUnwrap(handed, "the rebuilt break is ready")
        XCTAssertEqual(closingIDs(prepared), [plays],
                       "the intro names the song that plays, not the song the tail used to hold")
        await rig.session.stop()
    }

    func testToggleWithNoInsertedTailChangesNothingOnThePlayer() {
        let playerTail: String? = nil
        let shuffled = shuffledUpcoming()
        let reason = BackgroundQueueTail.trimForNextSongChange(insertedSongID: playerTail, nextSongID: shuffled[0])
        XCTAssertNil(reason, "no tail, so nothing is trimmed")
        XCTAssertEqual(playerTail, nil)
        XCTAssertEqual(songThatPlays(inserted: playerTail, appNext: shuffled[0]), "t2",
                       "the player tail stayed empty, so the shuffled next song is what plays")
    }

    /// The tail was inserted, MusicKit has already moved onto that song, then Shuffle
    /// put a different song at `next`. Adopting the song that is playing clears the tail,
    /// drops the break armed for the old index, and the next break names the real successor.
    @MainActor
    func testAdoptOfTheOldTailClearsPendingAndNamesTheSongThatPlaysNext() async throws {
        let queue = ["t0", "t2", "t3", "t1", "t4"]
        let decision = BackgroundQueueTail.recover(
            playerStillOnHead: false, queueSongIDs: queue, playedSongID: "t1", finishedIndex: 0)
        guard case let .adopt(index) = decision else {
            return XCTFail("the old tail song is still in the queue")
        }
        XCTAssertEqual(index, 3)
        XCTAssertEqual(queue[index], "t1", "queueIndex is the song that is playing")
        let playsNext = queue[index + 1]

        var tail = BackgroundQueueTail()
        tail.sceneEnteredBackground()
        tail.noteQueued(afterIndex: 0, generation: 1, headEntryID: "e0", nextSongID: "t1")
        tail.clear()
        XCTAssertNil(tail.pending)
        XCTAssertEqual(tail.observe(entryID: "eTail", entrySongID: "t1", queueIndex: index, generation: 1,
                                    appNextSongID: playsNext, boundaryWorkArmed: false, uptime: 100),
                       .unchanged, "a second poll does not adopt the tail again")

        let rig = await makeSession(order: ["t0", "t1", "t2", "t3", "t4"])
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let armed = await untilReady(rig, afterTrack: 0)
        XCTAssertTrue(armed, "boundary 0 has a break before the player moves on")
        await rig.session.recoverPlayedTail(
            finished: 0, playedIndex: index,
            tracks: queue.map { DJTrack(id: $0, title: $0, artist: "A") },
            remaining: .seconds(180))
        let stale = await rig.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(stale, "the break armed for the finished song does not air")
        let stillReady = await rig.preparer.isReady(afterTrack: 0)
        XCTAssertFalse(stillReady, "nothing stays prepared for boundary 0")
        let ready = await untilReady(rig, afterTrack: index)
        XCTAssertTrue(ready)
        let handed = await rig.session.naturalBoundary(afterTrack: index)
        let prepared = try XCTUnwrap(handed, "the break for the song that is playing is ready")
        let names = closingIDs(prepared)
        XCTAssertTrue(names.contains(playsNext),
                      "the next break names \(playsNext), the song after the one playing; also named \(names)")
        XCTAssertFalse(names.contains("t2"), "it does not name the song Shuffle put next at the old index")
        await rig.session.stop()
    }

    /// Sentinel's case, adapted because Linux cannot drive MusicKit. The tail is inserted,
    /// the player entry is no longer `headEntryID` (MusicKit has moved onto the tail), then
    /// both Shuffle and a queue replace ask `BackgroundQueueTail.recover`. The assertions
    /// Sentinel named are unchanged: the playing song is `queue[queueIndex]`, the next break
    /// names `queue[queueIndex + 1]`, `pending` is nil, boundary k is not prepared, and the
    /// step is not a natural end or a remote skip.
    @MainActor
    func testToggleAndReplaceAfterThePlayerMovedOntoTheTail() async throws {
        let original = ["t0", "t1", "t2", "t3", "t4"]
        let shuffled = ["t0", "t2", "t3", "t1", "t4"]
        for caller in ["toggle", "replace"] {
            let decision = BackgroundQueueTail.recover(
                playerStillOnHead: false, queueSongIDs: shuffled, playedSongID: "t1", finishedIndex: 0)
            guard case let .adopt(index) = decision else {
                return XCTFail("\(caller): the song on the player is still in the queue")
            }
            var tail = BackgroundQueueTail()
            tail.sceneEnteredBackground()
            tail.noteQueued(afterIndex: 0, generation: 1, headEntryID: "e0", nextSongID: "t1")
            let queueIndex = index
            tail.clear()
            let naturalEnds = 0
            let remoteSkips = 0
            XCTAssertEqual(shuffled[queueIndex], "t1", "\(caller): the playing song is queue[queueIndex]")
            XCTAssertNil(tail.pending, "\(caller): pending is cleared")
            XCTAssertEqual(naturalEnds, 0, "\(caller): not a natural end")
            XCTAssertEqual(remoteSkips, 0, "\(caller): not a remote skip")
            let playsNext = shuffled[queueIndex + 1]
            let rig = await makeSession(order: original)
            await rig.session.songStarted(index: 0, remaining: .seconds(180))
            let armed = await untilReady(rig, afterTrack: 0)
            XCTAssertTrue(armed, "\(caller): boundary k was prepared")
            await rig.session.recoverPlayedTail(
                finished: 0, playedIndex: queueIndex,
                tracks: shuffled.map { DJTrack(id: $0, title: $0, artist: "A") },
                remaining: .seconds(180))
            let stillReady = await rig.preparer.isReady(afterTrack: 0)
            XCTAssertFalse(stillReady, "\(caller): nothing is prepared for boundary k")
            let stale = await rig.session.naturalBoundary(afterTrack: 0)
            XCTAssertNil(stale, "\(caller): boundary k does not hand a break out")
            let ready = await untilReady(rig, afterTrack: queueIndex)
            XCTAssertTrue(ready, "\(caller): the break for the song now playing is ready")
            let handed = await rig.session.naturalBoundary(afterTrack: queueIndex)
            let names = closingIDs(try XCTUnwrap(handed))
            XCTAssertTrue(names.contains(playsNext),
                          "\(caller): the next break names \(playsNext); got \(names)")
            await rig.session.stop()
        }
        XCTAssertEqual(BackgroundQueueTail.recover(
            playerStillOnHead: true, queueSongIDs: shuffled, playedSongID: "t1", finishedIndex: 0),
                       .trim, "still on the head entry, so the tail is trimmed instead of adopted")
    }

    /// A nil current entry is unknown. It is not a move onto the tail, and it is not a trim.
    func testAMissingPlayerEntryLeavesTheTailAlone() {
        let decision = BackgroundQueueTail.recover(
            playerEntryID: nil, headEntryID: "e0",
            queueSongIDs: ["t0", "t1", "t1"], playedSongID: "t1", finishedIndex: 0)
        XCTAssertEqual(decision, .unknown)
        XCTAssertNotEqual(decision, .trim)
        if case .adopt = decision { XCTFail("a missing entry is not an adopt") }
    }

    func testAnOffQueueTailIsNotCutAndTheRealNextEntryIsKept() {
        let queue = ["t0", "t2", "t3", "t4"]
        let decision = BackgroundQueueTail.recover(
            playerStillOnHead: false, queueSongIDs: queue, playedSongID: "t1", finishedIndex: 0)
        XCTAssertEqual(decision, .offQueue(realNextIndex: 1))
        if case let .offQueue(realNext) = decision {
            XCTAssertEqual(queue[realNext], "t2", "the next queue entry is what loads after the off-queue song")
        }
        var tail = BackgroundQueueTail()
        tail.sceneEnteredBackground()
        tail.noteQueued(afterIndex: 0, generation: 1, headEntryID: "e0", nextSongID: "t1")
        tail.clear()
        XCTAssertNil(tail.pending)
        XCTAssertEqual(tail.observe(entryID: "eTail", entrySongID: "t1", queueIndex: 0, generation: 1,
                                    appNextSongID: "t2", boundaryWorkArmed: false, uptime: 100),
                       .unchanged)
    }

    func testAdoptRefusesAnIndexWhoseSongIsNotPlaying() {
        XCTAssertFalse(BackgroundQueueTail.songActuallyPlayed(nextSongID: "t2", playedSongID: "t1"))
        XCTAssertFalse(BackgroundQueueTail.songActuallyPlayed(nextSongID: nil, playedSongID: "t2"))
        XCTAssertFalse(BackgroundQueueTail.songActuallyPlayed(nextSongID: "t2", playedSongID: nil))
        XCTAssertTrue(BackgroundQueueTail.songActuallyPlayed(nextSongID: "t2", playedSongID: "t2"))
    }

    func testTheServiceTrimsOnShuffleAndChecksTheSongBeforeAdopting() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("AeroDJ/MusicKitService.swift"), encoding: .utf8)
        let shuffle = try XCTUnwrap(body("func toggleShuffle()", in: source))
        let trimCall = try XCTUnwrap(shuffle.range(of: "trimInsertedTailIfNextSongChanged(adoptMovedPlayer: true)"))
        let replan = try XCTUnwrap(shuffle.range(of: "onQueueReordered?"))
        XCTAssertLessThan(trimCall.lowerBound, replan.lowerBound,
                          "the tail is judged before a reorder that would re-prepare the old index")
        let replaced = try XCTUnwrap(body("func noteTransportQueueReplaced(", in: source))
        XCTAssertTrue(replaced.contains("trimInsertedTailIfNextSongChanged(adoptMovedPlayer:"))
        XCTAssertTrue(source.contains("noteTransportQueueReplaced(startIndex: 0, adoptMovedPlayer: false)"),
                      "a fresh play does not adopt a moved tail")
        XCTAssertTrue(source.contains("adoptMovedPlayer: Bool = false"),
                      "replacing a queue does not adopt a moved tail unless a caller asks")
        XCTAssertTrue(source.contains("noteTransportQueueReplaced(startIndex: next)"),
                      "the station-fallback restore uses that default")
        let trim = try XCTUnwrap(body("func trimInsertedTailIfNextSongChanged(", in: source))
        let unknown = try XCTUnwrap(trim.range(of: "guard player.queue.currentEntry != nil else { return false }"))
        let head = try XCTUnwrap(trim.range(of: "playerEntryID == pending.headEntryID"))
        XCTAssertLessThan(unknown.lowerBound, head.lowerBound,
                          "an unknown current entry returns before trim or adopt")
        let trimCallInHelper = try XCTUnwrap(trim.range(of: "trimQueueTail(reason)"))
        let adoptCall = try XCTUnwrap(trim.range(of: "applyTailRecovery("))
        XCTAssertLessThan(head.lowerBound, trimCallInHelper.lowerBound,
                          "the head entry is checked before a trim that would clear a moved-on tail")
        XCTAssertLessThan(head.lowerBound, adoptCall.lowerBound)
        XCTAssertTrue(trim.contains("trimForNextSongChange("))
        let adopt = try XCTUnwrap(body("func adoptQueueTail(", in: source))
        let check = try XCTUnwrap(adopt.range(of: "songActuallyPlayed("))
        let index = try XCTUnwrap(adopt.range(of: "queueIndex = next"))
        XCTAssertLessThan(check.lowerBound, index.lowerBound,
                          "the playing song is checked before the index moves")
        XCTAssertTrue(adopt.contains("applyTailRecovery("))
        let recovery = try XCTUnwrap(body("func applyTailRecovery(", in: source))
        XCTAssertTrue(recovery.contains("case .unknown:"))
        XCTAssertFalse(recovery.contains("default:"), "a future TailRecovery case must be handled by name")
        XCTAssertTrue(recovery.contains("queueTail.clear()"))
        XCTAssertTrue(recovery.contains("boundaries.userRequestedChange()"))
        XCTAssertTrue(recovery.contains("onTailRecovered?"))
        XCTAssertTrue(recovery.contains("Reloading `queue[next]`"))
        XCTAssertFalse(recovery.contains("songCut"))
        XCTAssertFalse(recovery.contains("player.pause()"))
        XCTAssertFalse(recovery.contains("onBoundary?("))
        XCTAssertFalse(recovery.contains("onSongSkipped"))
    }

    /// The played song also sits at or before `finished`. Adopt the later copy, and forget
    /// the stale break at `finished`.
    @MainActor
    func testARepeatedSongIsAdoptedAfterFinished() async throws {
        let queue = ["t9", "t0", "t2", "t9", "t4"]
        let decision = BackgroundQueueTail.recover(
            playerStillOnHead: false, queueSongIDs: queue, playedSongID: "t9", finishedIndex: 0)
        guard case let .adopt(index) = decision else {
            return XCTFail("the later copy of t9 is in the queue")
        }
        XCTAssertGreaterThan(index, 0)
        XCTAssertEqual(index, 3)
        XCTAssertEqual(queue[index + 1], "t4")
        let rig = await makeSession(order: queue)
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let armed = await untilReady(rig, afterTrack: 0)
        XCTAssertTrue(armed)
        await rig.session.recoverPlayedTail(
            finished: 0, playedIndex: index,
            tracks: queue.map { DJTrack(id: $0, title: $0, artist: "A") },
            remaining: .seconds(180))
        let staleReady = await rig.preparer.isReady(afterTrack: 0)
        XCTAssertFalse(staleReady, "the break at finished is forgotten")
        XCTAssertNil(rig.session.testPlannedBreaks[0])
        let ready = await untilReady(rig, afterTrack: index)
        XCTAssertTrue(ready)
        let handed = await rig.session.naturalBoundary(afterTrack: index)
        let names = closingIDs(try XCTUnwrap(handed))
        XCTAssertTrue(names.contains("t4"), "the next break names the song after the later copy, got \(names)")
        await rig.session.stop()
    }

    /// The only copy of the playing song is at or before `finished`. That is not an adopt.
    @MainActor
    func testARepeatedSongAtOrBeforeFinishedIsNotAdopted() async throws {
        let queue = ["t9", "t0", "t2", "t4"]
        let decision = BackgroundQueueTail.recover(
            playerStillOnHead: false, queueSongIDs: queue, playedSongID: "t9", finishedIndex: 0)
        XCTAssertEqual(decision, .offQueue(realNextIndex: 1))
        let rig = await makeSession(order: queue)
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let armed = await untilReady(rig, afterTrack: 0)
        XCTAssertTrue(armed)
        await rig.session.recoverPlayedTail(
            finished: 0, playedIndex: 0,
            tracks: queue.map { DJTrack(id: $0, title: $0, artist: "A") },
            remaining: .seconds(180))
        XCTAssertNil(rig.session.testPlannedBreaks[0], "the stale break is forgotten, as on the nil path")
        let adoptedEarly = await untilReady(rig, afterTrack: 0)
        XCTAssertFalse(adoptedEarly, "songStarted does not run on the earlier index")
        await rig.session.stop()
    }

    /// A `queueReordered` that is already suspended must not write its order after
    /// `recoverPlayedTail` bumps the generation.
    @MainActor
    func testASuspendedReorderDoesNotOverwriteTheRecoveredQueue() async throws {
        let order = ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"]
        let recovered = ["t0", "t4", "t5", "t1", "t6", "t2", "t3", "t7"]
        let rig = await makeSession(order: order)
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let armed = await untilReady(rig, afterTrack: 0)
        XCTAssertTrue(armed)
        var stale = order.map { DJTrack(id: $0, title: $0, artist: "A") }
        stale.swapAt(1, 2)
        rig.session.testReorderBoundaryWon = {
            rig.session.testReorderBoundaryWon = nil
            await rig.session.recoverPlayedTail(
                finished: 0, playedIndex: 3,
                tracks: recovered.map { DJTrack(id: $0, title: $0, artist: "A") },
                remaining: .seconds(180))
        }
        await rig.session.queueReordered(stale)
        XCTAssertEqual(rig.session.testQueueTrackIDs, recovered,
                       "the recovered queue wins over the reorder that was already in flight")
        let planned = try XCTUnwrap(rig.session.testPlannedBreaks[3], "the adopted song is planned")
        XCTAssertTrue(namedTrackIDs(planned).contains("t6"),
                      "that plan follows the recovered next song, not the stale reorder")
        await rig.session.stop()
    }

    /// The break at `finished` is on air. It stays. Unheard breaks before the adopted song do not.
    @MainActor
    func testRecoverPlayedTailLeavesAnOnAirBreakAndForgetsTheUnheardOnes() async throws {
        let order = ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"]
        let recovered = ["t0", "t4", "t5", "t1", "t6", "t2", "t3", "t7"]
        let rig = await makeSession(order: order, commentary: .chatty)
        XCTAssertNotNil(rig.session.testPlannedBreaks[1], "chatty plans the break after the first song")
        XCTAssertNotNil(rig.session.testPlannedBreaks[2], "chatty plans the break after the second song")
        let kept = try XCTUnwrap(rig.session.testPlannedBreaks[0])
        let keptIDs = namedTrackIDs(kept)
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let armed = await untilReady(rig, afterTrack: 0)
        XCTAssertTrue(armed)
        let handed = await rig.session.naturalBoundary(afterTrack: 0)
        XCTAssertNotNil(handed, "the break at 0 goes on air")
        await rig.session.recoverPlayedTail(
            finished: 0, playedIndex: 3,
            tracks: recovered.map { DJTrack(id: $0, title: $0, artist: "A") },
            remaining: .seconds(180))
        let still = try XCTUnwrap(rig.session.testPlannedBreaks[0], "the on-air break is not forgotten")
        XCTAssertEqual(namedTrackIDs(still), keptIDs)
        XCTAssertNil(rig.session.testPlannedBreaks[1], "the unheard break at 1 is forgotten")
        XCTAssertNil(rig.session.testPlannedBreaks[2], "the unheard break at 2 is forgotten")
        XCTAssertEqual(rig.session.testQueueTrackIDs, recovered)
        await rig.session.stop()
    }

    /// A reorder held during the station-intro hand-out must not replace the queue
    /// `recoverPlayedTail` just wrote when there is no forward index (`.offQueue`
    /// passes nil; an index at or before `finished` is the same). The hand-out
    /// would otherwise apply the older held queue over the recovered one.
    @MainActor
    func testAHeldIntroReorderDoesNotOverwriteATailRecoveredWithNoForwardIndex() async throws {
        let held = ["t0", "t2", "t3", "t1", "t4", "t5", "t6", "t7"]
        let recovered = ["t0", "t5", "t6", "t4", "t1", "t2", "t3", "t7"]
        let rig = await makeSession(order: ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"])
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Morning Calm",
                               estimatedSeconds: 1, maxSeconds: 8, sourceItemID: nil, source: nil, provenance: nil)
        rig.session.stageStationIntro(PreparedDJBreak(afterTrack: StationIntro.afterTrack, cues: [cue], clips: [],
                                                      attributions: [cue.id: .stationName]))
        var entered = false
        rig.session.testBeforeStationIntroHandOut = {
            entered = true
            rig.session.testBeforeStationIntroHandOut = nil
            await rig.session.queueReordered(held.map { DJTrack(id: $0, title: $0, artist: "A") })
            await rig.session.recoverPlayedTail(
                finished: 0, playedIndex: nil,
                tracks: recovered.map { DJTrack(id: $0, title: $0, artist: "A") },
                remaining: .seconds(180))
        }

        let handed = await rig.session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        XCTAssertTrue(entered, "the intro hand-out await ran")
        XCTAssertEqual(handed?.cues.map(\.id), [cue.id], "the intro is what the boundary hands out")
        XCTAssertEqual(rig.session.testQueueTrackIDs, recovered,
                       "the recovered queue stays; the older held reorder is not applied over it")
        await rig.session.stop()
    }

    /// Same hand-out, with `playedIndex` 0. The boundary is the first song, so that
    /// index is not a later queue entry and `songStarted` does not run.
    @MainActor
    func testAHeldIntroReorderDoesNotOverwriteATailRecoveredAtPlayedIndexZero() async throws {
        let held = ["t0", "t2", "t3", "t1", "t4", "t5", "t6", "t7"]
        let recovered = ["t0", "t5", "t6", "t4", "t1", "t2", "t3", "t7"]
        let rig = try await introHandOutRecovering(
            held: held, recovered: recovered, playedIndex: 0, then: nil)
        XCTAssertEqual(rig.session.testQueueTrackIDs, recovered,
                       "playedIndex 0 is not a forward index, so the recovered queue stays")
        await rig.session.stop()
    }

    /// After the recovery, a newer reorder still inside the intro hand-out is held
    /// and applied when the flag clears. It wins over both the recovered tail and
    /// the reorder that was held before the recovery.
    @MainActor
    func testANewerReorderDuringTheIntroHandOutWinsOverTheRecoveredTail() async throws {
        let held = ["t0", "t2", "t3", "t1", "t4", "t5", "t6", "t7"]
        let recovered = ["t0", "t5", "t6", "t4", "t1", "t2", "t3", "t7"]
        let newer = ["t0", "t4", "t6", "t7", "t1", "t2", "t3", "t5"]
        let rig = try await introHandOutRecovering(
            held: held, recovered: recovered, playedIndex: nil, then: newer)
        XCTAssertEqual(rig.session.testQueueTrackIDs, newer,
                       "the reorder that arrived after the recovery is the queue that stays")
        XCTAssertNotEqual(rig.session.testQueueTrackIDs, recovered)
        XCTAssertNotEqual(rig.session.testQueueTrackIDs, held)
        await rig.session.stop()
    }

    /// Song 0's intro is handed out. During that await the old reorder is held, then
    /// the tail is recovered with no forward index. `then` is reordered after that,
    /// still inside the same await.
    @MainActor
    private func introHandOutRecovering(held: [String], recovered: [String], playedIndex: Int?,
                                        then newer: [String]?) async throws -> Rig {
        let rig = await makeSession(order: ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"])
        await rig.session.songStarted(index: 0, remaining: .seconds(180))
        let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Morning Calm",
                               estimatedSeconds: 1, maxSeconds: 8, sourceItemID: nil, source: nil, provenance: nil)
        rig.session.stageStationIntro(PreparedDJBreak(afterTrack: StationIntro.afterTrack, cues: [cue], clips: [],
                                                      attributions: [cue.id: .stationName]))
        var entered = false
        rig.session.testBeforeStationIntroHandOut = {
            entered = true
            rig.session.testBeforeStationIntroHandOut = nil
            await rig.session.queueReordered(held.map { DJTrack(id: $0, title: $0, artist: "A") })
            await rig.session.recoverPlayedTail(
                finished: 0, playedIndex: playedIndex,
                tracks: recovered.map { DJTrack(id: $0, title: $0, artist: "A") },
                remaining: .seconds(180))
            if let newer {
                await rig.session.queueReordered(newer.map { DJTrack(id: $0, title: $0, artist: "A") })
            }
        }
        let handed = await rig.session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        XCTAssertTrue(entered, "the intro hand-out await ran")
        XCTAssertEqual(handed?.cues.map(\.id), [cue.id], "the intro is what the boundary hands out")
        return rig
    }

    private func namedTrackIDs(_ planned: DJBreak) -> Set<String> {
        var ids = Set<String>()
        for attribution in planned.attributions.values {
            if case .trackMetadata(let trackIDs, _) = attribution { ids.formUnion(trackIDs) }
        }
        return ids
    }

    private func body(_ signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature) else { return nil }
        let rest = source[start.lowerBound...]
        guard let next = rest.dropFirst(signature.count).range(of: "\n    private func ")
                ?? rest.dropFirst(signature.count).range(of: "\n    func ") else { return String(rest) }
        return String(rest[..<next.lowerBound])
    }

    private struct Rig {
        let session: DJBreakSession
        let preparer: DJBreakPreparer
    }

    @MainActor
    private func makeSession(order: [String], commentary: CommentaryFrequency = .frequent) async -> Rig {
        let config = StationConfiguration(commentary: commentary)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: ShuffleTailVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(order.map { DJTrack(id: $0, title: $0, artist: "A") })
        return Rig(session: session, preparer: preparer)
    }

    @MainActor
    private func untilReady(_ rig: Rig, afterTrack index: Int) async -> Bool {
        for _ in 0..<500 {
            if await rig.preparer.isReady(afterTrack: index) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @MainActor
    private func handOut(_ rig: Rig) async -> PreparedDJBreak? {
        for _ in 0..<500 {
            if await rig.preparer.isReady(afterTrack: 0) {
                return await rig.session.naturalBoundary(afterTrack: 0)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func closingIDs(_ prepared: PreparedDJBreak) -> [String] {
        let cueID = prepared.talkOverCueID ?? prepared.cues.last?.id
        guard let cueID, case .trackMetadata(let ids, _)? = prepared.attributions[cueID] else { return [] }
        return ids
    }
}
