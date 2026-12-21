import XCTest
@testable import AeroDJCore

/// One seed, reach `.only`: `count` songs, `artistGroups` artists (0 means one artist per song).
private struct SessionCatalog: StationSeedCatalog {
    let count: Int
    let artistGroups: Int

    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] {
        (0..<min(count, limit)).map { index in
            let artist = artistGroups > 0 ? "artist-\(index % artistGroups)" : "artist-\(index)"
            return StationCandidate(track: TrackInfo(id: "s\(index)", title: "Title \(index)", artistName: artist))
        }
    }

    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
}

/// #418: songs played earlier this station session stay out of later builds, not only the
/// songs still in the current queue. The record is in memory for the session and cleared
/// when that session ends.
final class StationSessionExclusionTests: XCTestCase {
    private func station(discovery: Double = 0) -> StationConfiguration {
        var configuration = StationConfiguration.default
        configuration.seeds = [StationSeed(kind: .artist, catalogID: "seed", name: "Seed")]
        configuration.reach = .only
        configuration.discovery = discovery
        return configuration.validated()
    }

    private func otherStation() -> StationConfiguration {
        var configuration = station()
        configuration.seeds = [StationSeed(kind: .artist, catalogID: "other", name: "Other")]
        return configuration.validated()
    }

    @MainActor
    private func makeFeed(count: Int, limit: Int, artists: Int = 0, gap: Int = 0,
                          seed: StationShuffleSeedSource,
                          played: @escaping @MainActor () -> Set<String>) -> StationQueueFeed<String> {
        StationQueueFeed<String>(
            resolver: CatalogStationSeedResolver(catalog: SessionCatalog(count: count, artistGroups: artists)),
            materialize: { picks in picks.map(\.id) },
            options: .init(limit: limit, artistGap: gap, seedSource: seed),
            day: { 7 },
            recentlyPlayed: played)
    }

    /// Hands out the staged queue. `prepare` will not build again while a queue is still staged.
    @MainActor
    private func take(_ feed: StationQueueFeed<String>, _ configuration: StationConfiguration) -> [String] {
        feed.takeForIdleStart(active: configuration) ?? []
    }

    /// No song from an earlier refill is built again while the pool still has songs that
    /// have not played. The current queue is the only thing `recentlyPlayed` can see.
    @MainActor
    func testNoSongRepeatsWithinTheSessionWhileThePoolAllows() async {
        var played: Set<String> = []
        let configuration = station()
        let feed = makeFeed(count: 12, limit: 4, seed: .fixed(1), played: { played })
        await feed.prepare(configuration)
        feed.queueStarted(for: configuration, songCount: 12)
        var built: [[String]] = []
        for _ in 0..<3 {
            let queue = take(feed, configuration)
            XCTAssertEqual(queue.count, 4, "the pool can still fill a queue of 4")
            built.append(queue)
            played = Set(queue)
            await feed.prepare(configuration)
        }
        let playedSongs = built.flatMap { $0 }
        XCTAssertEqual(Set(playedSongs).count, playedSongs.count,
                       "a song played in an earlier refill is built again: \(playedSongs)")
    }

    /// The pool is smaller than the request. The build still fills, and the songs let back
    /// in are the ones played longest ago. The newest stay out.
    @MainActor
    func testADryPoolRelaxesTheOldestPlayedSongsFirst() async {
        var played: Set<String> = []
        let configuration = station()
        let feed = makeFeed(count: 4, limit: 3, seed: .fixed(1), played: { played })
        await feed.prepare(configuration)
        feed.queueStarted(for: configuration, songCount: 12)
        _ = take(feed, configuration)
        for id in ["s0", "s1", "s2", "s3"] {
            played = [id]
            await feed.prepare(configuration)
            _ = take(feed, configuration)
        }
        played = []
        await feed.prepare(configuration)
        let queue = take(feed, configuration)
        XCTAssertEqual(queue.count, 3, "a small station still fills")
        XCTAssertTrue(queue.contains("s0"), "the oldest played song is let back first, got \(queue)")
        XCTAssertFalse(queue.contains("s3"), "the newest played song stays out while older ones can fill, got \(queue)")
    }

    /// Two feeds with the same stream and the same played songs build the same queues.
    @MainActor
    func testTheSameSeedReplaysTheSameRun() async {
        let configuration = station()
        func run() async -> [[String]] {
            var played: Set<String> = []
            let feed = makeFeed(count: 12, limit: 4, seed: .stream(42), played: { played })
            var built: [[String]] = []
            await feed.prepare(configuration)
            feed.queueStarted(for: configuration, songCount: 12)
            for _ in 0..<3 {
                let queue = take(feed, configuration)
                built.append(queue)
                played = Set(queue)
                await feed.prepare(configuration)
            }
            return built
        }
        let first = await run()
        let second = await run()
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first.flatMap { $0 }).count, first.flatMap { $0 }.count)
    }

    /// The song already introduced as up next stays the first song of the refill.
    @MainActor
    func testTheUpNextSongDoesNotMoveOnARefill() async throws {
        var played: Set<String> = []
        let configuration = station()
        let feed = makeFeed(count: 12, limit: 4, seed: .fixed(3), played: { played })
        await feed.prepare(configuration)
        feed.queueStarted(for: configuration, songCount: 12)
        let queue = take(feed, configuration)
        let upNext = try XCTUnwrap(queue.last)
        played = Set(queue.dropLast())
        await feed.prepare(configuration)
        let refill = try XCTUnwrap(feed.takeForRefill(lastSong: upNext, queue: queue, active: configuration,
                                                      playbackMayStart: true, sameSong: { $0 == $1 }))
        XCTAssertEqual(refill.first, upNext, "the song already queued next stays first, got \(refill)")
        XCTAssertEqual(refill.dropFirst().filter { $0 == upNext }.count, 0)
    }

    /// Artist spacing still holds on a build that also remembers played songs.
    @MainActor
    func testArtistSpacingHoldsAcrossASessionRefill() async {
        var played: Set<String> = []
        let configuration = station(discovery: 0.5)
        let feed = makeFeed(count: 12, limit: 6, artists: 3, gap: 2, seed: .fixed(5), played: { played })
        await feed.prepare(configuration)
        feed.queueStarted(for: configuration, songCount: 12)
        let first = take(feed, configuration)
        played = Set(first)
        await feed.prepare(configuration)
        let second = take(feed, configuration)
        for queue in [first, second] {
            let artists = queue.map { id -> String in
                let index = Int(id.dropFirst()) ?? 0
                return "artist-\(index % 3)"
            }
            for index in artists.indices where index >= 2 {
                XCTAssertNotEqual(artists[index], artists[index - 1])
                XCTAssertNotEqual(artists[index], artists[index - 2],
                                  "artist gap 2 failed in \(queue)")
            }
        }
    }

    /// Switching stations, stopping into a queue with no station, or finishing the queue
    /// drops the played-song record. The next session of this station may play them again.
    @MainActor
    func testEndingTheSessionClearsPlayedSongs() async throws {
        var played: Set<String> = []
        let configuration = station()
        let feed = makeFeed(count: 8, limit: 2, seed: .fixed(9), played: { played })
        await feed.prepare(configuration)
        feed.queueStarted(for: configuration, songCount: 12)
        let first = take(feed, configuration)
        played = Set(first)
        await feed.prepare(configuration)
        _ = take(feed, configuration)
        // Those songs have fallen off the current queue. The session should still keep them out.
        played = []
        await feed.prepare(configuration)
        let held = take(feed, configuration)
        XCTAssertTrue(Set(first).isDisjoint(with: held),
                      "played songs stay out after they leave the current queue, got \(held)")

        feed.queueStarted(for: otherStation(), songCount: 12)
        feed.queueStarted(for: configuration, songCount: 12)
        await feed.prepare(configuration)
        let afterSwitch = take(feed, configuration)
        XCTAssertEqual(afterSwitch, first,
                       "a new station session does not keep the previous session's songs out")

        played = Set(afterSwitch)
        await feed.prepare(configuration)
        _ = take(feed, configuration)
        played = []
        // The queue has finished: nothing follows the song that just ended.
        XCTAssertNil(feed.queueForNextSong(after: 0, in: ["only"], active: configuration,
                                           playbackMayStart: true, sameSong: { $0 == $1 }))
        await feed.prepare(configuration)
        let afterFinish = take(feed, configuration)
        XCTAssertEqual(afterFinish, first,
                       "a finished station does not keep its played songs out of the next session")

        played = Set(afterFinish)
        await feed.prepare(configuration)
        _ = take(feed, configuration)
        played = []
        feed.queueStarted(for: .default, songCount: 0)
        feed.queueStarted(for: configuration, songCount: 12)
        await feed.prepare(configuration)
        let afterStop = take(feed, configuration)
        XCTAssertEqual(afterStop, first,
                       "a station stop does not keep the played songs out of the next session")
    }
}
