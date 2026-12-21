import Foundation
import XCTest
@testable import AeroDJCore

private struct StaleFixedVoice: VoiceProvider {
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        let words = SpeechDelivery.plainText(fromSSML: text).split(separator: " ").count
        return VoiceArtifact(data: Data(text.utf8), durationSeconds: Double(words) * 0.4,
                             billableUnits: 0, provider: "device", cacheKey: nil)
    }
}

/// #302 follow-up (-Echo): after "k + 1 was announced, k + 1 failed to start, the player advanced
/// to k + 2" (#610, `NextSongStartFailure`), nothing may still show or speak k + 1.
///
/// The drive mirrors `MusicKitService.startNextTrack`: the boundary sends
/// `.naturalBoundary(nextIndex: k + 1)` (the engine already shows k + 1 as "starting" while the DJ
/// introduces it), the start throws, `NextSongStartFailure.decide` returns `.retry(nextIndex: k + 2)`
/// and the loop sends `.naturalBoundary(nextIndex: k + 2)`. Every surface below is a pure function
/// of `PlaybackSnapshot` + `DJStudioState`, so each one is compared with the same surface of a
/// player that started k + 2 directly: any k + 1 left behind makes them differ.
///
/// Not testable here: what MusicKit's own system Now Playing card and `ApplicationMusicPlayer.queue`
/// hold between the failed start and the retry (`MusicKitService.startTrack`, which is Atlas's).
final class NextSongFailureNoStaleKPlusOneTests: XCTestCase {

    // k = 0, announced song k + 1 = "t1" / "Song 1" / "Artist 1", advance target k + 2 = "t2".
    private static let queueCount = 6
    private static func track(_ i: Int) -> TrackInfo {
        TrackInfo(id: "t\(i)", title: "Song \(i)", artistName: "Artist \(i)")
    }
    private let station = StationRef(id: "s", name: "Late Night")

    /// Engine states along the announced-then-failed path.
    private struct Run {
        var announced: PlaybackSnapshot   // boundary moved to k + 1; intro is on air or just aired
        var advanced: PlaybackSnapshot    // k + 1 failed; loop advanced to k + 2, confirmed playing
        var direct: PlaybackSnapshot      // control: a player that started k + 2 directly
        var attempted: [Int]
        var banner: String?
    }

    /// `introEnd` is how the break ended before `startNextTrack` ran.
    private func drive(introEnd: PlaybackEvent = .djFinished) -> Run {
        var engine = PlaybackEngine()
        let queue = (0..<Self.queueCount).map(Self.track)
        engine.apply(.queueStarted(tracks: queue, startIndex: 0, station: station))
        engine.apply(.playbackConfirmed)
        engine.apply(.songStarted(duration: 180, seekable: true))
        // Natural end of k: the engine moves to k + 1 before the break, the DJ names k + 1.
        engine.apply(.naturalBoundary(nextIndex: 1))
        engine.apply(.djStarted(line: "Up next, Song 1 by Artist 1."))
        let introOnAir = engine.snapshot
        XCTAssertEqual(introOnAir.dj, .speaking(line: "Up next, Song 1 by Artist 1."))
        engine.apply(introEnd)
        let announced = engine.snapshot

        // `startNextTrack` loop with k + 1 failing.
        var attempts = PlaybackAttempts()
        attempts.armNext(after: 0)
        XCTAssertTrue(attempts.takeNext(after: 0))
        var target = 1, retriesUsed = 0, attempted: [Int] = [], banner: String?
        let generation = attempts.queueGeneration
        let code = PlaybackErrorCode(typeName: "MusicKitError", domain: "AeroDJ", code: 1)
        while target < queue.count {
            let attempt = attempts.beginStart()
            attempted.append(target)
            guard target == 1 else { engine.apply(.playbackConfirmed); break }
            switch NextSongStartFailure.decide(
                code: code, attempt: attempt.number,
                attemptIsCurrent: attempts.ownsLoad(attempt: attempt, generation: generation),
                failedIndex: target, queueCount: queue.count, retriesUsed: retriesUsed
            ) {
            case .ignore: banner = "ignored"; target = queue.count
            case .retry(let next):
                retriesUsed += 1
                target = next
                engine.apply(.naturalBoundary(nextIndex: next))
            case .stop(let message): banner = message; target = queue.count
            }
        }
        engine.apply(.songStarted(duration: 200, seekable: true))
        let advanced = engine.snapshot

        var control = PlaybackEngine()
        control.apply(.queueStarted(tracks: queue, startIndex: 2, station: station))
        control.apply(.playbackConfirmed)
        control.apply(.songStarted(duration: 200, seekable: true))
        return Run(announced: announced, advanced: advanced, direct: control.snapshot, attempted: attempted, banner: banner)
    }

    private func mentionsKPlusOne(_ text: String) -> Bool {
        text.range(of: "\\b(Song|Artist|t) ?1\\b", options: .regularExpression) != nil
    }

    private func assertNoKPlusOne(_ texts: [String], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        for text in texts {
            XCTAssertFalse(mentionsKPlusOne(text), "\(what) still names k + 1: \(text)", file: file, line: line)
        }
    }

    // MARK: - The control: the run really does announce k + 1, fail it, and advance once.

    func testTheRunAnnouncesKPlusOneThenAdvancesOnceToKPlusTwo() {
        let r = drive()
        XCTAssertEqual(r.attempted, [1, 2])
        XCTAssertNil(r.banner, "one failure advances; it does not stop")
        XCTAssertEqual(r.announced.nowPlaying?.id, "t1", "control: k + 1 was current while it was announced")
        XCTAssertEqual(r.advanced.nowPlaying?.id, "t2")
    }

    // MARK: - Engine snapshot (what every UI surface reads)

    func testSnapshotShowsKPlusTwoAndNoKPlusOneAnywhere() {
        for introEnd in [PlaybackEvent.djFinished, .djCancelled] {
            let s = drive(introEnd: introEnd).advanced
            XCTAssertEqual(s.nowPlaying?.id, "t2")
            XCTAssertEqual(s.upNext.map(\.id), ["t3", "t4", "t5"], "up next starts after k + 2; k + 1 is gone")
            XCTAssertEqual(s.dj, .idle, "the coming-up line is not left as the DJ's current line")
            XCTAssertNil(s.error, "an advance is not an error")
            XCTAssertEqual(s.transport, .playing)
            XCTAssertEqual(s.station, station)
        }
    }

    func testAnAdvancedSnapshotEqualsADirectStartAtKPlusTwo() {
        let r = drive()
        XCTAssertEqual(r.advanced, r.direct, "no k + 1 residue in any snapshot field (seek, hold, timeout, dj, queue)")
    }

    func testAFailedIntroDoesNotLeaveItsLineBehind() {
        var engine = PlaybackEngine()
        engine.apply(.queueStarted(tracks: (0..<4).map(Self.track), startIndex: 0, station: station))
        engine.apply(.playbackConfirmed)
        engine.apply(.naturalBoundary(nextIndex: 1))
        engine.apply(.djStarted(line: "Up next, Song 1 by Artist 1."))
        engine.apply(.djFailed(message: "The voice failed."))
        engine.apply(.naturalBoundary(nextIndex: 2))
        XCTAssertEqual(engine.snapshot.dj, .idle)
        XCTAssertEqual(engine.snapshot.nowPlaying?.id, "t2")
        assertNoKPlusOne(engine.snapshot.upNext.map(\.title), "up next")
    }

    // MARK: - Surfaces: NowPlayingDisplay, widget payload, Live Activity

    func testNowPlayingDisplayAndWidgetPayloadShowKPlusTwoOnly() throws {
        let r = drive()
        let before = NowPlayingDisplay.make(snapshot: r.announced, dj: .idle)
        XCTAssertEqual(before.track, "Song 1", "control: the display did show k + 1 while it was starting")
        let after = NowPlayingDisplay.make(snapshot: r.advanced, dj: .idle)
        XCTAssertEqual(after.track, "Song 2")
        XCTAssertEqual(after.artist, "Artist 2")
        XCTAssertEqual(after, NowPlayingDisplay.make(snapshot: r.direct, dj: .idle), "art, state and labels too")
        XCTAssertNotEqual(after.art, before.art, "the generated cover is k + 2's")
        assertNoKPlusOne([after.track, after.artist, after.lockScreenPresentation.track, after.lockScreenLine].compactMap { $0 },
                         "NowPlayingDisplay")
        let payload = try XCTUnwrap(NowPlayingDisplayStore.encode(after).flatMap { String(data: $0, encoding: .utf8) })
        assertNoKPlusOne([payload], "widget payload")
        XCTAssertTrue(NowPlayingDisplayStore.needsWidgetReload(from: before, to: after),
                      "the widget is reloaded off k + 1")
    }

    func testNoReadyOrOnAirLabelSurvivesFromTheAnnouncedBreak() {
        let r = drive()
        // The break after k played and finished; the DJ state is idle again (see the session test).
        let after = NowPlayingDisplay.make(snapshot: r.advanced, dj: .idle)
        XCTAssertNil(after.onAirLabel)
        XCTAssertNil(after.readyLabel)
        XCTAssertEqual(after.lockScreenLine, AppName.display)
    }

    func testLiveActivityReconcilerLeavesNoActivityShowingKPlusOne() {
        let r = drive()
        let stale = NowPlayingDisplay.make(snapshot: r.announced, dj: .idle)
        let fresh = NowPlayingDisplay.make(snapshot: r.advanced, dj: .idle)
        let running = [LiveActivityRecord(id: "a", content: stale), LiveActivityRecord(id: "b", content: stale)]
        for foreground in [true, false] {
            for enabled in [true, false] {
                let commands = LiveActivityReconciler.commands(display: fresh, running: running,
                                                               appInForeground: foreground, activitiesEnabled: enabled)
                for record in running {
                    let handled = commands.contains { command in
                        switch command {
                        case .update(let id, let display): id == record.id && display == fresh
                        case .end(let id): id == record.id
                        case .start: false
                        }
                    }
                    XCTAssertTrue(handled, "activity \(record.id) must be ended or moved to k + 2 (fg=\(foreground) enabled=\(enabled))")
                }
                for case .update(_, let display) in commands { XCTAssertEqual(display, fresh) }
                for case .start(let display) in commands { XCTAssertEqual(display, fresh) }
            }
        }
    }

    // MARK: - Surfaces: system Now Playing card content, CarPlay

    func testOnAirlyNowPlayingCardShowsKPlusTwo() throws {
        let r = drive()
        let stale = try XCTUnwrap(OnAirlyNowPlayingCard.make(snapshot: r.announced, dj: .idle, duration: 180,
                                                              queueIndex: 1, queueCount: Self.queueCount))
        XCTAssertEqual(stale.contentID, "track:t1", "control: the card keyed on k + 1 while it was starting")
        let card = try XCTUnwrap(OnAirlyNowPlayingCard.make(snapshot: r.advanced, dj: .idle, duration: 200,
                                                             queueIndex: 2, queueCount: Self.queueCount))
        let direct = try XCTUnwrap(OnAirlyNowPlayingCard.make(snapshot: r.direct, dj: .idle, duration: 200,
                                                               queueIndex: 2, queueCount: Self.queueCount))
        XCTAssertEqual(card, direct)
        XCTAssertEqual(card.contentID, "track:t2")
        XCTAssertEqual(card.title, "Song 2")
        assertNoKPlusOne([card.contentID, card.title, card.subtitle], "Now Playing session card")
        XCTAssertEqual(card.transport, .playing)
        XCTAssertTrue(card.canSeek, "k + 2 started with a duration: seekable, not stuck in the failed load")
    }

    func testCarPlayNowPlayingPublicationAndMergeReplaceKPlusOne() {
        let r = drive()
        func model(_ s: PlaybackSnapshot) -> CarPlayScreenModel {
            CarPlayScreen.project(builtIn: [CarPlayBuiltInStation(id: "late", name: "Late Night")], created: [],
                                  snapshot: s, opened: nil, access: .authorized)
        }
        let stale = model(r.announced), fresh = model(r.advanced)
        XCTAssertEqual(stale.nowPlaying?.title, "Song 1", "control")
        XCTAssertEqual(fresh.nowPlaying?.title, "Song 2")
        XCTAssertEqual(fresh.publication, model(r.direct).publication)
        XCTAssertNotEqual(stale.publication, fresh.publication, "the car republishes: k + 1 is replaced")
        assertNoKPlusOne(fresh.visibleText, "CarPlay screen")
        // The MPNowPlayingInfo dictionary the car template already holds (still k + 1) is overwritten.
        let held: [String: Any] = ["title": "Song 1", "artist": "Artist 1", "albumTitle": "Late Night",
                                   "lyrics": "Up next, Song 1 by Artist 1.", "comments": "Song 1",
                                   "playbackRate": 1.0]
        let merged = CarPlayNowPlayingMerge.apply(fields: fresh.nowPlaying!, to: held)
        XCTAssertEqual(merged["title"] as? String, "Song 2")
        XCTAssertEqual(merged["artist"] as? String, "Artist 2")
        XCTAssertNil(merged["lyrics"], "a spoken coming-up line is never left in the info dictionary")
        XCTAssertNil(merged["comments"])
        let values = merged.values.compactMap { $0 as? String }
        assertNoKPlusOne(values, "merged MPNowPlayingInfo")
    }

    func testRemoteNextFollowsTheAdvancedIndex() {
        // Next stays enabled by queue position only; the advanced index is k + 2 of 6.
        XCTAssertTrue(RemoteNextCommand.isEnabled(queueIndex: 2, queueCount: Self.queueCount))
        XCTAssertFalse(RemoteNextCommand.isEnabled(queueIndex: Self.queueCount - 1, queueCount: Self.queueCount))
    }

    // MARK: - DJ: nothing queued names k + 1, nothing is spoken for it later

    private struct Rig {
        let session: DJBreakSession
        let dj: DJPresentationStore
    }

    /// Chatty plans a break after every song, so a break after k + 1 is planned (the case where a
    /// stale k + 1 break could exist at all). Default cadence plans 0, 3, 6, ... and never k + 1.
    @MainActor
    private func rig(commentary: CommentaryFrequency = .chatty, tracks: Int = 6) async -> Rig {
        let config = StationConfiguration(commentary: commentary)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: StaleFixedVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let dj = DJPresentationStore()
        let session = DJBreakSession(preparer: preparer, station: station, dj: dj, seed: 1, hour: { 14 })
        await session.start()
        await session.queueStarted(djTracks(tracks))
        return Rig(session: session, dj: dj)
    }

    @MainActor
    private func until(_ condition: @escaping @MainActor () -> Bool, _ message: String = "") async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    @MainActor
    private func namesKPlusOne(_ prepared: PreparedDJBreak) -> [NarrationCue] {
        prepared.cues.filter { cue in
            if case .trackMetadata(let ids, _)? = prepared.attributions[cue.id], ids.contains("t1") { return true }
            return mentionsKPlusOne(cue.text)
        }
    }

    @MainActor
    func testAfterTheAdvanceNoBreakIsReadyOrSpeakableForKPlusOne() async throws {
        let r = await rig()
        XCTAssertTrue(r.session.plannedBoundaries.contains(0) && r.session.plannedBoundaries.contains(1),
                      "chatty: a break is planned after k and after k + 1")
        // Song k plays; its break (intro names t1) is rendered, handed out, aired and finished.
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "break after k ready")
        let handedOut = await r.session.naturalBoundary(afterTrack: 0)
        let handed = try XCTUnwrap(handedOut)
        XCTAssertFalse(namesKPlusOne(handed).isEmpty, "control: the handed-out break did name k + 1")
        r.session.playbackStarted(afterTrack: 0)
        XCTAssertTrue(r.dj.studioState.isOnAir)
        r.session.playbackFinished(afterTrack: 0)
        XCTAssertEqual(r.dj.studioState, .idle, "the aired break leaves no ready/preparing/on-air state")

        // k + 1 fails to start: `songStarted(index: 1)` never arrives; the loop starts k + 2.
        await r.session.songStarted(index: 2, remaining: .seconds(180))
        let oneReady = await r.session.breakIsReady(afterTrack: 1)
        XCTAssertFalse(oneReady, "nothing was ever rendered for the song that never started")
        await until({ if case .ready(2, _, _) = r.dj.state { true } else { false } },
                    "the break after k + 2 is the one that gets ready")

        // A late boundary for the song that never played hands out nothing.
        let ghost = await r.session.naturalBoundary(afterTrack: 1)
        XCTAssertNil(ghost, "no break is spoken for k + 1's boundary")

        // The next real break names k + 2 and k + 3 only.
        let nextOut = await r.session.naturalBoundary(afterTrack: 2)
        let next = try XCTUnwrap(nextOut)
        XCTAssertTrue(namesKPlusOne(next).isEmpty, "no cue of the break after k + 2 names k + 1: \(next.cues.map(\.text))")
        XCTAssertFalse(next.cues.isEmpty)
        assertNoKPlusOne(next.cues.map(\.text), "break after k + 2")
    }

    @MainActor
    func testTheDefaultCadenceNeverPlansABreakForKPlusOne() async throws {
        let r = await rig(commentary: .frequent, tracks: 8)
        XCTAssertEqual(r.session.plannedBoundaries.first, 0)
        XCTAssertFalse(r.session.plannedBoundaries.contains(1), "default spacing: no break after k + 1")
        XCTAssertFalse(r.session.plannedBoundaries.contains(2))
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "break after k ready")
        let handedOut = await r.session.naturalBoundary(afterTrack: 0)
        let handed = try XCTUnwrap(handedOut)
        XCTAssertFalse(namesKPlusOne(handed).isEmpty, "control: names k + 1")
        r.session.playbackStarted(afterTrack: 0)
        r.session.playbackFinished(afterTrack: 0)
        await r.session.songStarted(index: 2, remaining: .seconds(180))
        XCTAssertEqual(r.dj.studioState, .idle)
        let ghost = await r.session.naturalBoundary(afterTrack: 1)
        XCTAssertNil(ghost)
    }

    @MainActor
    func testAHandedOutBreakIsNotKeptForAReplay() async throws {
        let r = await rig()
        await r.session.songStarted(index: 0, remaining: .seconds(180))
        await until({ if case .ready = r.dj.studioState { true } else { false } }, "break after k ready")
        let first = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNotNil(first)
        r.session.playbackStarted(afterTrack: 0)
        r.session.playbackFinished(afterTrack: 0)
        // The same boundary taken again (a stale retry of the hand-off) has nothing left to say.
        let again = await r.session.naturalBoundary(afterTrack: 0)
        XCTAssertNil(again, "the intro naming k + 1 is spoken once, never replayed")
    }

    func testPresentationModelHasNoPendingBreakForTheFailedSong() {
        var model = DJPresentationModel()
        model.apply(.breakPreparing(afterTrack: 0, includesBriefing: false))
        model.apply(.breakReady(afterTrack: 0, includesBriefing: false, seconds: 6))
        model.apply(.playbackStarted(afterTrack: 0))
        XCTAssertEqual(model.state, .speaking(afterTrack: 0, includesBriefing: false))
        model.apply(.playbackFinished(afterTrack: 0))
        XCTAssertEqual(model.state, .idle, "no `ready(afterTrack: 1)` / `preparing` is left for the song that never started")
        // Song k + 2 starts: its own break is the only pending one.
        model.apply(.breakPreparing(afterTrack: 2, includesBriefing: false))
        XCTAssertEqual(model.state, .preparing(afterTrack: 2, includesBriefing: false))
    }

    // MARK: - Talk-over book

    func testTalkoverBookDoesNotKeepOwnershipOfTheFailedBoundary() {
        var book = TalkoverBook()
        let k = TalkoverBook.Key(index: 0, trackID: "t0")
        let kPlus1 = TalkoverBook.Key(index: 1, trackID: "t1")
        book.songStarted(k)
        book.claim(k)                         // the talk-over took the break after k (its intro names k + 1)
        XCTAssertFalse(book.owns(kPlus1))
        book.songStarted(TalkoverBook.Key(index: 2, trackID: "t2"))   // k + 1 never started
        XCTAssertTrue(book.owned.isEmpty)
        XCTAssertTrue(book.mayArm(TalkoverBook.Key(index: 2, trackID: "t2")), "the talk-over arms for k + 2's boundary normally")
        XCTAssertNil(book.run)
    }
}
