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
        let trimCall = try XCTUnwrap(shuffle.range(of: "trimInsertedTailIfNextSongChanged()"))
        let replan = try XCTUnwrap(shuffle.range(of: "onQueueReordered?"))
        XCTAssertLessThan(trimCall.lowerBound, replan.lowerBound,
                          "the stale tail is removed before the DJ replans")
        let replaced = try XCTUnwrap(body("func noteTransportQueueReplaced(", in: source))
        XCTAssertTrue(replaced.contains("trimInsertedTailIfNextSongChanged()"))
        let trim = try XCTUnwrap(body("func trimInsertedTailIfNextSongChanged()", in: source))
        XCTAssertTrue(trim.contains("trimQueueTail(reason)"))
        XCTAssertTrue(trim.contains("trimForNextSongChange("))
        let adopt = try XCTUnwrap(body("func adoptQueueTail(", in: source))
        let check = try XCTUnwrap(adopt.range(of: "songActuallyPlayed("))
        let index = try XCTUnwrap(adopt.range(of: "queueIndex = next"))
        XCTAssertLessThan(check.lowerBound, index.lowerBound,
                          "the playing song is checked before the index moves")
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
    private func makeSession(order: [String]) async -> Rig {
        let config = StationConfiguration(commentary: .frequent)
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
