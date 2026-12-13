import XCTest
@testable import AeroDJCore

// #454 follow-up (-Echo): after a fast start whose fill a Pause cancelled, the one-song queue ends
// and a re-tap of the same station must start it again. In the app `music.queue` is never emptied
// (MusicKitService.swift:289, :852 only assign it), so a finished station is "queued, transport
// .stopped", not idle, and `CreatedStationStarter` answered `.alreadyPlaying`.
// Seeds are injected (`.fixed`): no test reads the global random generator.

private actor FinishCatalog: StationSeedCatalog {
    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] {
        [StationCandidate(track: TrackInfo(id: seed.catalogID, title: seed.name, artistName: "\(seed.catalogID)-artist"))]
    }
    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
}

/// Holds the full build (2+ picks) until released; the one-seed first-song lookup builds a single
/// pick and never waits, so "the fast start lands before the full build" is deterministic.
private actor BuildGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// The player as the app behaves: the queue only grows or is replaced; a finished queue stays.
@MainActor
private final class FakePlayer {
    var queue: [String] = []
    var transport: TransportState = .stopped
    var ownsQueue = false
    var epoch = 0
    func start(_ songs: [String]) {
        queue = songs; ownsQueue = true; transport = .playing; epoch += 1
    }
    func append(_ first: String, _ songs: [String]) -> Bool {
        guard queue.first == first else { return false }
        let fresh = songs.filter { !queue.contains($0) }
        guard !fresh.isEmpty else { return false }
        queue += fresh
        return true
    }
}

@MainActor
final class StationFinishedQueueRestartTests: XCTestCase {
    private let recipe = UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-9A0B1C2D3E4F")!

    private var config: StationConfiguration {
        var config = StationConfiguration.default
        config.seeds = ["s1", "s2", "s3", "s4"].map { StationSeed(kind: .song, catalogID: $0, name: $0) }
        config.reach = .only
        return config.validated()
    }

    private struct Rig {
        let feed: StationQueueFeed<String>
        let starter: CreatedStationStarter<String>
        let player: FakePlayer
        let gate: BuildGate
    }

    private func rig() -> Rig {
        let gate = BuildGate()
        let feed = StationQueueFeed<String>(
            resolver: CatalogStationSeedResolver(catalog: FinishCatalog()),
            materialize: { picks in
                if picks.count >= 2 { await gate.wait() }
                return picks.map(\.id)
            },
            options: .init(limit: 12, seedSource: .fixed(7)),
            day: { 42 })
        let starter = CreatedStationStarter(feed: feed, readyTimeout: .seconds(5),
                                            pollInterval: .milliseconds(1), fillTimeout: .seconds(30),
                                            introDelay: .seconds(1), sleep: { _ in await Task.yield() })
        return Rig(feed: feed, starter: starter, player: FakePlayer(), gate: gate)
    }

    @discardableResult
    private func tap(_ r: Rig, applies: (() -> Void)? = nil,
                     authorize: @escaping @MainActor () async -> Void = {}) async -> CreatedStationOpenOutcome {
        let config = self.config
        let recipe = self.recipe
        return await r.starter.open(
            .userTap, recipeID: recipe, liveRecipeID: { recipe },
            authorize: authorize, apply: { applies?(); return true },
            active: { config },
            nothingQueued: { r.player.queue.isEmpty && r.player.transport != .playing },
            playingStation: { r.player.ownsQueue ? r.feed.playingKey : nil },
            queueEpoch: { r.player.epoch },
            transport: { r.player.transport },
            resume: { r.player.transport = .playing },
            start: { songs in r.player.start(songs); r.feed.handOffFinished(.started) },
            append: { first, songs in r.player.append(first, songs) })
    }

    private func waitUntilStaged(_ r: Rig) async {
        for _ in 0..<5_000 where r.feed.stagedKey == nil { await Task.yield() }
    }

    /// A fill cancelled outright (`cancelPending`), then the one-song queue finishes.
    /// The app's Pause button is `cancelPendingForPause()`, which keeps that fill once the
    /// first song has started. This helper is the cancelled-fill case, not that Pause path.
    private func pauseThenFinish(_ r: Rig) async {
        r.player.transport = .paused
        r.starter.cancelPending()
        await r.gate.release()
        await waitUntilStaged(r)
        r.player.transport = .stopped
    }

    func testARetapAfterTheOneSongQueueFinishedStartsTheStationAgain() async throws {
        let r = rig()
        let first = await tap(r)
        guard case .started(let songs, _) = first else { return XCTFail("\(first)") }
        XCTAssertEqual(songs, 1, "the fast start plays one song while the full build is held")
        await pauseThenFinish(r)
        XCTAssertEqual(r.player.queue.count, 1, "precondition: the pause left a one-song queue")
        XCTAssertNotNil(r.feed.stagedKey, "precondition: the full queue is built and waiting")

        let again = await tap(r)

        XCTAssertNotEqual(again, .alreadyPlaying, "a finished station is not 'already playing'")
        guard case .started = again else { return XCTFail("expected a start, got \(again)") }
        XCTAssertGreaterThan(r.player.queue.count, 1, "the station plays on instead of staying silent")
    }

    func testRetappingAPlayingOrPausedStationIsStillANoOpOrAResume() async throws {
        let r = rig()
        await r.gate.release()
        await tap(r)
        r.player.transport = .playing
        let playing = await tap(r)
        XCTAssertEqual(playing, .alreadyPlaying)
        r.player.transport = .paused
        let paused = await tap(r)
        XCTAssertEqual(paused, .resumed)
    }

    func testAPauseAfterTheFirstSongStartedStillFillsTheQueue() async throws {
        let r = rig()
        await tap(r)
        r.player.transport = .paused
        r.starter.cancelPendingForPause()
        await r.gate.release()
        for _ in 0..<5_000 where r.player.queue.count == 1 { await Task.yield() }
        XCTAssertEqual(r.player.queue.count, 4, "the fill appended the other three songs behind the first")
        XCTAssertNil(r.feed.stagedKey, "and took the staged queue")
    }

    /// #778 follow-up (staged-start asymmetry): a staged start never schedules a fill, so
    /// `cancelPendingForPause` saw `fillTask == nil` and ran `cancelPending()` while the first song
    /// was playing. That cleared `currentRecipeID`, so the re-tap applied the recipe again and lost
    /// unsaved Tune edits, which a fast start keeps.
    func testAPauseAfterAStagedStartKeepsTheStationCurrentLikeAFastStart() async throws {
        let r = rig()
        await r.gate.release()
        _ = await r.feed.prepare(config)
        await waitUntilStaged(r)
        XCTAssertNotNil(r.feed.stagedKey, "precondition: the full queue is staged before the tap")
        var applied = 0
        let first = await tap(r, applies: { applied += 1 })
        guard case .started(let songs, _) = first else { return XCTFail("\(first)") }
        XCTAssertEqual(songs, 4, "precondition: a staged start plays the full queue, no fill")
        XCTAssertEqual(applied, 1)

        r.player.transport = .paused
        r.starter.cancelPendingForPause()

        XCTAssertEqual(r.starter.currentRecipeID, recipe, "a Pause after the first song started keeps the station current")
        let again = await tap(r, applies: { applied += 1 })
        XCTAssertEqual(again, .resumed)
        XCTAssertEqual(applied, 1, "the re-tap resumes without applying the recipe again")
    }

    /// #778 follow-up (Nova note 1): Pause keeps the fill (#454), and a re-tap of the same paused
    /// station resumes. `open` cancelled the fill before its same-station checks, so the resumed
    /// station was left with one song.
    func testRetappingAPausedFastStartedStationKeepsItsFill() async throws {
        let r = rig()
        let first = await tap(r)
        guard case .started(let songs, _) = first else { return XCTFail("\(first)") }
        XCTAssertEqual(songs, 1, "precondition: a fast start while the full build is held")
        r.player.transport = .paused
        r.starter.cancelPendingForPause()

        let again = await tap(r)
        XCTAssertEqual(again, .resumed, "precondition: the same paused station resumes")

        await r.gate.release()
        for _ in 0..<5_000 where r.player.queue.count == 1 { await Task.yield() }
        XCTAssertEqual(r.player.queue.count, 4, "the fill Pause kept still appends after the re-tap")
        XCTAssertNil(r.feed.stagedKey, "and took the staged queue")
    }

    /// A station that started and whose queue is gone: nothing queued, a transport that is not
    /// `.stopped` (a Pause or a load that left it there), and the player still naming the station.
    /// `firstSongStarted` is still true from the first start.
    private func startThenEmptyTheQueue(_ r: Rig, transport: TransportState = .paused) async {
        let first = await tap(r)
        guard case .started = first else { return XCTFail("precondition: \(first)") }
        r.player.queue = []
        r.player.transport = transport
        XCTAssertEqual(r.starter.currentRecipeID, recipe, "precondition: the station is still current")
    }

    /// #781 review (Fry): `sameStationAlreadyInProgress` ignored `nothingQueued`, so a station whose
    /// queue is gone still counted as "in progress" while a re-tap waited in `authorize`.
    func testARetapOfAStationWithNothingQueuedRestartsItAndStaysCurrent() async throws {
        let r = rig()
        await startThenEmptyTheQueue(r)
        var applied = 0

        let again = await tap(r, applies: { applied += 1 })

        guard case .started = again else { return XCTFail("expected a restart, got \(again)") }
        XCTAssertFalse(r.player.queue.isEmpty, "the station plays again")
        XCTAssertEqual(r.starter.currentRecipeID, recipe, "and is the current station")
        XCTAssertEqual(applied, 0, "the recipe is not applied again, so Tune edits stay")
    }

    /// The same re-tap, with a Pause landing while its `authorize` is still gated. The re-tap is a
    /// new start (nothing was queued), not a re-tap of a station in progress, so Pause cancels it
    /// like any start that has not begun: the listener asked for silence, so nothing restarts.
    func testAPauseDuringAuthorizeCancelsTheRestartOfAStationWithNothingQueued() async throws {
        let r = rig()
        await startThenEmptyTheQueue(r)
        let authorizeGate = BuildGate()
        var inAuthorize = false
        let retap = Task { @MainActor in
            await self.tap(r, authorize: { inAuthorize = true; await authorizeGate.wait() })
        }
        for _ in 0..<5_000 where !inAuthorize { await Task.yield() }
        XCTAssertTrue(inAuthorize, "precondition: the re-tap is waiting in authorize")

        r.starter.cancelPendingForPause()
        await authorizeGate.release()
        let outcome = await retap.value

        XCTAssertEqual(outcome, .notStarted(.superseded), "Pause cancels a start that had not begun")
        XCTAssertTrue(r.player.queue.isEmpty, "nothing is started after the Pause")
        XCTAssertNil(r.starter.currentRecipeID, "and the cancelled start is no longer current")
    }

    /// Control: a station that IS in progress (a song queued, paused) keeps the #778 rule, a Pause
    /// during its re-tap's authorize leaves it current, and the re-tap resumes.
    func testAPauseDuringAuthorizeStillResumesAPausedStationWithSongsQueued() async throws {
        let r = rig()
        await r.gate.release()
        await tap(r)
        r.player.transport = .paused
        let authorizeGate = BuildGate()
        var inAuthorize = false
        let retap = Task { @MainActor in
            await self.tap(r, authorize: { inAuthorize = true; await authorizeGate.wait() })
        }
        for _ in 0..<5_000 where !inAuthorize { await Task.yield() }
        XCTAssertTrue(inAuthorize, "precondition: the re-tap is waiting in authorize")

        r.starter.cancelPendingForPause()
        await authorizeGate.release()

        let outcome = await retap.value
        XCTAssertEqual(outcome, .resumed)
        XCTAssertEqual(r.starter.currentRecipeID, recipe)
    }
}
