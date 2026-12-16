import XCTest
@testable import AeroDJCore

// #442 option A+ (-Nova): a built-in song seed whose catalog id is missing in the storefront gets
// one catalog search by artist + title (exact, case- and diacritic-insensitive artist, matching
// title); fewer than 3 resolved seeds add the station's genre seeds. All names here are fictional
// except the built-ins' own catalog ids, which the fake keys on.

private struct FakeError: Error {}

private actor FallbackCatalog: StationSeedCatalog {
    /// Catalog ids that resolve (a song seed's core lookup returns that song).
    let resolvable: Set<String>
    /// Results per "artist|title" search, in catalog order.
    let results: [String: [StationCandidate]]
    /// Genre ids whose chart returns songs. Others throw.
    let genres: Set<String>
    private(set) var searches: [String] = []
    private(set) var coreLookups: [String] = []
    private(set) var relatedLookups: [String] = []

    init(resolvable: Set<String> = [], results: [String: [StationCandidate]] = [:], genres: Set<String> = []) {
        self.resolvable = resolvable
        self.results = results
        self.genres = genres
    }

    private func songs(_ seed: StationSeed, _ tier: String, _ n: Int) throws -> [StationCandidate] {
        switch seed.kind {
        case .genre:
            guard genres.contains(seed.catalogID) else { throw FakeError() }
        default:
            guard resolvable.contains(seed.catalogID) else { throw FakeError() }
        }
        return (0..<n).map { i in
            StationCandidate(track: TrackInfo(id: "\(seed.catalogID)-\(tier)-\(i)", title: "\(seed.catalogID) \(tier) \(i)",
                                              artistName: "\(seed.catalogID)-artist"))
        }
    }

    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] {
        coreLookups.append(seed.catalogID)
        return try songs(seed, "core", seed.kind == .song ? 1 : 3)
    }
    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] {
        relatedLookups.append(seed.catalogID)
        return try songs(seed, "related", 3)
    }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { try songs(seed, "broad", 3) }
    func searchSongs(title: String, artist: String, limit: Int) async throws -> [StationCandidate] {
        searches.append("\(artist)|\(title)")
        return results["\(artist)|\(title)"] ?? []
    }
}

private func hit(_ id: String, _ title: String, _ artist: String) -> StationCandidate {
    StationCandidate(track: TrackInfo(id: id, title: title, artistName: artist), artistID: "a-\(id)")
}

private func song(_ id: String, _ title: String) -> StationSeed {
    StationSeed(kind: .song, catalogID: id, name: title, source: .catalog)
}

/// Two fictional seeds plus a third, with a genre floor of one fictional genre.
private let fictional = StationSeedFallbacks(
    artists: ["101": "Neon Harbor", "102": "Café Lumière", "103": "Paper Satellites"],
    genreFloors: [.init(seedIDs: ["101", "102", "103"],
                        genres: [StationSeed(kind: .genre, catalogID: "900", name: "Fictional Genre", source: .catalog)])])
private let fictionalSeeds = [song("101", "Lantern Static"), song("102", "Porchlight Tea"), song("103", "Slow Kettle Morning")]

final class BuiltInSeedFallbackTests: XCTestCase {
    private func resolver(_ c: FallbackCatalog, _ f: StationSeedFallbacks = fictional) -> CatalogStationSeedResolver {
        CatalogStationSeedResolver(catalog: c, fallbacks: f)
    }

    func testAnIDThatResolvesNeverSearches() async {
        let c = FallbackCatalog(resolvable: ["101", "102", "103"])
        let pool = await resolver(c).resolve(seeds: fictionalSeeds, reach: .related)
        XCTAssertEqual(pool.songs(.seed).map(\.id), ["101-core-0", "102-core-0", "103-core-0"])
        XCTAssertEqual(pool.failedLookups, 0)
        let searches = await c.searches
        XCTAssertEqual(searches, [])
        XCTAssertFalse(pool.songs(.seed).contains { $0.id.hasPrefix("900") }, "3 resolved: no genre floor")
    }

    func testAMissingIDFindsAnExactCaseAndDiacriticInsensitiveMatch() async {
        // The seed says "Café Lumière"; the catalog spells it "CAFE LUMIERE" under a new id.
        let c = FallbackCatalog(resolvable: ["101", "103", "555"],
                                results: ["Café Lumière|Porchlight Tea": [hit("555", "Porchlight Tea (Single Version)", "CAFE LUMIERE")]])
        let pool = await resolver(c).resolve(seeds: fictionalSeeds, reach: .related)
        XCTAssertEqual(pool.songs(.seed).map(\.id), ["101-core-0", "555", "103-core-0"])
        XCTAssertEqual(pool.failedLookups, 0, "a found seed is not a failed lookup")
        let related = await c.relatedLookups
        XCTAssertEqual(related, ["101", "555", "103"], "related reach uses the found id, not the missing one")
    }

    func testAMissingIDRejectsTheWrongArtistAndTheWrongTitle() async {
        let c = FallbackCatalog(resolvable: ["101", "103", "556", "557"], results: [
            "Café Lumière|Porchlight Tea": [hit("556", "Porchlight Tea", "Café Lumière Tribute Band"),
                                            hit("557", "Porchlight Tea Remix Medley", "Café Lumière")],
        ])
        // No genre floor here, so the one rejected seed is the only failed lookup.
        let pool = await resolver(c, StationSeedFallbacks(artists: fictional.artists)).resolve(seeds: fictionalSeeds, reach: .only)
        XCTAssertFalse(pool.songs(.seed).contains { ["556", "557"].contains($0.id) })
        XCTAssertEqual(pool.songs(.seed).map(\.id), ["101-core-0", "103-core-0"])
        XCTAssertEqual(pool.failedLookups, 1)
        let searches = await c.searches
        XCTAssertEqual(searches, ["Café Lumière|Porchlight Tea"])
    }

    func testFewerThanThreeResolvedAddsTheStationGenreSeeds() async {
        let c = FallbackCatalog(resolvable: ["101", "102"], genres: ["900"])
        let pool = await resolver(c).resolve(seeds: fictionalSeeds, reach: .related)
        XCTAssertTrue(pool.songs(.seed).contains { $0.id == "900-core-0" }, "genre chart songs join the seed tier")
        XCTAssertTrue(pool.songs(.related).contains { $0.id.hasPrefix("900-related") })
    }

    func testAFoundSeedStillCountsTowardTheStationGenreFloor() async {
        // 101 resolves, 102 is found under a new id, 103 is missing: 2 resolved, so the floor joins
        // even though the build's ids no longer match the station's own.
        let c = FallbackCatalog(resolvable: ["101", "555"],
                                results: ["Café Lumière|Porchlight Tea": [hit("555", "Porchlight Tea", "Café Lumière")]],
                                genres: ["900"])
        let pool = await resolver(c).resolve(seeds: fictionalSeeds, reach: .only)
        XCTAssertEqual(pool.songs(.seed).map(\.id).filter { !$0.hasPrefix("900") }, ["101-core-0", "555"])
        XCTAssertTrue(pool.songs(.seed).contains { $0.id == "900-core-0" })
    }

    func testTheBuiltInStationsUseTheirOwnGenreFloors() async {
        let morning = BuiltInStations.morningCalm.configuration.seeds
        let late = BuiltInStations.lateNight.configuration.seeds
        let c = FallbackCatalog(genres: ["10", "15", "11", "1057"])
        let m = await CatalogStationSeedResolver(catalog: c).resolve(seeds: morning, reach: .related)
        XCTAssertEqual(Set(m.songs(.seed).map { String($0.id.prefix { $0 != "-" }) }), ["10", "15"])
        let l = await CatalogStationSeedResolver(catalog: c).resolve(seeds: late, reach: .related)
        XCTAssertEqual(Set(l.songs(.seed).map { String($0.id.prefix { $0 != "-" }) }), ["11", "1057"])
    }

    @MainActor func testEverythingFailingStillGivesTheExistingCannotStartState() async {
        let c = FallbackCatalog()
        let pool = await CatalogStationSeedResolver(catalog: c).resolve(seeds: BuiltInStations.lateNight.configuration.seeds,
                                                                       reach: .related)
        XCTAssertTrue(pool.isEmpty)
        let feed = StationQueueFeed<String>(resolver: CatalogStationSeedResolver(catalog: FallbackCatalog()),
                                            materialize: { $0.map(\.id) }, log: { _ in })
        let outcome = await feed.prepare(BuiltInStations.lateNight.configuration)
        XCTAssertEqual(outcome, .skipped(.emptyPool))
    }

    func testOnlyOneSearchPerSeedPerBuild() async {
        let c = FallbackCatalog()
        _ = await CatalogStationSeedResolver(catalog: c).resolve(seeds: BuiltInStations.morningCalm.configuration.seeds,
                                                                reach: .broad)
        let searches = await c.searches
        XCTAssertEqual(searches.count, BuiltInStations.morningCalm.configuration.seeds.count)
        XCTAssertEqual(Set(searches).count, searches.count, "no seed searched twice across the three tiers")
    }

    func testSeedsWithoutAKnownArtistAndLibrarySeedsNeverSearch() async {
        let c = FallbackCatalog()
        let lib = StationSeed(kind: .song, catalogID: "101", name: "Lantern Static", source: .library)
        _ = await resolver(c).resolve(seeds: [song("999", "Unknown Song"), lib], reach: .only)
        let searches = await c.searches
        XCTAssertEqual(searches, [])
    }

    func testEveryBuiltInSeedCarriesItsArtist() {
        for station in BuiltInStations.all {
            for seed in station.configuration.seeds {
                let artist = StationSeedFallbacks.builtIn.artist(for: seed)
                XCTAssertNotNil(artist, "\(station.name) seed \(seed.catalogID)")
                XCTAssertFalse(artist?.isEmpty ?? true)
            }
        }
    }

    func testTitleAndArtistMatchingRules() {
        let m = StationSeedFallbacks.isMatch
        XCTAssertTrue(m(hit("1", "Lantern Static", "NÉON HARBOR"), "Lantern Static", "Neon Harbor"))
        XCTAssertTrue(m(hit("1", "lantern static (Remastered)", "Neon Harbor"), "Lantern Static", "Neon Harbor"))
        XCTAssertTrue(m(hit("1", "Lantern Static - Single Version", "Neon Harbor"), "Lantern Static", "Neon Harbor"))
        XCTAssertFalse(m(hit("1", "Lantern Static", "Neon Harbor & Friends"), "Lantern Static", "Neon Harbor"))
        XCTAssertFalse(m(hit("1", "Lantern Statics", "Neon Harbor"), "Lantern Static", "Neon Harbor"))
        XCTAssertFalse(m(hit("1", "Other Song", "Neon Harbor"), "Lantern Static", "Neon Harbor"))
    }
}
