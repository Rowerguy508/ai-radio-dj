import XCTest
@testable import AeroDJCore

// #217 (-Echo): the race the issue describes, end to end through the real starter, feed and station
// model, with a REAL built-in recipe. The user taps a created station, the build is still in
// flight (or authorization / apply is), the user picks a built-in station, and the created
// station then finishes late. It must never start, replace the built-in's queue, append to it, or
// leave its configuration active. Control: a created station nobody abandoned still starts.
//
// Existing #217 tests (`CreatedStationSupersession217Tests`) stub the built-in tap as an
// unavailable row that applies and plays nothing. These tests make the built-in tap a real one
// that applies its own recipe and starts playing, which is the case the issue is about.

/// Songs are "<seed>-<tier>-<n>". Seeds whose catalog id starts with "created-" wait for `open()`.
private actor GatedCatalog: StationSeedCatalog {
    private var gates: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    var waiting: Bool { !gates.isEmpty }
    func open() {
        isOpen = true
        let held = gates
        gates = []
        held.forEach { $0.resume() }
    }
    private func songs(_ seed: StationSeed, _ tier: String, _ limit: Int) async -> [StationCandidate] {
        if seed.catalogID.hasPrefix("created-"), !isOpen {
            await withCheckedContinuation { gates.append($0) }
        }
        return (0..<min(limit, 8)).map { n in
            StationCandidate(track: TrackInfo(id: "\(seed.catalogID)-\(tier)-\(n)", title: "Title \(n)",
                                              artistName: "\(seed.catalogID)-artist-\(tier)-\(n % 3)"))
        }
    }
    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { await songs(seed, "core", limit) }
    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { await songs(seed, "related", limit) }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { await songs(seed, "broad", limit) }
}

@MainActor
private final class Player217 {
    var starts: [[String]] = []
    var queue: [String] = []
    var appended: [[String]] = []
    var epoch = 0
    var station: StationQueueKey?
    var nothingQueued: Bool { queue.isEmpty }
    func play(_ items: [String], station key: StationQueueKey?) {
        epoch += 1
        starts.append(items)
        queue = items
        station = key
    }
    func append(_ songs: [String]) { queue += songs; appended.append(songs) }
}

@MainActor
private final class Intro217: StationIntroHook {
    var begins: [String] = []
    func beginStationIntro(_ facts: StationIntroFacts) { begins.append(facts.id) }
    func takeStationIntroAtSongStart(id: String) async -> PreparedDJBreak? { nil }
}

/// A one-shot async gate for holding authorize or apply open.
@MainActor
private final class Gate217 {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var isWaiting = false
    func wait() async {
        isWaiting = true
        await withCheckedContinuation { waiter = $0 }
        isWaiting = false
    }
    func open() { let w = waiter; waiter = nil; w?.resume() }
}

@MainActor
final class AbandonedCreatedStation217Tests: XCTestCase {
    private let created = StationRecipe(
        id: UUID(), name: "My Created",
        configuration: StationConfiguration(seeds: [StationSeed(kind: .artist, catalogID: "created-1", name: "Created One")]))
    private let builtIn = BuiltInStations.morningCalm

    private struct Rig {
        let model: StationConfigurationModel
        let feed: StationQueueFeed<String>
        let player: Player217
        let intro: Intro217
        let starter: CreatedStationStarter<String>
        let catalog: GatedCatalog
        var aired = 0
    }

    private func rig() async -> Rig {
        let model = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: .default))),
            consent: StaticIntegrationConsent([:]))
        await model.load()
        let catalog = GatedCatalog()
        let feed = StationQueueFeed<String>(
            resolver: CatalogStationSeedResolver(catalog: catalog), materialize: { picks in picks.map(\.id) },
            options: .init(limit: 5, seedSource: .perDay), day: { 1 })
        feed.follow(model)
        let starter = CreatedStationStarter<String>(
            feed: feed, readyTimeout: .seconds(5), pollInterval: .milliseconds(1),
            fillTimeout: .seconds(5), introDelay: .milliseconds(1))
        let intro = Intro217()
        starter.intro = intro
        starter.airIntro = { _ in }
        return Rig(model: model, feed: feed, player: Player217(), intro: intro, starter: starter, catalog: catalog)
    }

    /// One row tap, wired like `StationQueuePlayer.openStation`: authorize, apply, start, append.
    private func tap(_ r: Rig, _ recipe: StationRecipe, name: String,
                     authorize: @escaping @MainActor () async -> Void = {},
                     applyGate: Gate217? = nil, applies: Counter217? = nil) async -> CreatedStationOpenOutcome {
        let model = r.model, player = r.player
        return await r.starter.open(
            .userTap, recipeID: recipe.id,
            introFacts: StationIntroFacts(id: recipe.id.uuidString, name: name, seeds: recipe.configuration.seeds),
            authorize: authorize,
            apply: {
                applies?.n += 1
                await model.applyRecipe(recipe)
                if let applyGate { await applyGate.wait() }
                return true
            },
            active: { model.active },
            nothingQueued: { player.nothingQueued },
            playingStation: { player.station },
            switchNow: { await model.applyPendingForStationSwitch() },
            queueEpoch: { player.epoch },
            transport: { .playing },
            start: { player.play($0, station: StationQueueKey(model.active)) },
            append: { first, songs in
                guard player.queue.first == first else { return false }
                player.append(songs)
                return true
            })
    }

    private func builtInRecipe() throws -> StationRecipe {
        try XCTUnwrap(StationStartFacts.builtInRecipe(for: builtIn.id))
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 40_000_000) }

    private func until(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("condition never became true")
    }

    private func assertOnlyTheBuiltInPlays(_ r: Rig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.player.starts.count, 1, "exactly one start: the built-in's", file: file, line: line)
        XCTAssertFalse(r.player.queue.contains { $0.hasPrefix("created-") },
                       "no created-station song in the queue", file: file, line: line)
        XCTAssertTrue(r.player.queue.allSatisfy { id in builtIn.configuration.seeds.contains { id.hasPrefix($0.catalogID) } },
                      "every queued song is a built-in seed song", file: file, line: line)
        XCTAssertEqual(r.model.active.seeds, builtIn.configuration.seeds, "the built-in is the active station",
                       file: file, line: line)
        XCTAssertEqual(r.player.station, StationQueueKey(builtIn.configuration), file: file, line: line)
    }

    // MARK: the race

    /// Created tap waits for its build, a real built-in is picked and starts, the created build
    /// then completes late: nothing from it starts, appends or takes over.
    func testCreatedBuildCompletingLateNeverStartsOrReplacesTheBuiltIn() async throws {
        let r = await rig()
        let createdTap = Task { await self.tap(r, self.created, name: "My Created") }
        try await until { await r.catalog.waiting }

        let builtInOutcome = await tap(r, try builtInRecipe(), name: builtIn.name)
        guard case .started = builtInOutcome else { return XCTFail("the built-in starts: \(builtInOutcome)") }

        await r.catalog.open()                                   // the abandoned build finishes now
        let createdOutcome = await createdTap.value
        try await settle()

        XCTAssertEqual(createdOutcome, .notStarted(.superseded))
        assertOnlyTheBuiltInPlays(r)
        XCTAssertEqual(r.player.appended.flatMap { $0 }.filter { $0.hasPrefix("created-") }, [])
        XCTAssertNotEqual(r.feed.stagedKey, StationQueueKey(created.configuration),
                          "the late build must not sit staged to replace the built-in at a boundary")
        XCTAssertNil(r.starter.currentRecipeID.flatMap { $0 == created.id ? $0 : nil }, "the created station is not current")
        XCTAssertFalse(r.intro.begins.contains(created.id.uuidString), "no created-station intro")
    }

    /// The created tap is still inside authorize() when the built-in is picked and starts.
    func testBuiltInPickedWhileCreatedTapIsAuthorizingStaysTheOnlyStation() async throws {
        let r = await rig()
        let authGate = Gate217()
        let applies = Counter217()
        let createdTap = Task { await self.tap(r, self.created, name: "My Created",
                                               authorize: { await authGate.wait() }, applies: applies) }
        try await until { authGate.isWaiting }

        let builtInOutcome = await tap(r, try builtInRecipe(), name: builtIn.name)
        guard case .started = builtInOutcome else { return XCTFail("the built-in starts: \(builtInOutcome)") }
        authGate.open()                                          // authorization comes back late
        let createdOutcome = await createdTap.value
        await r.catalog.open()
        try await settle()

        XCTAssertEqual(createdOutcome, .notStarted(.superseded))
        XCTAssertEqual(applies.n, 0, "the abandoned tap never applies its recipe")
        assertOnlyTheBuiltInPlays(r)
    }

    /// The created tap is inside apply() (its recipe is applied, pending) when the built-in is
    /// picked and starts, then the created apply returns late.
    func testBuiltInPickedWhileCreatedTapIsApplyingStaysTheOnlyStation() async throws {
        let r = await rig()
        let applyGate = Gate217()
        let createdTap = Task { await self.tap(r, self.created, name: "My Created", applyGate: applyGate) }
        try await until { applyGate.isWaiting }

        let builtInOutcome = await tap(r, try builtInRecipe(), name: builtIn.name)
        guard case .started = builtInOutcome else { return XCTFail("the built-in starts: \(builtInOutcome)") }
        applyGate.open()
        let createdOutcome = await createdTap.value
        await r.catalog.open()
        try await settle()

        XCTAssertEqual(createdOutcome, .notStarted(.superseded))
        assertOnlyTheBuiltInPlays(r)
        XCTAssertNotEqual(r.starter.currentRecipeID, created.id)
        XCTAssertFalse(r.intro.begins.contains(created.id.uuidString))
    }

    /// The listener abandons the created station for the built-in, then comes back to the created
    /// one with a new tap: only that new tap may start it.
    func testAfterAbandoningOnlyANewCreatedTapStartsIt() async throws {
        let r = await rig()
        let createdTap = Task { await self.tap(r, self.created, name: "My Created") }
        try await until { await r.catalog.waiting }
        _ = await tap(r, try builtInRecipe(), name: builtIn.name)
        await r.catalog.open()
        let abandoned = await createdTap.value
        XCTAssertEqual(abandoned, .notStarted(.superseded))
        try await settle()
        XCTAssertEqual(r.player.starts.count, 1)

        let again = await tap(r, created, name: "My Created")    // a fresh, deliberate tap
        guard case .started = again else { return XCTFail("a new tap starts the created station: \(again)") }
        XCTAssertEqual(r.player.starts.count, 2)
        XCTAssertTrue(r.player.queue.allSatisfy { $0.hasPrefix("created-") })
        XCTAssertEqual(r.model.active.seeds, created.configuration.seeds)
    }

    // MARK: control

    /// Nobody abandoned it: a created station whose build is slow still starts, once, with its own songs.
    func testControlACreatedStationNobodyAbandonedStillStarts() async throws {
        let r = await rig()
        let createdTap = Task { await self.tap(r, self.created, name: "My Created") }
        try await until { await r.catalog.waiting }
        await r.catalog.open()
        let outcome = await createdTap.value
        guard case .started = outcome else { return XCTFail("the created station starts: \(outcome)") }
        try await settle()

        XCTAssertEqual(r.player.starts.count, 1)
        XCTAssertTrue(r.player.queue.allSatisfy { $0.hasPrefix("created-") })
        XCTAssertEqual(r.model.active.seeds, created.configuration.seeds)
        XCTAssertEqual(r.starter.currentRecipeID, created.id)
    }
}

@MainActor
private final class Counter217 { var n = 0 }
