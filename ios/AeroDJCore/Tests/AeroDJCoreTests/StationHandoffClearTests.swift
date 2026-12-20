import XCTest
@testable import AeroDJCore

/// Reach `.only`, one song id per index, so two stations share a catalog shape and a fixed seed.
private struct HandoffCatalog: StationSeedCatalog {
    let count: Int
    func coreSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] {
        (0..<min(count, limit)).map { index in
            StationCandidate(track: TrackInfo(id: "s\(index)", title: "Title \(index)", artistName: "artist-\(index)"))
        }
    }
    func relatedSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
    func broadSongs(for seed: StationSeed, limit: Int) async throws -> [StationCandidate] { [] }
}

/// The feed reads played songs through a closure. A class so the test can update the set
/// without mutating a value the closure captured.
private final class PlayedSongs: @unchecked Sendable {
    var ids: Set<String> = []
}

/// #418 follow-up: moving playback to a different station clears the played-this-session list.
/// The list stays when the same station continues. In memory only.
final class StationHandoffClearTests: XCTestCase {
    private func station(_ id: String) -> StationConfiguration {
        var configuration = StationConfiguration.default
        configuration.seeds = [StationSeed(kind: .artist, catalogID: id, name: id)]
        configuration.reach = .only
        configuration.discovery = 0
        return configuration.validated()
    }

    @MainActor
    private func makeFeed(_ played: PlayedSongs) -> StationQueueFeed<String> {
        StationQueueFeed(
            resolver: CatalogStationSeedResolver(catalog: HandoffCatalog(count: 8)),
            materialize: { picks in picks.map(\.id) },
            options: .init(limit: 2, artistGap: 0, seedSource: .fixed(11)),
            day: { 7 },
            recentlyPlayed: { played.ids })
    }

    /// Station A is playing and one of its songs is on the session list, so the next build leaves
    /// that song out. The pending hand-off is still station A.
    @MainActor
    private func songHeldOut(of feed: StationQueueFeed<String>, _ station: StationConfiguration,
                             played: PlayedSongs) async -> String {
        played.ids = []
        await feed.prepare(station)
        feed.queueStarted(for: station, songCount: 12)
        let open = feed.takeForIdleStart(active: station) ?? []
        let song = try! XCTUnwrap(open.first, "the first build has a song")
        played.ids = [song]
        await feed.prepare(station)
        let excluded = feed.takeForIdleStart(active: station) ?? []
        XCTAssertFalse(excluded.contains(song), "the song just played is out of the next build: \(excluded)")
        return song
    }

    /// A fast start onto station B, once the start succeeds, drops station A's played songs.
    /// Finishing a hand-off that stays on A does not.
    @MainActor
    func testFastStartOntoAnotherStationClearsPlayedSongs() async throws {
        let played = PlayedSongs()
        let home = station("home")
        let other = station("other")
        let feed = makeFeed(played)
        let song = await songHeldOut(of: feed, home, played: played)

        feed.handOffFinished(.started)
        played.ids = []
        await feed.prepare(home)
        let kept = feed.takeForIdleStart(active: home) ?? []
        XCTAssertFalse(kept.contains(song), "the same station continuing still excludes \(song), got \(kept)")

        XCTAssertTrue(feed.fastStartBegan(with: "b-opener", active: other))
        feed.handOffFinished(.started)
        played.ids = []
        await feed.prepare(home)
        let again = feed.takeForIdleStart(active: home) ?? []
        XCTAssertTrue(again.contains(song),
                      "after a fast start onto another station, \(song) is no longer excluded: \(again)")
    }

    /// A staged boundary hand-off onto station B, once the start succeeds, drops station A's list.
    @MainActor
    func testStagedHandOffOntoAnotherStationClearsPlayedSongs() async throws {
        let played = PlayedSongs()
        let home = station("home")
        let other = station("other")
        let feed = makeFeed(played)
        let song = await songHeldOut(of: feed, home, played: played)

        await feed.prepare(other)
        let handed = feed.takeForBoundary(active: other, playbackMayStart: true)
        XCTAssertFalse(handed?.isEmpty ?? true, "station B's staged queue is handed off")
        feed.handOffFinished(.started)
        played.ids = []
        await feed.prepare(home)
        let again = feed.takeForIdleStart(active: home) ?? []
        XCTAssertTrue(again.contains(song),
                      "after a staged hand-off onto another station, \(song) is no longer excluded: \(again)")
    }
}
