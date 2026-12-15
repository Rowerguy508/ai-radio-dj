import XCTest
@testable import AeroDJCore

/// Stale "up next" (-Fry): a station change that changes what plays (seeds, reach, discovery)
/// makes the station queue feed hand off a new queue after this boundary's break. The break was
/// written during the old song, so its intro names `tracks[k + 1]` of the old queue. That intro
/// is dropped at the boundary; greetings and back-announces stay. Other edits leave it untouched.
/// One song per tier for any seed, so a station queue feed can build a refill.
private struct RefillCatalog: StationSeedCatalog {
    private func songs(_ seed: StationSeed, _ tier: String) -> [StationCandidate] {
        (0..<4).map { StationCandidate(track: TrackInfo(id: "\(seed.catalogID)-\(tier)-\($0)", title: "Title \($0)",
                                                         artistName: "\(seed.catalogID)-artist-\($0)")) }
    }
    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { songs(seed, "core") }
    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { songs(seed, "related") }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { songs(seed, "broad") }
}

private struct WordVoice: VoiceProvider {
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        let words = SpeechDelivery.plainText(fromSSML: text).split(separator: " ").count
        return VoiceArtifact(data: Data(text.utf8), durationSeconds: Double(words) * 0.3,
                             billableUnits: 0, provider: "device", cacheKey: nil)
    }
}

// No class-level @MainActor (same as Atlas's bc77569): Linux XCTest discovery (Swift 6.2) aborts
// casting a @MainActor sync test. Async tests and helpers are @MainActor per member. -Fry
final class StaleUpNextDropTests: XCTestCase {
    private struct Rig {
        let session: DJBreakSession
        let station: StationConfigurationModel
        let dj: DJPresentationStore
        let preparer: DJBreakPreparer
    }

    private static func seeded(_ id: String) -> StationConfiguration {
        var config = StationConfiguration(commentary: .frequent)
        config.seeds = [StationSeed(kind: .artist, catalogID: id, name: "Artist \(id)")]
        return config
    }

    /// A seeded station, a song holding (edits wait for the boundary), and a planned queue.
    @MainActor
    private func rig(tracks: Int = 8, commentary: CommentaryFrequency = .frequent) async -> Rig {
        var config = Self.seeded("old")
        config.commentary = commentary
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        await station.setPlaybackActivity(.holdingSong)
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: WordVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let dj = DJPresentationStore()
        let session = DJBreakSession(preparer: preparer, station: station, dj: dj, seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(djTracks(tracks))
        return Rig(session: session, station: station, dj: dj, preparer: preparer)
    }

    @MainActor
    private func until(_ condition: @escaping @MainActor () -> Bool, _ message: String = "") async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    /// Song 0 plays and its break renders, then the edit is saved mid-song (pending).
    @MainActor
    private func readyBreakAfterSongZero(_ r: Rig, edit: @escaping @MainActor () async -> Void) async {
        XCTAssertEqual(r.session.plannedBoundaries.first, 0)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready before the boundary")
        await edit()
        await r.station.saveChanges()
        XCTAssertTrue(r.station.hasPendingChanges, "mid-song: waits for the boundary")
    }

    @MainActor
    private func names(_ trackID: String, in prepared: PreparedDJBreak) -> [NarrationCue] {
        prepared.cues.filter {
            if case .trackMetadata(let ids, _)? = prepared.attributions[$0.id] { ids.contains(trackID) } else { false }
        }
    }

    // (1) Seeds change promoted at boundary 0: the intro for old t1 is dropped, the greeting stays.
    @MainActor
    func testSeedsChangeDropsTheStaleIntroButKeepsTheGreeting() async throws {
        let r = await rig()
        await readyBreakAfterSongZero(r) { await r.station.setSeeds(Self.seeded("new").seeds) }

        let handed = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertEqual(r.station.active.seeds.map(\.catalogID), ["new"], "promoted at this boundary")
        let prepared = try XCTUnwrap(handed, "the greeting is still true: the break plays")
        XCTAssertNil(r.session.lastNoBreak)
        XCTAssertTrue(names("t1", in: prepared).isEmpty, "no 'up next' for a song that will not play")
        XCTAssertFalse(prepared.cues.isEmpty)
        XCTAssertTrue(prepared.cues.allSatisfy { prepared.attributions[$0.id] == .presenter },
                      "the greeting stays")
        let kept = Set(prepared.cues.map(\.id))
        XCTAssertTrue(prepared.clips.allSatisfy { kept.contains($0.cueID) }, "no clip for a dropped cue")
        XCTAssertEqual(Set(prepared.attributions.keys), kept)
    }

    // (2) An edit that does not change what plays (energy) leaves the break untouched.
    @MainActor
    func testEnergyChangeKeepsTheIntro() async throws {
        let r = await rig()
        await readyBreakAfterSongZero(r) { await r.station.setEnergy(0.9) }

        let handed = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertEqual(r.station.active.energy, 0.9, "promoted at this boundary")
        let prepared = try XCTUnwrap(handed)
        XCTAssertEqual(names("t1", in: prepared).count, 1, "the intro still names the next song")
        XCTAssertTrue(prepared.cues.contains { prepared.attributions[$0.id] == .presenter })
        XCTAssertEqual(prepared.cues.count, prepared.clips.count)
    }

    // (3) A break whose only cue is the stale intro is skipped; music plays at once.
    @MainActor
    func testABreakWithOnlyTheStaleIntroIsSkipped() async {
        let r = await rig()
        XCTAssertFalse(r.session.plannedBoundaries.contains(1))
        await r.session.songStarted(index: 1, remaining: .seconds(180))
        let intro = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Up next, Song 2 by Artist 2.",
                                 estimatedSeconds: 2, maxSeconds: 8, sourceItemID: nil, source: nil, provenance: nil)
        await r.preparer.testRecord(.ready(PreparedDJBreak(
            afterTrack: 1, cues: [intro], clips: [],
            attributions: [intro.id: .trackMetadata(trackIDs: ["t2"])])), afterTrack: 1)
        await r.station.setReach(.broad)
        await r.station.saveChanges()
        XCTAssertTrue(r.station.hasPendingChanges)

        let handed = await r.session.naturalBoundary(afterTrack: 1)
        XCTAssertNil(handed, "nothing true left to say: music plays at once")
        XCTAssertEqual(r.session.lastNoBreak?.reason, .cancelled)
        XCTAssertFalse(r.dj.studioState.isOnAir)
    }

    // The predicate mirrors the feed's hand-off rule and fails closed.
    func testNextSongMayChangePredicate() {
        MainActor.assumeIsolated {
            let a = StationQueueKey(Self.seeded("a")), b = StationQueueKey(Self.seeded("b"))
            typealias S = DJBreakSession
            XCTAssertFalse(S.nextSongMayChange(queue: .known(a), before: a, after: a), "same station")
            XCTAssertTrue(S.nextSongMayChange(queue: .known(a), before: a, after: b), "promoted here")
            XCTAssertTrue(S.nextSongMayChange(queue: .known(a), before: b, after: b), "promoted earlier, not handed off yet")
            XCTAssertFalse(S.nextSongMayChange(queue: .known(b), before: b, after: b), "queue already on the new station")
            XCTAssertTrue(S.nextSongMayChange(queue: .known(nil), before: a, after: a), "reported seedless queue hands off once built (#301)")
            XCTAssertFalse(S.nextSongMayChange(queue: .known(a), before: nil, after: nil), "no seeds: queue kept")
            XCTAssertTrue(S.nextSongMayChange(queue: .unknown, before: a, after: a), "unknown fails closed")
        }
    }
    // (4) Queue-end refill (Atlas's 431ef68): the refill keeps the station's StationQueueKey, so the
    // boundary before the last song keeps its intro, and the refill's first song is that same track.
    @MainActor
    func testAQueueEndRefillKeepsTheIntroForTheLastSong() async throws {
        let r = await rig(tracks: 2)
        XCTAssertEqual(r.session.plannedBoundaries.first, 0)
        let queue = ["t0", "t1"]
        let feed = StationQueueFeed<String>(resolver: CatalogStationSeedResolver(catalog: RefillCatalog()),
                                            materialize: { $0.map(\.id) }, options: .init(seedSource: .perDay), day: { 42 })
        feed.queueStarted(for: r.station.committedDisplayed, songCount: queue.count)
        _ = await feed.prepare(r.station.active)
        let key = StationQueueKey(r.station.active)
        XCTAssertNotNil(key)
        XCTAssertEqual(feed.stagedKey, key, "the refill is built for the playing station")

        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready before the boundary")
        let handed = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertEqual(StationQueueKey(r.station.active), key, "no station change: same key")
        let prepared = try XCTUnwrap(handed, "the break plays")
        XCTAssertNil(r.session.lastNoBreak)
        XCTAssertEqual(names("t1", in: prepared).count, 1, "the intro still names the last song")
        XCTAssertEqual(prepared.cues.count, prepared.clips.count)

        // After the break, the player asks the feed for the next song: the real refill hand-off.
        let refill = try XCTUnwrap(feed.queueForNextSong(after: 0, in: queue, active: r.station.active,
                                                         playbackMayStart: true, sameSong: ==))
        XCTAssertEqual(refill.first, "t1", "the song the intro named is the song that plays next")
        XCTAssertGreaterThan(refill.count, 1, "the station continues after it")
        XCTAssertEqual(feed.playingKey, key, "a refill keeps the StationQueueKey")
    }

    // (5) #301: seedless queue started, seeded station saved while build is notReady at B1,
    // then ready at B2: the session must not adopt the new key at B1, so B2 drops the stale intro.
    @MainActor
    func testSeedlessQueueDropsStaleUpNextIntroAtLaterHandOffBoundary() async throws {
        let seedless = StationConfiguration(commentary: .frequent)
        XCTAssertNil(StationQueueKey(seedless))
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: seedless))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        await station.setPlaybackActivity(.holdingSong)
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: WordVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: seedless.cadence())
        let dj = DJPresentationStore()
        let session = DJBreakSession(preparer: preparer, station: station, dj: dj, seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(djTracks(10))

        let feed = StationQueueFeed<String>(resolver: CatalogStationSeedResolver(catalog: RefillCatalog()),
                                            materialize: { $0.map(\.id) }, options: .init(seedSource: .perDay), day: { 42 })
        feed.queueStarted(for: station.committedDisplayed, songCount: 10)
        XCTAssertTrue(feed.queueStartReported)
        XCTAssertNil(feed.playingKey)

        // Save a seeded station while the feed's build is still notReady.
        await station.applyRecipe(StationRecipe(name: "A Radio", configuration: Self.seeded("a")))
        XCTAssertTrue(station.hasPendingChanges)

        // B1: station promotes, feed build is notReady so it keeps the seedless queue.
        _ = await session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(feed.takeForBoundary(active: station.active, playbackMayStart: true),
                     "B1: feed build is notReady yet")
        XCTAssertNil(feed.playingKey, "feed must not adopt key when queueStartReported is true")

        // Now the feed finishes building before B2.
        _ = await feed.prepare(station.active)
        XCTAssertEqual(feed.stagedKey, StationQueueKey(station.active))

        // Prepare a real planned break at B2 whose script actually introduces the next song.
        let b2 = try XCTUnwrap(session.plannedBoundaries.first { k in
            guard k > 0, let brk = session.testPlannedBreaks[k] else { return false }
            let nextID = "t\(k + 1)"
            return brk.attributions.values.contains {
                if case .trackMetadata(let ids, _) = $0 { return ids.contains(nextID) }
                return false
            }
        }, "expected a planned break after B1 that introduces the next track")
        let nextTrackID = "t\(b2 + 1)"
        await session.songStarted(index: b2, remaining: .seconds(180))
        await until({ if case .ready = dj.studioState { true } else { false } }, "B2 ready before the boundary")

        // B2: feed hands off to the seeded station, so the session must drop any stale intro for nextTrackID.
        let handedBreak = await session.naturalBoundary(afterTrack: b2)
        let handedQueue = feed.takeForBoundary(active: station.active, playbackMayStart: true)
        XCTAssertNotNil(handedQueue, "B2: feed hands off to the new seeded station")
        if let handedBreak {
            XCTAssertTrue(names(nextTrackID, in: handedBreak).isEmpty,
                          "B2 must drop the stale up-next intro for \(nextTrackID) (#301)")
        } else {
            XCTAssertEqual(session.lastNoBreak?.reason, .cancelled,
                           "if only the stale intro was left, the break is skipped as cancelled")
        }
    }

    /// Queue order with the playing song kept at index 0 and `t2` moved into the next slot.
    private func nextIsT2(_ tracks: [DJTrack]) -> [DJTrack] {
        var copy = tracks
        copy.swapAt(1, 2)
        return copy
    }

    /// Playing song stays at index 0. `t3` is the next song.
    private func nextIsT3(_ tracks: [DJTrack]) -> [DJTrack] {
        var copy = tracks
        copy.swapAt(1, 3)
        return copy
    }

    /// True when a planned break has a cue attributed only to `id` (the next song).
    private func solely(_ id: String, on planned: DJBreak) -> Bool {
        planned.attributions.values.contains { attribution in
            if case .trackMetadata(let ids, _) = attribution { return ids == [id] }
            return false
        }
    }

    /// True when every track a planned break names is one of `ids`.
    /// A back-announce names the song that just played; a forward-sell names the next one.
    private func namesOnly(_ ids: Set<String>, on planned: DJBreak) -> Bool {
        planned.attributions.values.allSatisfy { attribution in
            guard case .trackMetadata(let trackIDs, _) = attribution else { return true }
            return Set(trackIDs).isSubset(of: ids)
        }
    }

    /// The closing line is the cue attributed to the next song (`trackMetadata`).
    private func closingTrackIDs(_ prepared: PreparedDJBreak) -> [String] {
        let cueID = prepared.talkOverCueID ?? prepared.cues.last?.id
        guard let cueID, case .trackMetadata(let ids, _)? = prepared.attributions[cueID] else { return [] }
        return ids
    }

    @MainActor
    private func stops(on r: Rig) -> (@MainActor () -> Int) {
        let count = Count()
        r.session.onBreakMustStop = { _, _ in count.value += 1 }
        return { count.value }
    }

    /// (a) A ready break names t1. Reorder makes t2 next. The boundary does not hand
    /// out a t1 cue, and the rebuilt closing cue is attributed to t2.
    @MainActor
    func testReorderDropsTheStaleBreakAndRebuildsTheClosingCueForTheNewNextSong() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready before the reorder")
        let original = r.session.testQueueTrackIDs
        XCTAssertEqual(Array(original.prefix(3)), ["t0", "t1", "t2"])

        let moved = nextIsT2(djTracks(original.count))
        await r.session.queueReordered(moved)
        var ready = false
        for _ in 0..<500 {
            if await r.preparer.isReady(afterTrack: 0) { ready = true; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(ready, "the rebuilt break renders before the boundary")

        let handedBreak = await r.session.naturalBoundary(afterTrack: 0)
        let handed = try XCTUnwrap(handedBreak, "the new script airs")
        XCTAssertTrue(names("t1", in: handed).isEmpty, "the stale next song is not named")
        XCTAssertEqual(closingTrackIDs(handed), ["t2"], "the closing cue names the new next song")
        XCTAssertEqual(stopCount(), 0, "the playing song is not cut")
        XCTAssertEqual(r.session.testQueueTrackIDs, moved.map(\.id))
    }

    /// (b) A break already on air stays on air. The queue is not replaced under it.
    @MainActor
    func testReorderLeavesABreakThatIsAlreadyOnAir() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let first = await r.session.naturalBoundary(afterTrack: 0)
        let handed = try XCTUnwrap(first)
        XCTAssertEqual(names("t1", in: handed).count, 1)
        r.session.playbackStarted(afterTrack: 0)
        XCTAssertTrue(r.dj.studioState.isOnAir)
        let original = r.session.testQueueTrackIDs

        await r.session.queueReordered(nextIsT2(djTracks(original.count)))

        XCTAssertTrue(r.dj.studioState.isOnAir, "the break that is speaking stays on air")
        XCTAssertEqual(r.session.testQueueTrackIDs, original, "tracks are not swapped under the break on air")
        XCTAssertEqual(stopCount(), 0, "an on-air break is not stopped")
        let again = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the aired break is not handed out again")
    }

    /// (c) The boundary takes the old break while reorder is suspended on the preparer.
    /// The old script airs intact, the queue is not replaced under it, and it does not air twice.
    @MainActor
    func testReorderDoesNotSwapTracksWhenTheBoundaryAirsDuringCancel() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        var aired: PreparedDJBreak?
        r.session.testReorderBoundaryWon = {
            aired = await r.session.naturalBoundary(afterTrack: 0)
            r.session.playbackStarted(afterTrack: 0)
        }

        await r.session.queueReordered(nextIsT2(djTracks(original.count)))

        let handed = try XCTUnwrap(aired, "the old break aired during the reorder")
        XCTAssertEqual(names("t1", in: handed).count, 1, "the old script aired intact")
        XCTAssertEqual(closingTrackIDs(handed), ["t1"])
        XCTAssertTrue(r.dj.studioState.isOnAir)
        XCTAssertEqual(r.session.testQueueTrackIDs, original, "tracks are not swapped under the break that aired")
        XCTAssertEqual(stopCount(), 0)
        let again = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the break does not air a second time")
    }

    /// The song advances while reorder is suspended. The new order is applied
    /// after the song now playing, not from the index captured before the hop.
    @MainActor
    func testReorderBailsWhenTheSongAdvancesDuringTheHop() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        r.session.testReorderBoundaryWon = {
            await r.session.songStarted(index: 1, remaining: .seconds(180))
        }

        await r.session.queueReordered(nextIsT2(djTracks(original.count)))

        // Song 0's reorder put t2 next. The song now playing is t1, and in that
        // order the song after t1 is t3. The played t0 stays in front.
        XCTAssertEqual(r.session.testQueueTrackIDs, ["t0", "t1", "t3", "t4", "t5", "t6", "t7"],
                       "the new order is applied after the song now playing")
        XCTAssertEqual(stopCount(), 0, "advancing the song is not a cut")
    }

    /// (B) The song advances during the hop and no break airs. The new order is
    /// applied after the song now playing, and that song's planned break names the new next song.
    @MainActor
    func testReorderFollowsTheSongThatAdvancedDuringTheHop() async throws {
        let r = await rig(commentary: .chatty)
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        r.session.testReorderBoundaryWon = {
            r.session.testReorderBoundaryWon = nil
            await r.session.songStarted(index: 1, remaining: .seconds(180))
        }

        await r.session.queueReordered(nextIsT2(djTracks(original.count)))

        XCTAssertEqual(r.session.testQueueTrackIDs, ["t0", "t1", "t3", "t4", "t5", "t6", "t7"])
        let planned = try XCTUnwrap(r.session.testPlannedBreaks[1], "the song now playing gets a break")
        // The shape picker does not rewind, so this boundary may back-announce the song
        // now playing instead of forward-selling. Either way it follows the new order:
        // the song now playing is t1 and the song after it is t3, never the stale t2.
        XCTAssertTrue(namesOnly(["t1", "t3"], on: planned),
                      "that break names the song now playing or the new next song")
        XCTAssertFalse(solely("t2", on: planned), "the stale next song is not named")
        XCTAssertEqual(stopCount(), 0)
    }

    /// (A) Shuffle starts, then shuffle-off restores the original order while the
    /// first call is still suspended. The original order is the one that stays.
    @MainActor
    func testALaterReorderBackToTheOriginalOrderBeatsTheOneStillSuspended() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        let restored = djTracks(original.count)
        r.session.testReorderBoundaryWon = {
            r.session.testReorderBoundaryWon = nil
            await r.session.queueReordered(restored)
        }

        await r.session.queueReordered(nextIsT2(restored))

        XCTAssertEqual(r.session.testQueueTrackIDs, original)
        let planned = try XCTUnwrap(r.session.testPlannedBreaks[0])
        XCTAssertTrue(solely("t1", on: planned), "the planned break still names the original next song")
        XCTAssertFalse(solely("t2", on: planned))
        XCTAssertEqual(stopCount(), 0)
    }

    /// (C) The boundary has taken the break and is suspended in purge, before onAir
    /// is set. A reorder in that gap must not swap the queue or prepare a second break.
    @MainActor
    func testReorderDuringTheBoundaryPurgeGapDoesNotSwapOrPrepareASecondBreak() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        let expired = ConnectionItem(id: UUID(), integration: .calendar, title: "[TEST] expired",
                                     state: .approved, expiresAt: Date(timeIntervalSince1970: 0),
                                     sensitivity: .medium)
        let purger = HoldingPurger()
        r.session.purger = purger
        await r.session.queueStarted(djTracks(8), sources: [expired])
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        var entered = false
        purger.hold = {
            entered = true
            await r.session.queueReordered(self.nextIsT2(djTracks(8)))
        }

        let handedBreak = await r.session.naturalBoundary(afterTrack: 0)
        let handed = try XCTUnwrap(handedBreak, "the break already taken still airs")
        XCTAssertTrue(entered, "the boundary reached the purge await")
        XCTAssertEqual(names("t1", in: handed).count, 1, "the t1 script airs once")
        XCTAssertEqual(r.session.testQueueTrackIDs, original, "tracks are not swapped under that break")
        let preparedAgain = await r.preparer.isReady(afterTrack: 0)
        XCTAssertFalse(preparedAgain, "no second break is prepared for this boundary")
        let again = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the break does not air a second time")
        XCTAssertEqual(stopCount(), 0)
    }

    /// Two reorders overlap on the preparer hop. The later one is the order that stays.
    @MainActor
    func testAnOlderReorderDoesNotOverwriteANewerOne() async throws {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        let newer = nextIsT3(djTracks(original.count))
        r.session.testReorderBoundaryWon = {
            r.session.testReorderBoundaryWon = nil
            await r.session.queueReordered(newer)
        }

        await r.session.queueReordered(nextIsT2(djTracks(original.count)))

        XCTAssertEqual(r.session.testQueueTrackIDs, newer.map(\.id),
                       "the later reorder is the one that stays")
        XCTAssertNotEqual(r.session.testQueueTrackIDs.dropFirst().first, "t2",
                          "the older reorder must not win")
        XCTAssertEqual(stopCount(), 0)
    }

    /// A reorder during the intro hand-out is held and applied once the flag clears.
    /// Boundary 0 stays taken. The new order starts at the song after the intro,
    /// and the break at boundary 1 names the song after that one.
    @MainActor
    func testReorderDuringStationIntroHandOutAppliesAfterTheFlagClears() async throws {
        let order = nextIsT2(djTracks(8))
        let held = try await introHandOutDuringReorder(order)
        XCTAssertEqual(held.handed.cues.map(\.id), [held.cue.id], "the intro airs once")
        XCTAssertEqual(held.session.testQueueTrackIDs, order.map(\.id),
                       "the held reorder is applied from the song after the intro")
        assertIntroWasTheOnlySkip(held)
        await assertBoundaryKStaysTaken(held)
        try await assertPreparedBreakNames(order[2].id, on: held)
        XCTAssertEqual(held.stopCount(), 0)
    }

    /// The break handed out is the intro. A reorder in that await does not cancel it.
    @MainActor
    func testStationIntroIsNotSkippedWhenReorderLandsDuringHandOut() async throws {
        let held = try await introHandOutDuringReorder(self.nextIsT2(djTracks(8)))
        XCTAssertEqual(held.handed.cues.map(\.id), [held.cue.id], "the returned break is the intro")
        XCTAssertFalse(held.session.testReportedSkips.contains { $0.1 == .cancelled },
                       "the intro is not reported cancelled")
        assertIntroWasTheOnlySkip(held)
        XCTAssertEqual(held.stopCount(), 0)
    }

    /// A reorder sent while the station edit is applying still lands. The song
    /// after this boundary is the one the feed handed in.
    @MainActor
    func testReorderDuringTheStationBoundaryAwaitStillApplies() async throws {
        let r = await rig()
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let feed = nextIsT2(djTracks(8))
        var entered = false
        r.session.testBeforeSongBoundary = {
            entered = true
            r.session.testBeforeSongBoundary = nil
            await r.session.queueReordered(feed)
        }

        _ = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertTrue(entered, "the station-boundary await ran")
        await r.session.songStarted(index: 1, remaining: .seconds(180))
        XCTAssertEqual(r.session.testQueueTrackIDs[1], feed[1].id,
                       "tracks[k + 1] matches the feed after the next song starts")
        XCTAssertEqual(r.session.testQueueTrackIDs, feed.map(\.id))
    }

    /// Two reorders during the hand-out. Only the later queue is applied.
    @MainActor
    func testTwoReordersDuringStationIntroHandOutApplyOnlyTheLast() async throws {
        let first = nextIsT2(djTracks(8))
        let last = nextIsT3(djTracks(8))
        let held = try await introHandOutDuringReorder(first, last)
        XCTAssertEqual(held.session.testQueueTrackIDs, last.map(\.id))
        XCTAssertNotEqual(held.session.testQueueTrackIDs, first.map(\.id))
        assertIntroWasTheOnlySkip(held)
        await assertBoundaryKStaysTaken(held)
        try await assertPreparedBreakNames(last[2].id, on: held)
        XCTAssertEqual(held.stopCount(), 0)
    }

    /// Shuffle during the hand-out. The queue and the prepared break follow the shuffled next song.
    @MainActor
    func testShuffleDuringStationIntroHandOutAppliesTheShuffledNextSong() async throws {
        let shuffled = shuffledFromThePlayingSong(seed: 1)
        XCTAssertNotEqual(shuffled[1].id, "t1", "this seed changes the song that plays next")
        let held = try await introHandOutDuringReorder(shuffled)
        XCTAssertEqual(held.session.testQueueTrackIDs, shuffled.map(\.id))
        XCTAssertEqual(held.session.testQueueTrackIDs[1], shuffled[1].id)
        assertIntroWasTheOnlySkip(held)
        await assertBoundaryKStaysTaken(held)
        try await assertPreparedBreakNames(shuffled[2].id, on: held)
        XCTAssertEqual(held.stopCount(), 0)
    }

    /// The held feed lists the playing song later than index k. It is lined up at k
    /// and the songs after it in that feed follow. Boundary k stays empty.
    @MainActor
    func testHeldReorderAlignsWhenThePlayingSongIsNotAtTheSameIndex() async throws {
        var feed = djTracks(8)
        let playing = feed.remove(at: 0)
        feed.insert(playing, at: 3)
        XCTAssertNotEqual(feed[0].id, "t0")
        XCTAssertEqual(feed[3].id, "t0")
        let held = try await introHandOutDuringReorder(feed)
        // Played prefix is empty at k = 0, then t0, then the feed after t0: t4 t5 t6 t7.
        XCTAssertEqual(held.session.testQueueTrackIDs, ["t0", "t4", "t5", "t6", "t7"])
        XCTAssertEqual(held.session.testQueueTrackIDs.dropFirst().first, "t4",
                       "the new order applies from k + 1")
        assertIntroWasTheOnlySkip(held)
        await assertBoundaryKStaysTaken(held)
        try await assertPreparedBreakNames("t5", on: held)
        XCTAssertEqual(held.stopCount(), 0)
    }

    /// No reorder while the intro is handed out. The queue and the skipped plan stay as they were.
    @MainActor
    func testStationIntroHandOutWithNoReorderLeavesTheQueue() async throws {
        let held = try await introHandOutDuringReorder()
        XCTAssertEqual(held.session.testQueueTrackIDs, held.original)
        XCTAssertNil(held.session.testPlannedBreaks[0], "nothing is planned again when no reorder was held")
        let preparedAgain = await held.preparer.isReady(afterTrack: 0)
        XCTAssertFalse(preparedAgain)
        let again = await held.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again)
        XCTAssertEqual(held.stopCount(), 0)
    }

    private struct IntroHold {
        let session: DJBreakSession
        let preparer: DJBreakPreparer
        let handed: PreparedDJBreak
        let cue: NarrationCue
        let original: [String]
        let forgottenBefore: Int
        let stopCount: @MainActor () -> Int
    }

    /// Upcoming order after turning shuffle on, with song 0 kept in place.
    private func shuffledFromThePlayingSong(seed: UInt64) -> [DJTrack] {
        let tracks = djTracks(8)
        var transport = QueueTransport()
        let tail = transport.toggleShuffle(
            upcoming: tracks.dropFirst().map { QueueTransport.Entry(trackID: $0.id, hasSong: true) },
            seed: seed)
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        return [tracks[0]] + tail.map { byID[$0.trackID]! }
    }

    /// Boundary k already aired as the intro. Nothing is planned or prepared there.
    @MainActor
    private func assertBoundaryKStaysTaken(_ held: IntroHold) async {
        XCTAssertNil(held.session.testPlannedBreaks[0], "it is not planned again")
        let ready = await held.preparer.isReady(afterTrack: 0)
        XCTAssertFalse(ready, "nothing is prepared at the boundary the intro took")
        let again = await held.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the boundary does not hand the break out again")
    }

    /// After the song that plays next starts, the break at boundary 1 names the song after it.
    @MainActor
    private func assertPreparedBreakNames(_ songAfterTheNext: String, on held: IntroHold) async throws {
        await held.session.songStarted(index: 1, remaining: .seconds(180))
        let planned = try XCTUnwrap(held.session.testPlannedBreaks[1], "boundary 1 is planned for the new order")
        XCTAssertTrue(solely(songAfterTheNext, on: planned),
                      "the break at boundary 1 names the song after the one that plays next")
    }

    /// Song 0 is ready, its intro is staged, and each `orders` entry is reordered inside the hand-out await.
    @MainActor
    private func introHandOutDuringReorder(_ orders: [DJTrack]...) async throws -> IntroHold {
        let r = await rig()
        let stopCount = stops(on: r)
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "ready")
        let original = r.session.testQueueTrackIDs
        #if DEBUG
        let forgottenBefore = r.session.testForgottenPlannedBreaks.filter { $0 == 0 }.count
        #else
        let forgottenBefore = 0
        #endif
        let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Morning Calm",
                               estimatedSeconds: 1, maxSeconds: 8, sourceItemID: nil, source: nil, provenance: nil)
        r.session.stageStationIntro(PreparedDJBreak(afterTrack: StationIntro.afterTrack, cues: [cue], clips: [],
                                                    attributions: [cue.id: .stationName]))
        var entered = false
        r.session.testBeforeStationIntroHandOut = {
            entered = true
            r.session.testBeforeStationIntroHandOut = nil
            for order in orders {
                await r.session.queueReordered(order)
            }
        }

        let handedBreak = await r.session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        let handed = try XCTUnwrap(handedBreak, "the intro is handed out")
        XCTAssertTrue(entered, "the hand-out await ran")
        return IntroHold(session: r.session, preparer: r.preparer, handed: handed, cue: cue,
                         original: original, forgottenBefore: forgottenBefore, stopCount: stopCount)
    }

    @MainActor
    private func assertIntroWasTheOnlySkip(_ held: IntroHold) {
        let introSkips = held.session.testReportedSkips.filter { $0 == (0, .stationIntro) }
        XCTAssertEqual(introSkips.count, 1, "the planned break is skipped once, as the station intro")
        XCTAssertEqual(held.session.testReportedSkips.count, 1, "that is the only skip reported")
        #if DEBUG
        let forgotten = held.session.testForgottenPlannedBreaks.filter { $0 == 0 }.count - held.forgottenBefore
        XCTAssertEqual(forgotten, 1, "the break the intro replaced is forgotten once")
        #endif
        XCTAssertNil(held.session.testPlannedBreaks[0], "it is not planned again")
    }
}

/// Main-actor counter the stop hook can touch. A class so the hook and the test share it.
private final class Count: @unchecked Sendable {
    var value = 0
}

/// Suspends inside `naturalBoundary`'s purge await so a reorder can run after
/// the break is taken and before it is marked on air.
private final class HoldingPurger: NarrationPurging, @unchecked Sendable {
    var hold: (@MainActor () async -> Void)?
    func purge(sourceItemIDs: Set<UUID>) async {
        let hook = hold
        await hook?()
    }
}
