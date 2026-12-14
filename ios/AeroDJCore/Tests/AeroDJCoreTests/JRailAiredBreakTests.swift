import XCTest
@testable import AeroDJCore

/// A short on-device voice so a planned break can finish and be handed out.
private struct AiredBreakVoice: VoiceProvider {
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        VoiceArtifact(data: Data(text.utf8), durationSeconds: 0.05, billableUnits: 0,
                      provider: "device", cacheKey: nil)
    }
}

/// Breaks that already aired stay taken. Previous and a repeat-all wrap both
/// come back to that entry; the natural end hands out nil and does not prepare
/// the break again. -Atlas
final class JRailAiredBreakTests: XCTestCase {
    private struct Rig {
        let session: DJBreakSession
        let preparer: DJBreakPreparer
        let log: AiredBreakLog
    }

    @MainActor
    private func rig() async -> Rig {
        let config = StationConfiguration(commentary: .frequent)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: AiredBreakVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let log = AiredBreakLog()
        await preparer.observe { log.append($0) }
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(djTracks(8))
        return Rig(session: session, preparer: preparer, log: log)
    }

    @MainActor
    private func untilReady(_ r: Rig) async {
        for _ in 0..<500 {
            if await r.preparer.isReady(afterTrack: 0) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("break 0 did not become ready")
    }

    /// Song 0's break airs. `taken` records it.
    @MainActor
    private func airBreakZero(_ r: Rig) async {
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await untilReady(r)
        let handed = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNotNil(handed, "the first natural end hands the break out")
        let taken = await r.preparer.testTaken(afterTrack: 0)
        XCTAssertTrue(taken)
        XCTAssertEqual(r.log.preparing(0), 1)
    }

    /// Coming back to 0 goes through songStarted, which opens the boundary.
    /// `mayRearm` is false because `taken` already has 0, so nothing is prepared.
    /// The next natural end hands out nil.
    @MainActor
    private func returnToAiredBreak(_ r: Rig) async {
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        let rearm = await r.preparer.mayRearm(afterTrack: 0)
        XCTAssertFalse(rearm, "a taken boundary is not prepared again")
        XCTAssertEqual(r.log.preparing(0), 1, "songStarted did not start a second render")
        let again = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the aired break is not handed out again")
    }

    @MainActor
    func testPreviousBackToAnAiredBreakHandsOutNil() async {
        let r = await rig()
        await airBreakZero(r)
        await r.session.songStarted(index: 1, remaining: .seconds(180))
        await r.session.songCut(afterTrack: 1)
        await returnToAiredBreak(r)
        await r.session.stop()
    }

    @MainActor
    func testRepeatAllWrapBackToAnAiredBreakHandsOutNil() async {
        let r = await rig()
        await airBreakZero(r)
        await returnToAiredBreak(r)
        await r.session.stop()
    }
}

private final class AiredBreakLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [DJBreakPreparer.DJBreakEvent] = []
    func append(_ event: DJBreakPreparer.DJBreakEvent) { lock.lock(); events.append(event); lock.unlock() }
    func preparing(_ k: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return events.filter { if case .preparing(k, _) = $0 { true } else { false } }.count
    }
}

/// A shuffle-on start and a restored queue hand the DJ the play order, so the
/// intro for the current song names the song that actually follows it. -Atlas
final class JRailPlayOrderBreakTests: XCTestCase {
    private struct Rig {
        let session: DJBreakSession
        let preparer: DJBreakPreparer
    }

    private func entry(_ id: String) -> QueueTransport.Entry {
        QueueTransport.Entry(trackID: id, hasSong: true)
    }

    private func track(_ id: String) -> DJTrack {
        DJTrack(id: id, title: id, artist: "A")
    }

    /// Seed 7 on four upcoming ids is the permutation QueueTransportTests pins for a, b, c, d.
    private func shuffledTail() -> [String] {
        var transport = QueueTransport()
        let upcoming = ["t1", "t2", "t3", "t4"].map { entry($0) }
        return transport.toggleShuffle(upcoming: upcoming, seed: 7).map(\.trackID)
    }

    @MainActor
    private func rig(order: [String]) async -> Rig {
        let config = StationConfiguration(commentary: .frequent)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: AiredBreakVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(order.map { track($0) })
        return Rig(session: session, preparer: preparer)
    }

    /// One natural end, after the break is ready. Calling it early would take a skip and close the boundary.
    @MainActor
    private func handOut(_ r: Rig) async -> PreparedDJBreak? {
        for _ in 0..<500 {
            if await r.preparer.isReady(afterTrack: 0) {
                return await r.session.naturalBoundary(afterTrack: 0)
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

    @MainActor
    func testShuffleOnStartNamesTheRealNextSong() async throws {
        let tail = shuffledTail()
        XCTAssertEqual(tail, ["t2", "t3", "t1", "t4"])
        let r = await rig(order: ["t0"] + tail)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        let handed = await handOut(r)
        let prepared = try XCTUnwrap(handed)
        XCTAssertEqual(closingIDs(prepared), ["t2"], "the intro names the shuffled next song, not t1")
        await r.session.stop()
    }

    @MainActor
    func testRestoredQueueNamesTheRealNextSong() async throws {
        let tail = shuffledTail()
        let r = await rig(order: ["t0", "t1", "t2", "t3", "t4"])
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await r.session.queueReordered((["t0"] + tail).map { track($0) })
        let handed = await handOut(r)
        let prepared = try XCTUnwrap(handed, "the rebuilt break is ready")
        XCTAssertEqual(closingIDs(prepared), ["t2"], "the restored play order names t2, not the original t1")
        await r.session.stop()
    }
}
