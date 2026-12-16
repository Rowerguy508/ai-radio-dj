import Foundation
import XCTest
@testable import AeroDJCore

/// #714 (refs #449, #600) (-Atlas): Now Playing artwork across a CarPlay scene reconnect on the
/// iOS 27 NowPlaying-session path.
///
/// On that path the CarPlay bridge writes nothing (`carPlayBridgeWrites` is false), so #480's
/// reconcile (`CarPlayArtworkReconcileTests`) does not apply. The car reads the app's one
/// `MediaSession`, whose content is `OnAirlyNowPlayingCard` (artwork included). So what an app can
/// get wrong across a reconnect is: (a) the card losing or changing its artwork for the same song,
/// (b) the card keeping a previous song's artwork, (c) the CarPlay side still running its own
/// artwork writer next to the session.
///
/// `Rig` mirrors the two app objects with the real Core pieces: `OnAirlyNowPlayingSession.publish`
/// (card from snapshot and DJ state; the model updates only when the card changed) and
/// `CarPlaySession.render`/`didDisconnect` (projection, `CarPlayPublicationStep`, the policy guard,
/// then the artwork gate). Everything is synchronous; no clock, no polling.
///
/// NOT covered, and not testable here: whether the system re-reads the session's artwork when a
/// head unit reconnects, and the `Artwork` loader itself (`OnAirlyMediaModel.content`, iOS 27 SDK
/// only). CarPlay/device: NOT TESTED.
final class OnAirlySessionCarPlayReconnectArtworkTests: XCTestCase {
    private let station = StationRef(id: "st-1", name: "Morning Calm")
    private let urlA = URL(string: "https://example.invalid/a.jpg")!
    private let urlB = URL(string: "https://example.invalid/b.jpg")!
    private var songA: TrackInfo { TrackInfo(id: "song-a", title: "Tidewater", artistName: "Lumen Harbor", artworkURL: urlA) }
    private var songB: TrackInfo { TrackInfo(id: "song-b", title: "Paper Satellites", artistName: "Velvet Orchard", artworkURL: urlB) }

    private func playing(_ track: TrackInfo?, _ transport: TransportState = .playing) -> PlaybackSnapshot {
        PlaybackSnapshot(station: station, nowPlaying: track, upNext: [], transport: transport, canSeek: track != nil)
    }

    private final class Rig {
        let usesSession: Bool
        var snapshot = PlaybackSnapshot()
        var dj: DJStudioState = .idle
        // OnAirlyNowPlayingSession: what the system reads, and how many times it was handed a new card.
        private(set) var model: OnAirlyNowPlayingCard?
        private(set) var modelUpdates = 0
        // CarPlaySession + bridge.
        private(set) var connected = false
        private var lastPublication: CarPlayNowPlayingPublication?
        private var gate = CarPlayArtworkGate()
        private(set) var carPlayArtworkCommands: [CarPlayArtworkGate.Command] = []
        /// Every screen the car was given, in order (kept, not discarded).
        private(set) var screens: [CarPlayScreenModel] = []
        var created: [CreatedStationEntry] = []

        init(usesSession: Bool) { self.usesSession = usesSession }

        var lastScreen: CarPlayScreenModel? { screens.last }

        func publishSession() {
            guard usesSession else { return }
            guard let card = OnAirlyNowPlayingCard.make(snapshot: snapshot, dj: dj, duration: 200,
                                                        queueIndex: 0, queueCount: 3) else {
                model = nil
                return
            }
            if model != card {
                model = card
                modelUpdates += 1
            }
        }

        func render() {
            guard connected else { return }
            let screen = CarPlayScreen.project(builtIn: [], created: created, snapshot: snapshot, opened: nil, access: .authorized)
            screens.append(screen)
            let step = CarPlayPublicationStep.next(from: lastPublication, to: screen.publication)
            lastPublication = screen.publication
            switch step {
            case .keep:
                break
            case .apply(let fields):
                guard OnAirlyNowPlayingPolicy.carPlayBridgeWrites(usesSession: usesSession) else { break }
                carPlayArtworkCommands += gate.publish(fields)
            case .withdraw:
                gate.reset()
            }
        }

        func set(_ snapshot: PlaybackSnapshot, dj: DJStudioState? = nil) {
            self.snapshot = snapshot
            if let dj { self.dj = dj }
            publishSession()
            render()
        }

        /// `didConnect`: the car UI comes up. The session is not told.
        func connect() {
            connected = true
            render()
        }

        /// `didDisconnect`: `lastPublication = nil`, `bridge.cancel()` (gate reset). The session is not told.
        func disconnect() {
            connected = false
            lastPublication = nil
            gate.reset()
        }
    }

    private func started(_ rig: Rig, song: TrackInfo? = nil) -> Rig {
        rig.set(playing(song ?? songA))
        rig.connect()
        return rig
    }

    // MARK: The card is the artwork owner on the session path

    func testSameSongKeepsItsArtworkInEveryTransportAndDJState() throws {
        let djStates: [DJStudioState] = [.idle, .preparing(includesBriefing: true),
                                         .ready(includesBriefing: false, seconds: 20),
                                         .speaking(includesBriefing: true), .failed(.voiceFailed)]
        for transport in [TransportState.playing, .paused, .preparing] {
            for dj in djStates {
                let card = try XCTUnwrap(OnAirlyNowPlayingCard.make(snapshot: playing(songA, transport), dj: dj,
                                                                    queueIndex: 0, queueCount: 3))
                XCTAssertEqual(card.artworkURL, urlA, "\(transport) \(dj)")
                XCTAssertEqual(card.contentID, "track:song-a", "\(transport) \(dj)")
            }
        }
    }

    func testReconnectWithTheSameSongHandsTheSessionNothingNewAndKeepsTheArtwork() throws {
        let rig = started(Rig(usesSession: true))
        let before = try XCTUnwrap(rig.model)
        let updates = rig.modelUpdates
        XCTAssertEqual(before.artworkURL, urlA)

        for _ in 0..<3 {
            rig.disconnect()
            rig.connect()
            // The app republishes on `didBecomeActive` and on any snapshot tick: same snapshot again.
            rig.set(playing(songA))
        }

        XCTAssertEqual(rig.model, before)
        XCTAssertEqual(rig.model?.artworkURL, urlA)
        XCTAssertEqual(rig.modelUpdates, updates, "a reconnect must not churn the session's content")
    }

    func testSongChangingWhileDisconnectedShowsTheNewSongsArtworkAfterReconnect() throws {
        let rig = started(Rig(usesSession: true))
        rig.disconnect()
        rig.set(playing(songB))
        rig.connect()

        let card = try XCTUnwrap(rig.model)
        XCTAssertEqual(card.contentID, "track:song-b")
        XCTAssertEqual(card.title, "Paper Satellites")
        XCTAssertEqual(card.artworkURL, urlB)
    }

    func testSongWithoutArtworkNeverInheritsThePreviousSongsAfterReconnect() throws {
        let rig = started(Rig(usesSession: true))
        rig.disconnect()
        rig.set(playing(TrackInfo(id: "song-c", title: "Quiet Hours", artistName: "Marlow", artworkURL: nil)))
        rig.connect()

        let card = try XCTUnwrap(rig.model)
        XCTAssertEqual(card.contentID, "track:song-c")
        XCTAssertNil(card.artworkURL, "must be empty, not the previous song's image")
    }

    func testArtworkArrivingLateForTheSameSongReachesTheSession() throws {
        let rig = Rig(usesSession: true)
        rig.set(playing(TrackInfo(id: "song-a", title: "Tidewater", artistName: "Lumen Harbor", artworkURL: nil)))
        rig.connect()
        XCTAssertNil(rig.model?.artworkURL)
        let updates = rig.modelUpdates

        rig.disconnect()
        rig.set(playing(songA))
        rig.connect()

        XCTAssertEqual(rig.model?.artworkURL, urlA)
        XCTAssertEqual(rig.modelUpdates, updates + 1, "the card changed, so the session must be handed it")
    }

    func testSongEndingAndTheNextOneStartingAcrossAReconnectLeavesNoStaleArtwork() throws {
        let rig = started(Rig(usesSession: true))
        rig.disconnect()
        rig.set(PlaybackSnapshot(station: station, nowPlaying: nil, upNext: [songB], transport: .paused))
        XCTAssertEqual(rig.model?.contentID, "station:st-1")
        XCTAssertNil(rig.model?.artworkURL, "between songs the station card has no song artwork")
        rig.connect()
        rig.set(playing(songB))

        XCTAssertEqual(rig.model?.artworkURL, urlB)
    }

    // MARK: One artwork writer, not two

    func testOnTheSessionPathCarPlayNeverRunsItsOwnArtworkWriterAcrossReconnects() {
        let rig = started(Rig(usesSession: true))
        for song in [songB, songA] {
            rig.disconnect()
            rig.connect()
            rig.set(playing(song))
        }
        XCTAssertTrue(rig.carPlayArtworkCommands.isEmpty,
                      "the session owns artwork here; a CarPlay writer too would mix the two APIs")
        XCTAssertNotNil(rig.model?.artworkURL)
    }

    /// Control: the same script on the legacy path does drive the CarPlay writer, so the test above
    /// is not passing because the rig never produces commands.
    func testControlOnTheLegacyPathTheCarPlayWriterFetchesArtworkAfterEveryReconnect() {
        let rig = started(Rig(usesSession: false))
        func fetches(_ commands: [CarPlayArtworkGate.Command]) -> Int {
            commands.filter { if case .startFetch = $0 { true } else { false } }.count
        }
        XCTAssertEqual(fetches(rig.carPlayArtworkCommands), 1)
        rig.disconnect()
        rig.connect()
        XCTAssertEqual(fetches(rig.carPlayArtworkCommands), 2, "after reset the first publish fetches again")
        XCTAssertNil(rig.model, "the legacy path has no session card")
    }
    // MARK: Privacy across a reconnect (Sentinel on #714)

    /// The same stuffed tokens `CarPlayDisplayTests` uses: DJ script, calendar event, email body, in
    /// the DJ line, the up-next row and the playback error. The session card is what the car reads
    /// on the session path, so after any reconnect it may say only the catalog song, the station,
    /// the fixed DJ copy and the catalog artwork URL.
    func testStuffedPersonalTokensNeverReachTheSessionCardAcrossReconnects() throws {
        let script = "ZZ_DJ_SCRIPT_ZZ", calendar = "ZZ_CALENDAR_EVENT_ZZ", email = "ZZ_EMAIL_BODY_ZZ"
        func stuffed(_ track: TrackInfo?, _ transport: TransportState) -> PlaybackSnapshot {
            PlaybackSnapshot(station: station, nowPlaying: track,
                             upNext: [TrackInfo(id: "next", title: calendar, artistName: email, artworkURL: nil)],
                             transport: transport, dj: .speaking(line: script),
                             error: PlaybackError(kind: .speechFailed, message: email, isRecoverable: true),
                             canSeek: track != nil)
        }
        let djStates: [DJStudioState] = [.idle, .preparing(includesBriefing: true),
                                         .ready(includesBriefing: true, seconds: 20),
                                         .speaking(includesBriefing: true), .failed(.voiceFailed)]
        var seen = 0
        for dj in djStates {
            let rig = Rig(usesSession: true)
            for step in [(Optional(songA), TransportState.playing), (songB, .paused), (nil, .paused), (songA, .preparing)] {
                rig.disconnect()
                rig.set(stuffed(step.0, step.1), dj: dj)
                rig.connect()
                rig.set(stuffed(step.0, step.1))
                let card = try XCTUnwrap(rig.model)
                let said = [card.title, card.subtitle, card.contentID, card.artworkURL?.absoluteString ?? ""]
                for secret in [script, calendar, email] {
                    for text in said { XCTAssertFalse(text.contains(secret), "\(secret) in \(text) (\(dj))") }
                }
                seen += 1
            }
        }
        XCTAssertEqual(seen, 20)
    }
    // MARK: What the car screen and the artwork gate say (Sentinel on #714, round 2)

    private let script = "ZZ_DJ_SCRIPT_ZZ", calendar = "ZZ_CALENDAR_EVENT_ZZ", email = "ZZ_EMAIL_BODY_ZZ"
    private let createdSummary = "ZZ_CREATED_SUMMARY_ZZ"
    private let personalArt = URL(string: "https://personal.invalid/ZZ_PERSONAL_ART_ZZ.jpg")!

    private func stuffed(_ track: TrackInfo?, _ transport: TransportState = .playing) -> PlaybackSnapshot {
        PlaybackSnapshot(station: station, nowPlaying: track,
                         upNext: [TrackInfo(id: "next", title: calendar, artistName: email, artworkURL: personalArt)],
                         transport: transport, dj: .speaking(line: script),
                         error: PlaybackError(kind: .speechFailed, message: email, isRecoverable: true),
                         canSeek: track != nil)
    }

    private func stuffedRig(usesSession: Bool) -> Rig {
        let rig = Rig(usesSession: usesSession)
        rig.created = [CreatedStationEntry(id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
                                           name: "Rainy Day",
                                           summary: "\(script) \(calendar) \(email) \(createdSummary)")]
        return rig
    }

    /// The screen's text, the publication's text, and the text the artwork gate wrote to the
    /// now-playing dictionary (`writeText`), none of which may carry a personal token.
    func testStuffedTokensAndCreatedSummaryNeverReachTheCarScreenOrGateOnEitherPathAfterReconnects() throws {
        let secrets = [script, calendar, email, createdSummary]
        for usesSession in [true, false] {
            let rig = stuffedRig(usesSession: usesSession)
            var checked = 0
            for step in [(Optional(songA), TransportState.playing), (songB, .paused), (nil, .paused), (songA, .preparing)] {
                rig.disconnect()
                rig.set(stuffed(step.0, step.1))
                let before = rig.screens.count
                rig.connect()
                XCTAssertEqual(rig.screens.count, before + 1, "connect must project a screen")
                let screen = try XCTUnwrap(rig.lastScreen)
                var texts = screen.visibleText
                XCTAssertTrue(texts.contains("Rainy Day"), "the created station row is on the screen")
                if let track = step.0 {
                    let publication = try XCTUnwrap(screen.publication)
                    XCTAssertEqual(publication.fields.title, track.title)
                    texts += publication.fields.visibleText
                } else {
                    XCTAssertNil(screen.publication)
                }
                for command in rig.carPlayArtworkCommands {
                    if case .writeText(let fields) = command { texts += fields.visibleText }
                }
                for secret in secrets {
                    for text in texts { XCTAssertFalse(text.contains(secret), "\(secret) in \(text) (usesSession \(usesSession))") }
                }
                checked += 1
            }
            XCTAssertEqual(checked, 4)
            let wrote = rig.carPlayArtworkCommands.contains { if case .writeText = $0 { true } else { false } }
            XCTAssertEqual(wrote, !usesSession, "the gate writes now-playing text on the legacy path only")
        }
    }

    /// The up-next row carries a personal artwork URL. The art is only ever the current song's
    /// catalog URL: not in the card, not in the publication, and never fetched by the gate.
    func testUpNextArtworkURLNeverBecomesTheCardPublicationOrFetch() throws {
        for usesSession in [true, false] {
            let rig = stuffedRig(usesSession: usesSession)
            for step in [(Optional(songA), TransportState.playing),
                         (TrackInfo(id: "song-c", title: "Quiet Hours", artistName: "Marlow", artworkURL: nil), .playing),
                         (nil, .paused), (songB, .playing)] {
                rig.disconnect()
                rig.set(stuffed(step.0, step.1))
                rig.connect()
                let expected = step.0?.artworkURL
                if usesSession {
                    let card = try XCTUnwrap(rig.model)
                    XCTAssertEqual(card.artworkURL, expected, "card art must be the current song's catalog URL or nil")
                    XCTAssertNotEqual(card.artworkURL, personalArt)
                }
                XCTAssertEqual(rig.lastScreen?.publication?.fields.artworkURL, expected)
                XCTAssertEqual(rig.lastScreen?.nowPlaying?.artworkURL, expected)
            }
            for command in rig.carPlayArtworkCommands {
                if case .startFetch(let token) = command {
                    XCTAssertNotEqual(token.url, personalArt)
                    XCTAssertTrue([urlA, urlB].contains(token.url), "fetched only a catalog URL")
                }
            }
            if !usesSession {
                let fetched = rig.carPlayArtworkCommands.filter { if case .startFetch = $0 { true } else { false } }.count
                XCTAssertGreaterThan(fetched, 0, "control: the legacy path does fetch")
            }
        }
    }
}
