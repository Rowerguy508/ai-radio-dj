import Foundation
import XCTest
@testable import AeroDJCore

private struct ClaimVoice: VoiceProvider {
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        let words = SpeechDelivery.plainText(fromSSML: text).split(separator: " ").count
        return VoiceArtifact(data: Data(text.utf8), durationSeconds: Double(words) * 0.4,
                             billableUnits: 0, provider: "device", cacheKey: nil)
    }
}

/// #304 R1 and R3, written as the issue states each claim (Echo's recheck on integration/device-duo
/// at f1c3a4d9, after #617 (R1), #613, #673, #681, #682 (R3) and #645 (R2) landed).
///
/// - R1 claim: the next song is loaded by a 1 Hz poll, so a suspended app does not advance at a song
///   end. Expected: the next song is loaded while the phone is locked. The issue's test: a
///   background transition widens the queue.
/// - R3 claim: a song with no duration never fires `songStarted`, and no skip is logged, so the missed
///   break looks like a bug. Expected: a break, or a logged skip. The issue's test: a Core session test
///   for a song with nil duration.
///
/// The claim-level scenarios here run whole lifecycles through the real Core types (the tail policy,
/// the playback engine, the DJ state, the session). Single rules are pinned in `BackgroundQueueTailTests`,
/// `DurationUnknownLoggedOnceTests` and `SongStartNilDurationSessionTests`.
final class Issue304R1R3ClaimTests: XCTestCase {

    // MARK: - R1

    private func track(_ i: Int) -> TrackInfo { TrackInfo(id: "t\(i)", title: "Song \(i)", artistName: "Artist \(i)") }

    /// A queue of `count` songs, song `index` playing. The tail policy, as `MusicKitService` drives it.
    private struct Phone {
        var tail = BackgroundQueueTail()
        var engine = PlaybackEngine()
        var generation = 7
        let count: Int
        var index: Int

        init(count: Int, index: Int, tracks: [TrackInfo]) {
            self.count = count
            self.index = index
            engine.apply(.queueStarted(tracks: tracks, startIndex: index, station: nil))
            engine.apply(.playbackConfirmed)
            engine.apply(.songStarted(duration: 180, seekable: true))
        }

        func widen(position: TimeInterval, armed: Bool = false) -> BackgroundQueueTail.WidenDecision {
            tail.widen(queueIndex: index, queueCount: count, loadedIndex: index, headPlaying: true,
                       headPosition: position, boundaryWorkArmed: armed)
        }

        /// The app queued the tail behind the playing song, then iOS suspended it (no more samples).
        mutating func queueTailThenSuspend(next: Int) {
            tail.noteQueued(afterIndex: index, generation: generation, headEntryID: "e\(index)", nextSongID: "s\(next)")
        }

        /// MusicKit played on into the tail; the app wakes and takes its first sample on it.
        mutating func wake(into next: Int, uptime: TimeInterval) -> BackgroundQueueTail.Step {
            let step = tail.observe(entryID: "e\(next)", entrySongID: "s\(next)", queueIndex: index, generation: generation,
                                    appNextSongID: "s\(next)", boundaryWorkArmed: false, uptime: uptime)
            if case let .adopt(finished, nextIndex, _) = step {
                XCTAssertEqual(finished, index)
                // The app's own change: same engine event a natural boundary sends, but no break and no skip.
                engine.apply(.naturalBoundary(nextIndex: nextIndex))
                engine.apply(.songStarted(duration: 180, seekable: true))
                index = nextIndex
            }
            return step
        }
    }

    /// The claim, end to end: a locked phone, the song ends while the app is suspended, and the
    /// next song is already playing when the app wakes.
    func testR1ABackgroundTransitionQueuesTheNextSongSoALockedPhoneAdvances() {
        var phone = Phone(count: 8, index: 3, tracks: (0..<8).map(track))
        XCTAssertEqual(phone.widen(position: 20), .keepOneSong(.foreground), "foreground: one song, as before")

        phone.tail.sceneEnteredBackground()                       // the phone is locked
        XCTAssertEqual(phone.widen(position: 1), .keepOneSong(.settling), "waits for the DJ session to arm or not")
        XCTAssertEqual(phone.widen(position: 20, armed: true), .keepOneSong(.boundaryWorkArmed),
                       "a break is armed for this boundary: no tail, so the DJ never talks over the next song")
        XCTAssertEqual(phone.widen(position: 20), .queueNext(afterIndex: 3, nextIndex: 4),
                       "the issue's test: a background transition widens the queue")
        phone.queueTailThenSuspend(next: 4)

        // 150 s later the app wakes: MusicKit is already on song 4.
        let step = phone.wake(into: 4, uptime: 170)
        XCTAssertEqual(step, .adopt(finishedIndex: 3, nextIndex: 4, woke: true))
        XCTAssertEqual(phone.engine.snapshot.nowPlaying?.id, "t4")
        XCTAssertEqual(phone.engine.snapshot.upNext.map(\.id), ["t5", "t6", "t7"])
        XCTAssertEqual(phone.engine.snapshot.transport, .playing, "music never stopped")
        XCTAssertEqual(phone.engine.snapshot.dj, .idle, "no break was spoken over the adoption")
        XCTAssertNil(phone.engine.snapshot.error)
        XCTAssertNil(phone.tail.pending, "adopted once")
    }

    /// Control for the claim: without the background widen (the pre-#617 behaviour) the player holds
    /// one song and a suspended app has nothing to adopt, so nothing advances until a poll runs.
    func testR1WithoutTheWidenASuspendedAppHasNothingToAdopt() {
        var phone = Phone(count: 8, index: 3, tracks: (0..<8).map(track))
        // Foreground only: the scene never reports background, so no tail is ever queued.
        XCTAssertEqual(phone.widen(position: 20), .keepOneSong(.foreground))
        XCTAssertNil(phone.tail.pending)
        // The song ends with the app suspended: MusicKit's entry is cleared, there is no queued song.
        let step = phone.tail.observe(entryID: nil, entrySongID: nil, queueIndex: 3, generation: 7, appNextSongID: "s4",
                                      boundaryWorkArmed: false, uptime: 400)
        XCTAssertEqual(step, .unchanged, "nothing advanced, nothing for the app to adopt")
        XCTAssertEqual(phone.engine.snapshot.nowPlaying?.id, "t3", "still the finished song until a poll runs")
    }

    /// A locked phone keeps advancing song after song, one tail at a time, up to the refill boundary.
    func testR1TheChainContinuesWhileLockedAndStopsOnlyAtTheRefillBoundary() {
        var phone = Phone(count: 8, index: 2, tracks: (0..<8).map(track))
        phone.tail.sceneEnteredBackground()
        var uptime: TimeInterval = 100
        var advanced: [Int] = []
        while case .queueNext(_, let next) = phone.widen(position: 30) {
            phone.queueTailThenSuspend(next: next)
            uptime += 200
            guard case .adopt = phone.wake(into: next, uptime: uptime) else { return XCTFail("tail not adopted") }
            advanced.append(next)
        }
        XCTAssertEqual(advanced, [3, 4, 5, 6], "songs 3 to 6 advance with the app suspended")
        XCTAssertEqual(phone.index, 6)
        XCTAssertEqual(phone.widen(position: 30), .keepOneSong(.refillBoundary),
                       "RESIDUAL (by design in #617): the boundary before the last song runs the station refill, which needs the app awake")
        XCTAssertEqual(phone.engine.snapshot.nowPlaying?.id, "t6")
    }

    /// Back in the foreground the tail is removed again, so the foreground shapes are unchanged.
    func testR1ComingBackToTheForegroundTrimsTheTail() {
        var phone = Phone(count: 8, index: 3, tracks: (0..<8).map(track))
        phone.tail.sceneEnteredBackground()
        phone.queueTailThenSuspend(next: 4)
        phone.tail.sceneBecameActive()
        let step = phone.tail.observe(entryID: "e3", entrySongID: "s3", queueIndex: 3, generation: 7, appNextSongID: "s4",
                                      boundaryWorkArmed: false, uptime: 10)
        XCTAssertEqual(step, .trim(.foreground))
    }

    // MARK: - R3

    @MainActor
    private func session() async -> (DJBreakSession, DJPresentationStore) {
        let config = StationConfiguration(commentary: .frequent)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: ClaimVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let dj = DJPresentationStore()
        let s = DJBreakSession(preparer: preparer, station: station, dj: dj, seed: 1, hour: { 14 })
        await s.start()
        await s.queueStarted(djTracks(8))
        return (s, dj)
    }

    /// The claim: a song with no duration. Expected: a break, or a logged skip. The app's own order
    /// (`PlayerView.onSongStarted` then the boundary) is replayed, and the whole log is checked.
    @MainActor
    func testR3ANilDurationSongIsAReportedSkipAndNeverSilent() async throws {
        let (s, dj) = await session()
        XCTAssertEqual(s.plannedBoundaries.first, 0, "a break was planned after song 0")
        var log: [String] = []
        var engine = PlaybackEngine()
        engine.apply(.queueStarted(tracks: (0..<8).map(track), startIndex: 0, station: nil))
        engine.apply(.playbackConfirmed)

        // Song 0 starts with no catalog duration.
        engine.apply(.songStarted(duration: nil, seekable: true))
        let skip = try XCTUnwrap(PlaybackLog.songStartSkipReason(duration: nil), "claim: this used to be nothing at all")
        log.append(PlaybackLog.breakSkipped(after: 0, reason: skip))
        s.songStartedWithoutDuration(index: 0)
        XCTAssertFalse(engine.snapshot.canSeek, "no duration: no scrubber either")
        XCTAssertEqual(engine.snapshot.transport, .playing, "a missed break is not a stuck pause")
        XCTAssertEqual(dj.studioState, .idle, "nothing prepared, nothing shown as coming up")

        // Its natural end: no break, music continues, and the boundary does not log it again.
        let handed = await s.naturalBoundary(afterTrack: 0)
        XCTAssertNil(handed)
        if let again = PlaybackLog.boundarySkipToLog(s.lastNoBreak) { log.append(PlaybackLog.breakSkipped(after: 0, reason: again)) }
        engine.apply(.naturalBoundary(nextIndex: 1))
        XCTAssertEqual(engine.snapshot.nowPlaying?.id, "t1", "the show goes on")

        XCTAssertEqual(log, ["break skipped after=0 reason=durationUnknown"], "exactly one reported skip for the missed break")
        XCTAssertEqual(s.lastNoBreak?.reason, .durationUnknown)
    }

    /// The song after a no-duration song is not affected, and its planned break airs.
    @MainActor
    func testR3TheNextPlannedBreakStillAirsAndIsLoggedAsNoSkip() async throws {
        let (s, dj) = await session()
        s.songStartedWithoutDuration(index: 0)
        _ = await s.naturalBoundary(afterTrack: 0)
        for k in 1...2 {
            await s.songStarted(index: k, remaining: .seconds(180))
            let none = await s.naturalBoundary(afterTrack: k)
            XCTAssertNil(none)
            XCTAssertEqual(PlaybackLog.boundarySkipToLog(s.lastNoBreak), .notPlanned, "an ordinary unplanned boundary keeps its own reason")
        }
        XCTAssertNil(PlaybackLog.songStartSkipReason(duration: 180), "a song with a duration logs no start skip")
        await s.songStarted(index: 3, remaining: .seconds(180))
        for _ in 0..<500 { if case .ready = dj.studioState { break }; try? await Task.sleep(for: .milliseconds(10)) }
        guard case .ready = dj.studioState else { return XCTFail("song 3's break is ready") }
        let handed = await s.naturalBoundary(afterTrack: 3)
        XCTAssertNotNil(handed, "a break airs after the next song with a duration")
    }
}
