import XCTest
@testable import AeroDJCore

/// #145 edge, Atlas's B1 on the break-session replay: a withdrawal during the failed tap (or between
/// the held and failed taps) must not come back when the held queue is replayed. Repro by Atlas.
/// Linux green is not device evidence.
@MainActor
final class BreakSessionReplayConsentTests: XCTestCase {
    private struct PV: VoiceProvider {
        func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
            VoiceArtifact(data: Data(text.utf8), durationSeconds: 0.01, billableUnits: 0, provider: "device", cacheKey: nil)
        }
    }
    private struct Fail: Error {}
    private func tracks(_ p: String, _ n: Int) -> [DJTrack] { (0..<n).map { DJTrack(id: "\(p)\($0)", title: "T", artist: "A") } }
    private func make(_ ids: @escaping @MainActor () -> [String]) async -> (DJBreakSession, StationConfigurationModel) {
        let config = StationConfiguration(commentary: .frequent, requestedIntegrations: [.calendar])
        let station = StationConfigurationModel(store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))), consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: PV(), voice: djVoice)], budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let s = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        s.loadedQueueTrackIDs = ids
        await s.start()
        return (s, station)
    }
    /// Consent withdrawn during the failed tap C, B still loaded: B's replay must not narrate it.
    func testWithdrawalDuringFailedTapThenReplay() async throws {
        let itemID = UUID()
        let cue = NarrationCue(id: UUID(), order: 0, group: 0, kind: .upcomingEvent, text: "Standup at 10", estimatedSeconds: 2, maxSeconds: 4, sourceItemID: itemID, source: .calendar, provenance: "cal")
        let handoff = NarrationHandoff(cues: [cue], maxSpokenSeconds: 150, experienceSeconds: 300)
        let item = ConnectionItem(id: itemID, integration: .calendar, title: "Standup", state: .approved, sensitivity: .medium)
        let held = tracks("held", 6)
        let (s, station) = await make({ held.map(\.id) })
        await s.queueStarted(tracks("old", 6))
        var once = true
        s.testBeforeQueueStarted = { if once { once = false; try? await Task.sleep(for: .seconds(2)) } }
        // held tap B
        do {
            _ = try await TapPlaySequence.run(reserve: { s.reserveQueueSetup() },
                play: { throw LoadedButDeferredStart.onHold },
                scheduleBreakPrep: { s.beginQueueInBackground($0, held, briefing: handoff, sources: [item]) },
                release: { s.releaseQueueSetup($0) }, loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
        } catch LoadedButDeferredStart.onHold {}
        // failed tap C with a withdrawal during play
        do {
            _ = try await TapPlaySequence.run(reserve: { s.reserveQueueSetup() },
                play: {
                    await station.setIntegration(.calendar, requested: false)
                    for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)) }
                    throw Fail()
                },
                scheduleBreakPrep: { s.beginQueueInBackground($0, self.tracks("c", 3)) },
                release: { s.releaseQueueSetup($0) }, loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
        } catch is Fail {}
        for _ in 0..<400 { if !s.testQueueSetupPending { break }; try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(s.testQueueTrackIDs, held.map(\.id), "precondition: replayed")
        XCTAssertTrue(s.testBriefingIsNil, "withdrawn calendar must not come back in the replay")
        XCTAssertFalse(s.testPlannedSourceItemIDs.contains(itemID))
        await s.stop()
    }
}
