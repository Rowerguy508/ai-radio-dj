import XCTest
@testable import AeroDJCore

/// #145 (-Atlas): a song tap whose start is deferred by a call, route or system hold.
///
/// `MusicKitService.startTrack` loads the new MusicKit queue, arms a deferred start, and
/// throws `LoadedButDeferredStart.onHold` (`HeldStartPolicy.deferAndReport`).
/// `TapPlaySequence.run` must schedule the new queue's break prep, not release back to the
/// old plan. When the hold ends, `songStarted(index: 0)` is for the new queue.
///
/// Also pins that recognition is by type, never by comparing the `.onHold` banner text:
/// a copy edit of that banner must not bring the bug back.
@MainActor
final class HeldTapOldQueueTests: XCTestCase {

    private struct PacedVoice: VoiceProvider {
        func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
            VoiceArtifact(data: Data(text.utf8), durationSeconds: 0.01, billableUnits: 0,
                          provider: "device", cacheKey: nil)
        }
    }

    private func tracks(_ prefix: String, _ n: Int) -> [DJTrack] {
        (0..<n).map { DJTrack(id: "\(prefix)\($0)", title: "T\($0)", artist: "A\($0)") }
    }

    private func session(requestedIntegrations: Set<StationIntegration> = []) async -> DJBreakSession {
        let config = StationConfiguration(commentary: .frequent, requestedIntegrations: requestedIntegrations)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: PacedVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(),
                                     seed: 1, hour: { 14 })
        await session.start()
        return session
    }

    /// The live tap order (`MusicSearch.live`, `StationQueuePlayer.start`) with the live predicate.
    private func heldTap(_ session: DJBreakSession, _ queue: [DJTrack],
                         briefing: NarrationHandoff? = nil, sources: [ConnectionItem] = []) async {
        do {
            _ = try await TapPlaySequence.run(
                reserve: { session.reserveQueueSetup() },
                play: { throw LoadedButDeferredStart.onHold },
                scheduleBreakPrep: { session.beginQueueInBackground($0, queue, briefing: briefing, sources: sources) },
                release: { session.releaseQueueSetup($0) },
                loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
            XCTFail("a held start reports through the throw")
        } catch LoadedButDeferredStart.onHold {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    /// Old queue active -> user taps a song during a hold -> new queue loaded and deferred ->
    /// the hold ends and song 0 of the new queue starts. The session must not be on the old queue.
    func testDeferredTapStartIsNotEvaluatedAgainstTheOldQueue() async throws {
        let session = await session()
        let old = tracks("old", 6)
        await session.queueStarted(old)
        XCTAssertFalse(session.plannedBoundaries.isEmpty, "precondition: the old queue has planned breaks")
        let new = tracks("new", 6)
        await heldTap(session, new)
        await settle()
        await session.songStarted(index: 0, remaining: .seconds(180))
        XCTAssertNotEqual(session.testQueueTrackIDs, old.map(\.id),
                          "the new song 0 was evaluated against the old queue's plan (#145)")
        XCTAssertEqual(session.testQueueTrackIDs, new.map(\.id),
                       "the deferred-but-loaded queue is the one the DJ plans for")
        await session.stop()
    }

    /// Same sequence with a personal cue in the old queue's briefing: nothing from the old
    /// queue's personal context may remain planned for the new song.
    func testDeferredTapStartDoesNotCarryTheOldQueuesPersonalCue() async throws {
        let itemID = UUID()
        let cue = NarrationCue(
            id: UUID(), order: 0, group: 0, kind: .upcomingEvent, text: "Standup at 10",
            estimatedSeconds: 2, maxSeconds: 4, sourceItemID: itemID, source: .calendar, provenance: "cal")
        let handoff = NarrationHandoff(cues: [cue], maxSpokenSeconds: 150, experienceSeconds: 300)
        let item = ConnectionItem(id: itemID, integration: .calendar, title: "Standup",
                                  state: .approved, sensitivity: .medium)
        let session = await session(requestedIntegrations: [.calendar])
        await session.queueStarted(tracks("old", 8), briefing: handoff, sources: [item])
        XCTAssertTrue(session.testPlannedSourceItemIDs.contains(itemID), "precondition: the old queue plans the cue")
        await heldTap(session, tracks("new", 6))
        await settle()
        await session.songStarted(index: 0, remaining: .seconds(180))
        XCTAssertFalse(session.testPlannedSourceItemIDs.contains(itemID),
                       "the new song would be narrated with the old queue's personal cue (#145)")
        await session.stop()
    }

    /// The live predicate must not treat an unrelated error as a held start just because its
    /// message equals the `.onHold` banner. A string-match implementation fails this test.
    func testLoadedButDeferredIsNotAStringMatchOnTheOnHoldCopy() {
        let onHoldCopy = PlaybackFailureCopy.message(for: .onHold)
        struct SameWordsDifferentCase: LocalizedError {
            let text: String
            var errorDescription: String? { text }
        }
        let copycat = SameWordsDifferentCase(text: onHoldCopy)
        XCTAssertEqual(copycat.localizedDescription, onHoldCopy)
        XCTAssertFalse(LoadedButDeferredStart.isLoadedButDeferred(copycat),
                       "an unrelated error with the same banner is not a held start")
        XCTAssertTrue(LoadedButDeferredStart.isLoadedButDeferred(LoadedButDeferredStart.onHold),
                      "the typed .onHold case is a held start")
        XCTAssertEqual(LoadedButDeferredStart.onHold.localizedDescription, onHoldCopy,
                       "the user-visible .onHold copy is unchanged")
    }
}
