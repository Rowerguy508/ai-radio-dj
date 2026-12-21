import XCTest
@testable import AeroDJCore

/// #145 edge (Echo, #726): a held tap B (`LoadedButDeferredStart.onHold`: B's queue is loaded in
/// MusicKit and its break prep is kept) followed right away by a failed tap C. C's reservation
/// cancels B's unfinished setup, and C's release then put the session back on the OLD plan while
/// MusicKit still had B loaded. The session must follow what MusicKit actually has loaded
/// (`DJBreakSession.loadedQueueTrackIDs`, wired in the app to `MusicKitService.queue`). -Fry
///
/// Linux green is not device evidence.
@MainActor
final class BreakSessionFollowsLoadedQueueTests: XCTestCase {
    private struct PacedVoice: VoiceProvider {
        func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
            VoiceArtifact(data: Data(text.utf8), durationSeconds: 0.01, billableUnits: 0,
                          provider: "device", cacheKey: nil)
        }
    }

    private struct PlayFailed: Error {}

    /// Opens once; every waiter after that passes at once.
    @MainActor private final class Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            let w = waiters
            waiters = []
            w.forEach { $0.resume() }
        }
    }

    /// Stands in for `MusicKitService.queue` (the app's loaded queue).
    @MainActor private final class Loaded {
        var ids: [String] = []
    }

    private func tracks(_ prefix: String, _ n: Int) -> [DJTrack] {
        (0..<n).map { DJTrack(id: "\(prefix)\($0)", title: "T\($0)", artist: "A\($0)") }
    }

    private func session(loaded: Loaded?) async -> DJBreakSession {
        let config = StationConfiguration(commentary: .frequent)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: PacedVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", cadence: config.cadence())
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(),
                                     seed: 1, hour: { 14 })
        if let loaded { session.loadedQueueTrackIDs = { loaded.ids } }
        await session.start()
        return session
    }

    /// Hangs the NEXT `queueStarted` only (the held tap's setup), until `gate` opens.
    private func hangNextSetup(_ session: DJBreakSession, _ gate: Gate) {
        var once = true
        session.testBeforeQueueStarted = {
            guard once else { return }
            once = false
            await gate.wait()
        }
    }

    /// The live tap order with the live predicate. `play` mirrors `MusicKitService.play`.
    private func tap(_ session: DJBreakSession, _ queue: [DJTrack],
                     play: @MainActor () async throws -> Void) async throws {
        _ = try await TapPlaySequence.run(
            reserve: { session.reserveQueueSetup() },
            play: play,
            scheduleBreakPrep: { session.beginQueueInBackground($0, queue) },
            release: { session.releaseQueueSetup($0) },
            loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
    }

    /// Tap B during a hold: MusicKit loads B, then the start is deferred.
    private func heldTap(_ session: DJBreakSession, _ queue: [DJTrack], loaded: Loaded?) async {
        do {
            try await tap(session, queue) {
                loaded?.ids = queue.map(\.id)
                throw LoadedButDeferredStart.onHold
            }
            XCTFail("a held start reports through the throw")
        } catch LoadedButDeferredStart.onHold {
        } catch { XCTFail("unexpected \(error)") }
    }

    /// Tap C fails for real. `loadsFirst`: MusicKit replaced the queue with C before failing.
    private func failedTap(_ session: DJBreakSession, _ queue: [DJTrack], loaded: Loaded?, loadsFirst: Bool) async {
        do {
            try await tap(session, queue) {
                if loadsFirst { loaded?.ids = queue.map(\.id) }
                throw PlayFailed()
            }
            XCTFail("a failed play rethrows")
        } catch is PlayFailed {
        } catch { XCTFail("unexpected \(error)") }
    }

    private func waitUntilSettled(_ session: DJBreakSession) async {
        for _ in 0..<200 {
            if !session.testQueueSetupPending { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(100))
    }

    // MARK: The edge

    func testHeldTapThenFailedTapKeepsTheHeldQueueWhileMusicKitStillHasIt() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6), failed = tracks("failed", 5)
        await session.queueStarted(old)
        loaded.ids = old.map(\.id)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        await failedTap(session, failed, loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(loaded.ids, held.map(\.id), "precondition: MusicKit still has the held queue")
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id),
                       "the DJ plan follows the loaded held queue, not the old plan")
        await session.songStarted(index: 0, remaining: .seconds(180))
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    /// The held queue's song start arriving while its setup is redone is replayed for it.
    func testASongStartAfterTheRestoreIsForTheHeldQueue() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        await session.songStarted(index: 0, remaining: .seconds(180))   // the hold ends right away
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    /// A station queue grows after the tap (#454 appends): the loaded queue still starts with
    /// the held tap's tracks, so it is still the held queue.
    func testAGrownStationQueueStillCountsAsTheHeldQueue() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 3)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        loaded.ids += ["appended0", "appended1"]
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    func testFailedTapAfterMusicKitReplacedTheHeldQueueDoesNotBringTheHeldPlanBack() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6), failed = tracks("failed", 5)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        await failedTap(session, failed, loaded: loaded, loadsFirst: true)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(loaded.ids, failed.map(\.id), "precondition: C's partial load replaced B")
        XCTAssertNotEqual(session.testQueueTrackIDs, held.map(\.id), "B is no longer loaded: its plan is not restored")
        // A failed start keeps the plan a plain failed tap keeps (unchanged).
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        XCTAssertFalse(session.testQueueSetupPending)
        await session.stop()
    }

    func testCSupersededByANewerTapDFollowsD() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6), newer = tracks("newer", 4)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        do {
            try await tap(session, tracks("failed", 5)) {
                // D is tapped while C's play is in flight, and D starts.
                try await self.tap(session, newer) { loaded.ids = newer.map(\.id) }
                throw PlayFailed()
            }
            XCTFail("C rethrows")
        } catch is PlayFailed {
        } catch { XCTFail("unexpected \(error)") }
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, newer.map(\.id), "the newest tap wins")
        await session.stop()
    }

    /// D also fails before loading anything: MusicKit still has B, so B's plan comes back.
    func testCAndThenDFailingWithTheHeldQueueStillLoadedFollowB() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        await failedTap(session, tracks("c", 5), loaded: loaded, loadsFirst: false)
        await failedTap(session, tracks("d", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    func testFailedTapWithNothingLoadedKeepsTheOldPlanUnchanged() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6), held = tracks("held", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        loaded.ids = []   // nothing loaded in MusicKit
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        XCTAssertFalse(session.testQueueSetupPending)
        await session.stop()
    }

    /// Not wired (no loaded-queue source): exactly the behavior before this change.
    func testWithoutALoadedQueueSourceTheOldPlanIsKept() async {
        let session = await session(loaded: nil)
        let old = tracks("old", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, tracks("held", 6), loaded: nil)
        await failedTap(session, tracks("failed", 5), loaded: nil, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    /// The user left (skip or stop path) between B and C: nothing is restored.
    func testACancelBetweenTheHeldTapAndTheFailedTapRestoresNothing() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, tracks("held", 6), loaded: loaded)
        session.cancelBackgroundQueueSetup()
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    /// The held queue's hold ends while C's play is in flight: B's song 0 starts and is held for
    /// C's reservation. C fails with B still loaded: that start is replayed for B's plan.
    func testASongStartDuringTheFailedTapIsReplayedForTheHeldQueue() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let held = tracks("held", 6)
        await session.queueStarted(tracks("old", 6))
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        session.testLastSongStartRemaining = nil
        do {
            try await tap(session, tracks("failed", 5)) {
                await session.songStarted(index: 0, remaining: .seconds(170))
                throw PlayFailed()
            }
            XCTFail("C rethrows")
        } catch is PlayFailed {
        } catch { XCTFail("unexpected \(error)") }
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        XCTAssertNil(session.testHeldSongStartIndex, "the held start was replayed")
        XCTAssertNotNil(session.testLastSongStartRemaining, "the held start was evaluated against the held queue")
        await session.stop()
    }

    /// The user left (stop or skip path) while C's play was in flight: a later failed tap D,
    /// with B still loaded, does not bring B's plan back.
    func testACancelDuringTheFailedTapForgetsTheHeldQueue() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, tracks("held", 6), loaded: loaded)
        do {
            try await tap(session, tracks("c", 5)) {
                session.cancelBackgroundQueueSetup()
                throw PlayFailed()
            }
            XCTFail("C rethrows")
        } catch is PlayFailed {
        } catch { XCTFail("unexpected \(error)") }
        await failedTap(session, tracks("d", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    // MARK: Which loaded queue counts as the held one (Atlas's nit 3)

    /// Held B, failed C that loaded nothing new, and MusicKit reporting `loadedIDs`.
    private func heldThenFailed(held: [DJTrack], loadedIDs: [String]) async -> (DJBreakSession, [DJTrack]) {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6)
        await session.queueStarted(old)
        let gate = Gate()
        hangNextSetup(session, gate)
        await heldTap(session, held, loaded: loaded)
        loaded.ids = loadedIDs
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        gate.release()
        await waitUntilSettled(session)
        return (session, old)
    }

    func testALoadedQueueThatDivergesAfterTheFirstSongIsNotTheHeldQueue() async {
        let held = tracks("held", 4)
        let (session, old) = await heldThenFailed(held: held, loadedIDs: ["held0", "other1", "held2", "held3"])
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    func testALoadedQueueThatDivergesAtTheLastSongIsNotTheHeldQueue() async {
        let held = tracks("held", 4)
        let (session, old) = await heldThenFailed(held: held, loadedIDs: ["held0", "held1", "held2", "other3"])
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    func testALoadedQueueShorterThanTheHeldQueueIsNotTheHeldQueue() async {
        let held = tracks("held", 4)
        let (session, old) = await heldThenFailed(held: held, loadedIDs: ["held0", "held1"])
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    func testAnEmptyHeldQueueIsNeverReplayed() async {
        let (session, old) = await heldThenFailed(held: [], loadedIDs: [])
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        let (session2, old2) = await heldThenFailed(held: [], loadedIDs: ["x0"])
        XCTAssertEqual(session2.testQueueTrackIDs, old2.map(\.id))
        await session.stop()
        await session2.stop()
    }

    func testDuplicatedIdsMustMatchInOrderAndCount() async {
        let x = DJTrack(id: "x", title: "X", artist: "A"), y = DJTrack(id: "y", title: "Y", artist: "A")
        let held = [x, x, y]
        let (session, old) = await heldThenFailed(held: held, loadedIDs: ["x", "y", "z"])
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id), "one x fewer is a different queue")
        await session.stop()
        let (session2, _) = await heldThenFailed(held: held, loadedIDs: ["x", "x", "y", "z"])
        XCTAssertEqual(session2.testQueueTrackIDs, ["x", "x", "y"], "the held queue with a refill behind it")
        await session2.stop()
    }

    // MARK: Unchanged cases

    func testAPlainSingleFailedTapStillKeepsTheOldPlan() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let old = tracks("old", 6)
        await session.queueStarted(old)
        loaded.ids = old.map(\.id)
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        XCTAssertFalse(session.testQueueSetupPending)
        await failedTap(session, tracks("failed2", 5), loaded: loaded, loadsFirst: true)
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, old.map(\.id))
        await session.stop()
    }

    /// A finished held setup is already the plan; a later failed tap keeps it.
    func testAHeldTapWhoseSetupFinishedIsKeptByALaterFailedTap() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let held = tracks("held", 6)
        await session.queueStarted(tracks("old", 6))
        await heldTap(session, held, loaded: loaded)
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await failedTap(session, tracks("failed", 5), loaded: loaded, loadsFirst: false)
        await waitUntilSettled(session)
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    func testAHeldTapAloneStillPlansTheHeldQueue() async {
        let loaded = Loaded()
        let session = await session(loaded: loaded)
        let held = tracks("held", 6)
        await session.queueStarted(tracks("old", 6))
        await heldTap(session, held, loaded: loaded)
        await waitUntilSettled(session)
        await session.songStarted(index: 0, remaining: .seconds(180))
        XCTAssertEqual(session.testQueueTrackIDs, held.map(\.id))
        await session.stop()
    }

    // MARK: App wiring

    /// The app target does not build on Linux. The live session reads the loaded queue from
    /// `MusicKitService.queue`, the queue `play` replaces before it starts the first song.
    func testTheLiveSessionReadsTheLoadedQueueFromMusicKitService() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/AppDependencies.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("djSession.loadedQueueTrackIDs = { MusicKitService.shared.queue.map(\\.id) }"))
    }
}
