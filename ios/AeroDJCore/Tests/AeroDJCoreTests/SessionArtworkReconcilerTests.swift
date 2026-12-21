import Foundation
import XCTest
@testable import AeroDJCore

/// #714 (-Nova): `SessionArtworkReconciler`, the iOS 27 session path's artwork reconcile after a
/// CarPlay connect. The system's re-read of the session artwork and the `Artwork` loader itself are
/// Apple-owned and app-only: CarPlay/device NOT TESTED.
final class SessionArtworkReconcilerTests: XCTestCase {
    private let urlA = URL(string: "https://example.invalid/a.jpg")!
    private let urlB = URL(string: "https://example.invalid/b.jpg")!

    private func reconciler(showing url: URL?) -> SessionArtworkReconciler {
        var r = SessionArtworkReconciler()
        r.cardArtworkChanged(to: url)
        return r
    }

    func testFreshReconcilerKeepsTheURLAsTheArtworkID() {
        XCTAssertEqual(SessionArtworkReconciler().artworkID(for: urlA), urlA.absoluteString)
    }

    func testConnectWithNoFailureChangesNothingEvenWhenRepeated() {
        var r = reconciler(showing: urlA)
        let before = r
        for _ in 0..<5 { XCTAssertFalse(r.carPlayDidConnect()) }
        XCTAssertEqual(r, before)
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString)
        XCTAssertEqual(r.epoch, 0)
    }

    func testConnectWithoutArtworkChangesNothing() {
        var r = reconciler(showing: nil)
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertEqual(r.epoch, 0)
    }

    func testConnectBeforeAnyCardChangesNothing() {
        var r = SessionArtworkReconciler()
        XCTAssertFalse(r.carPlayDidConnect())
    }

    func testFailedLoadIsRetriedOnceByTheNextConnectWithAFreshKey() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString, "a failure alone moves nothing")
        XCTAssertTrue(r.carPlayDidConnect())
        XCTAssertEqual(r.epoch, 1)
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString + "#retry1")
        // Idempotent: more connects with no new failure do nothing.
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertEqual(r.epoch, 1)
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString + "#retry1")
    }

    func testAFailureOfTheRetryIsRetriedByTheNextConnectAgain() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        XCTAssertTrue(r.carPlayDidConnect())
        r.loadFailed(urlA)
        XCTAssertTrue(r.carPlayDidConnect())
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString + "#retry2")
    }

    func testASuccessAfterTheFailureCancelsTheRetry() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        r.loadSucceeded(urlA)
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString)
    }

    func testAFailureForAPreviousSongsURLIsIgnored() {
        var r = reconciler(showing: urlA)
        r.cardArtworkChanged(to: urlB)
        r.loadFailed(urlA) // late result for the song that already ended
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertEqual(r.artworkID(for: urlB), urlB.absoluteString)
    }

    /// Atlas #747 review: a late A failure must not overwrite B's already-recorded failure, or
    /// `carPlayDidConnect` would see `failed != current` and skip the re-ask this type exists for.
    func testALateFailureForAPreviousSongDoesNotDropTheCurrentSongsFailure() {
        var r = reconciler(showing: urlA)
        r.cardArtworkChanged(to: urlB)
        r.loadFailed(urlB)
        r.loadFailed(urlA) // late result for the song that already ended
        XCTAssertTrue(r.carPlayDidConnect())
        XCTAssertEqual(r.artworkID(for: urlB), urlB.absoluteString + "#retry1")
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString, "A was not retried")
        XCTAssertEqual(r.epoch, 1)
        XCTAssertFalse(r.carPlayDidConnect(), "the re-ask is spent once")
    }

    func testANewSongsArtworkClearsThePreviousFailure() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        r.cardArtworkChanged(to: urlB)
        XCTAssertFalse(r.carPlayDidConnect())
        XCTAssertEqual(r.artworkID(for: urlA), urlA.absoluteString, "no retry was spent on A")
    }

    func testRepeatedCardUpdatesWithTheSameURLKeepTheFailure() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        for _ in 0..<3 { r.cardArtworkChanged(to: urlA) } // DJ, transport or elapsed updates
        XCTAssertTrue(r.carPlayDidConnect())
    }

    func testLosingTheArtworkDropsTheFailure() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        r.cardArtworkChanged(to: nil)
        XCTAssertFalse(r.carPlayDidConnect())
    }

    func testOnlyTheRetriedURLGetsTheRetryKey() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        XCTAssertTrue(r.carPlayDidConnect())
        r.cardArtworkChanged(to: urlB)
        XCTAssertEqual(r.artworkID(for: urlB), urlB.absoluteString)
    }

    func testAFailureDoesNotComeBackWhenTheSameURLReturnsLater() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        r.cardArtworkChanged(to: urlB)
        r.cardArtworkChanged(to: urlA) // replay of the same song: a fresh load, not the old failure
        XCTAssertFalse(r.carPlayDidConnect())
    }

    func testAStaleFailureIsNotRememberedForWhenItsURLReturns() {
        var r = reconciler(showing: urlA)
        r.cardArtworkChanged(to: urlB)
        r.loadFailed(urlA) // late result for the ended song
        r.cardArtworkChanged(to: urlA)
        XCTAssertFalse(r.carPlayDidConnect())
    }

    func testIDAlwaysStartsWithTheArtworkURLSoNoOtherTextCanReachIt() {
        var r = reconciler(showing: urlA)
        r.loadFailed(urlA)
        _ = r.carPlayDidConnect()
        XCTAssertTrue(r.artworkID(for: urlA).hasPrefix(urlA.absoluteString))
        XCTAssertEqual(String(r.artworkID(for: urlA).dropFirst(urlA.absoluteString.count)), "#retry1")
    }

    /// The card's own artwork URL is what feeds the reconciler on the session path: a song without
    /// artwork never inherits a failure, and a song's artwork URL from `OnAirlyNowPlayingCard.make`
    /// is the key the reconciler tracks.
    func testDrivenByRealCardsAcrossASongChange() {
        let station = StationRef(id: "st-1", name: "Morning Calm")
        func card(_ track: TrackInfo?) -> OnAirlyNowPlayingCard? {
            OnAirlyNowPlayingCard.make(
                snapshot: PlaybackSnapshot(station: station, nowPlaying: track, upNext: [], transport: .playing, canSeek: true),
                dj: .idle, duration: 200, queueIndex: 0, queueCount: 3)
        }
        let songA = TrackInfo(id: "a", title: "Tidewater", artistName: "Lumen Harbor", artworkURL: urlA)
        let songB = TrackInfo(id: "b", title: "Paper Satellites", artistName: "Velvet Orchard", artworkURL: nil)
        var r = SessionArtworkReconciler()
        r.cardArtworkChanged(to: card(songA)?.artworkURL)
        r.loadFailed(urlA)
        XCTAssertTrue(r.carPlayDidConnect(), "same song, load failed while the car was away: re-ask")
        r.cardArtworkChanged(to: card(songB)?.artworkURL)
        XCTAssertFalse(r.carPlayDidConnect(), "next song has no artwork: nothing to re-ask")
    }
}
