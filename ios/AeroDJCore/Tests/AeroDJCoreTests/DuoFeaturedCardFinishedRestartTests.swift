import Foundation
import XCTest
@testable import AeroDJCore

/// #804 (-Nova): on the open Duo, layout C's featured card button only opened the player
/// after the station finished, because the card still counted the finished station as
/// playing (`PlaybackSnapshot.station` is kept). The button now restarts a finished
/// station through the tile/row route, and every other tap keeps its route.
final class DuoFeaturedCardFinishedRestartTests: XCTestCase {
    private func track(_ n: Int) -> TrackInfo {
        TrackInfo(id: "t\(n)", title: "Song \(n)", artistName: "Artist \(n)")
    }
    private var queue: [TrackInfo] { (1...3).map(track) }
    private let station = StationRef(id: "morning-calm", name: "Morning Calm")

    private func started() -> PlaybackEngine {
        var e = PlaybackEngine()
        e.apply(.queueStarted(tracks: queue, startIndex: 0, station: station))
        e.apply(.playbackConfirmed)
        return e
    }

    /// The card's own `playing`: the featured card is the player's station.
    private func featuredIsPlaying(_ s: PlaybackSnapshot) -> Bool {
        let ids = ["other", "morning-calm"]
        let playing = DuoStationsLayout.nowPlayingIndex(stationIDs: ids, snapshotStationID: s.station?.id)
        let featured = DuoStationsLayout.featuredIndex(count: ids.count, playing: playing)
        return playing != nil && playing == featured
    }

    private func opensPlayerOnly(_ s: PlaybackSnapshot) -> Bool {
        DuoStationsLayout.featuredButtonOpensPlayerOnly(featuredIsPlaying: featuredIsPlaying(s),
                                                       queueFinished: s.queueFinished)
    }

    func testFinishedStationTapRestarts() {
        var e = started()
        e.apply(.naturalBoundary(nextIndex: 1))
        e.apply(.naturalBoundary(nextIndex: 2))
        let s = e.apply(.naturalBoundary(nextIndex: 3))
        XCTAssertTrue(s.queueFinished)
        XCTAssertTrue(featuredIsPlaying(s), "the finished station is still the card")
        XCTAssertFalse(opensPlayerOnly(s), "after a finish the button takes the tile/row route, which restarts")

        var explicit = started()
        let x = explicit.apply(.queueFinished)
        XCTAssertTrue(x.queueFinished)
        XCTAssertFalse(opensPlayerOnly(x))
    }

    func testPlayingStationTapOnlyOpensPlayer() {
        let s = started().snapshot
        XCTAssertEqual(s.transport, .playing)
        XCTAssertTrue(opensPlayerOnly(s))
    }

    func testPausedStationTapOnlyOpensPlayer() {
        var e = started()
        let s = e.apply(.userPaused)
        XCTAssertEqual(s.transport, .paused)
        XCTAssertFalse(s.queueFinished, "a paused station is not finished")
        XCTAssertTrue(opensPlayerOnly(s))
    }

    func testLookAlikeStoppedStatesKeepOpeningThePlayer() {
        // An empty start keeps the station with nothing queued, like a finish, but is not one.
        var e = started()
        let s = e.apply(.queueStarted(tracks: [], startIndex: 0, station: station))
        XCTAssertFalse(s.queueFinished)
        XCTAssertTrue(featuredIsPlaying(s))
        XCTAssertTrue(opensPlayerOnly(s))
    }

    func testCardThatIsNotPlayingStartsItsStation() {
        let s = PlaybackEngine().snapshot
        XCTAssertFalse(featuredIsPlaying(s))
        XCTAssertFalse(opensPlayerOnly(s), "with nothing played the card's Play starts the station")
        XCTAssertFalse(DuoStationsLayout.featuredButtonOpensPlayerOnly(featuredIsPlaying: false, queueFinished: true))
    }

    func testRestartedStationOpensPlayerAgain() {
        var e = started()
        e.apply(.queueFinished)
        e.apply(.queueStarted(tracks: queue, startIndex: 0, station: station))
        let s = e.apply(.playbackConfirmed)
        XCTAssertFalse(s.queueFinished)
        XCTAssertTrue(opensPlayerOnly(s))
    }

    /// The app view lives outside the SwiftPM package, so check its wiring in source:
    /// only the button's action reads the finished flag; the label, identifier, chip and
    /// status text stay keyed on `playing`, so nothing the card draws changes.
    func testCardWiringChangesOnlyTheButtonAction() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/DuoStationsScreen.swift")
        let source = try String(contentsOf: app, encoding: .utf8)
        XCTAssertTrue(source.contains("queueFinished = snapshot.queueFinished"))
        XCTAssertTrue(source.contains("if DuoStationsLayout.featuredButtonOpensPlayerOnly(featuredIsPlaying: playing,"))
        XCTAssertTrue(source.contains("queueFinished: nowPlaying.queueFinished) {"))
        XCTAssertFalse(source.contains("if playing { onOpenPlayer(station.id) } else { onSelect(station.id) }"),
                       "the old action only navigated after a finish")
        XCTAssertTrue(source.contains("Text(playing ? \"Open player\" : \"Play\")"))
        XCTAssertTrue(source.contains("Text(playing ? \"On now\" : \"Tap to tune in\")"))
        XCTAssertTrue(source.contains(".accessibilityLabel(playing ? \"Open player\" : \"Play \\(station.name)\")"))
        XCTAssertTrue(source.contains(".accessibilityIdentifier(playing ? \"stations.featured.openPlayer\" : \"stations.featured.play\")"))
        XCTAssertTrue(source.contains("if playing { DuoStationsPlayingChip() }"))
    }
}
