import XCTest
@testable import AeroDJCore

// MARK: Sentinel's #410 n4: the Settings row is the purge-all's app caller

final class PersonalDataResetTests: XCTestCase {
    private final class CountingReset: PersonalNarrationResetting, @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        var calls: Int { lock.withLock { n } }
        func purgeAllPersonalNarration() async { lock.withLock { n += 1 } }
    }

    func testTheRowRunsThePurgeAllOnce() async {
        let reset = CountingReset()
        await PersonalDataReset.run(reset, age: PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage()))
        XCTAssertEqual(reset.calls, 1)
    }

    /// Through the production purger: personal clips go, generic clips stay, and the `.all`
    /// listeners run (location is withdrawn).
    func testTheProductionPurgerDeletesPersonalClipsAndWithdrawsLocation() async {
        let cache = InMemoryAudioCache()
        await cache.store(CachedAudio(data: Data([1]), seconds: 1, providerID: "device", voiceID: "v",
                                      sourceItemIDs: [UUID()]), for: "personal")
        await cache.store(CachedAudio(data: Data([2]), seconds: 1, providerID: "device", voiceID: "v"), for: "generic")
        let feed = NarrationPurgeFeed()
        let store = LocalAreaStore.inMemory()
        store.chooseManual("Saint Paul, MN")
        let listening = store.listen(to: feed)
        defer { listening.cancel() }
        await PersonalDataReset.run(NarrationPurger(cache: cache, preparer: nil, revocations: NarrationRevocations(),
                                                    feed: feed),
                                    age: PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage()))
        for _ in 0..<500 where store.consent != .declined { await Task.yield() }
        let personal = await cache.audio(for: "personal")
        let generic = await cache.audio(for: "generic")
        XCTAssertNil(personal)
        XCTAssertNotNil(generic, "generic clips are not personal data")
        XCTAssertEqual(store.consent, .declined, "the purge-all reached the location store")
        XCTAssertNil(store.manualPlace)
    }

    func testTheCopySaysWhatGoesAndWhatStays() {
        XCTAssertEqual(PersonalDataReset.title, "Delete DJ clips, ratings and location")
        XCTAssertEqual(PersonalDataReset.message, "Deletes the DJ's spoken clips and planned breaks that mention your calendar, notes or shared items, the cloud-voice clips of your library songs and station names, your song ratings, your saved location and saved news headlines. It doesn't delete the shared items themselves, your review choices, play history or search text. Your stations and settings stay.")
        XCTAssertTrue(PersonalDataReset.message.contains("song ratings"))
        XCTAssertTrue(PersonalDataReset.message.contains("cloud-voice clips of your library songs and station names"))
        XCTAssertTrue(PersonalDataReset.message.contains("saved location"))
        XCTAssertFalse(PersonalDataReset.title.contains("my DJ data"), "owner: the row names only what it clears")
        XCTAssertTrue(PersonalDataReset.message.contains("Your stations and settings stay."))
        XCTAssertTrue(PersonalDataReset.footer.contains("can't be undone"))
    }

    /// A stored yes is removed by the reset, and the cloud voice stays off afterwards.
    func testResetClearsTheStoredAgeAnswer() async {
        let storage = InMemoryPaidVoiceAgeStorage()
        let age = PaidVoiceAgeStore(storage: storage)
        age.record(isAdult: true)
        XCTAssertEqual(storage.readAnswer(), "yes")
        XCTAssertTrue(PaidVoiceAgeGate.allowsCloudVoice(age))
        let reset = CountingReset()
        await PersonalDataReset.run(reset, age: age)
        XCTAssertEqual(reset.calls, 1, "the purge-all still runs")
        XCTAssertNil(storage.readAnswer(), "the stored 18+ answer is cleared")
        XCTAssertEqual(age.answer, .unanswered)
        XCTAssertFalse(PaidVoiceAgeGate.allowsCloudVoice(age))
        let renderer = VoiceRenderer(routes: [], budget: VoiceBudget(dailyCapMicrodollars: 0),
                                     cache: InMemoryAudioCache())
            .gated(by: CloudVoiceConsentStore.inMemory(.accepted), age: age)
        XCTAssertEqual(renderer.cloudScope(), .noLines)
    }

    /// A ready cloud break is dropped when the reset clears the answer and tells the session.
    /// Consent stays accepted, matching the app's separate consent closure.
    @MainActor
    func testResetDropsAPreparedCloudBreakAndNotifiesAccess() async {
        let storage = InMemoryPaidVoiceAgeStorage()
        let age = PaidVoiceAgeStore(storage: storage)
        age.record(isAdult: true)
        let cloud = DJFakeVoice(id: "cloud")
        let renderer = VoiceRenderer(
            routes: [VoiceRoute(providerID: "cloud", provider: cloud, voice: djVoice, leavesDevice: true),
                     VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
            budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(),
            cloudScope: { PaidVoiceAgeGate.allowsCloudVoice(age) ? .transitionsOnly : .noLines })
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", talkOverEnabled: { false },
                                       cloudVoiceConsent: { true }, age: age,
                                       now: { Date(timeIntervalSince1970: 1_000_000) },
                                       sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
        let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Line of break 0.",
                               estimatedSeconds: 3, maxSeconds: 20, sourceItemID: nil, source: nil, provenance: nil)
        await preparer.prepare(DJBreak(afterTrack: 0, cues: [cue], attributions: [cue.id: .presenter]),
                               deadline: .seconds(10), onDeviceOnly: false)
        let ready = await readyBreak(preparer, 0)
        guard case .ready(let prepared) = ready else { return XCTFail("break should prepare: \(String(describing: ready))") }
        XCTAssertEqual(prepared.clips.map(\.audio.providerID), ["cloud"])
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: StationConfiguration(commentary: .frequent)))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        let calls = AccessCalls()
        await PersonalDataReset.run(CountingReset(), age: age, onAgeCleared: {
            calls.bump()
            await session.paidVoiceAccessChanged()
        })
        XCTAssertEqual(calls.calls, 1)
        let taken = await preparer.takeBreak(afterTrack: 0)
        if case .ready(let played) = taken {
            XCTAssertFalse(played.clips.contains { $0.audio.providerID == "cloud" }, "a prepared cloud break played after the reset")
        } else {
            XCTAssertEqual(taken, .skipped(.paidVoiceRevoked))
        }
    }

    /// A cloud render still in flight when Delete runs is not stored as a cloud break when it
    /// finishes. Consent stays accepted. The held provider is inside the cloud call, so the route
    /// was already chosen before the answer is cleared.
    @MainActor
    func testResetRevokesACloudRenderThatFinishesAfterTheAgeIsCleared() async {
        let storage = InMemoryPaidVoiceAgeStorage()
        let age = PaidVoiceAgeStore(storage: storage)
        age.record(isAdult: true)
        let cloud = HeldVoice()
        let renderer = VoiceRenderer(
            routes: [VoiceRoute(providerID: "cloud", provider: cloud, voice: djVoice, leavesDevice: true),
                     VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
            budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(),
            cloudScope: { .transitionsOnly })
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", talkOverEnabled: { false },
                                       cloudVoiceConsent: { true }, age: age,
                                       now: { Date(timeIntervalSince1970: 1_000_000) },
                                       sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
        await preparer.prepare(presenterAgeBreak(0), deadline: .seconds(10), onDeviceOnly: false)
        for _ in 0..<500 where !cloud.hasEntered() { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(cloud.hasEntered(), "the cloud render should be held")
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: StationConfiguration(commentary: .frequent)))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
        await PersonalDataReset.run(CountingReset(), age: age, onAgeCleared: {
            await session.paidVoiceAccessChanged()
        })
        cloud.releaseHold()
        let finished = await readyBreak(preparer, 0)
        XCTAssertEqual(finished, .skipped(.paidVoiceRevoked), "a late cloud render was stored after the reset")
        let taken = await preparer.takeBreak(afterTrack: 0)
        XCTAssertEqual(taken, .skipped(.paidVoiceRevoked))
        if case .ready(let played) = taken {
            XCTAssertFalse(played.clips.contains { $0.audio.providerID == "cloud" })
        }
    }

    /// A cloud break that finished while the answer was yes is refused at the take after the
    /// answer is cleared, even when nothing called the access hook.
    func testTakeRefusesAReadyCloudBreakAfterTheAgeIsClearedWithoutTheHook() async {
        let storage = InMemoryPaidVoiceAgeStorage()
        let age = PaidVoiceAgeStore(storage: storage)
        age.record(isAdult: true)
        let renderer = VoiceRenderer(
            routes: [VoiceRoute(providerID: "cloud", provider: DJFakeVoice(id: "cloud"), voice: djVoice, leavesDevice: true),
                     VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
            budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(),
            cloudScope: { .transitionsOnly })
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", talkOverEnabled: { false },
                                       cloudVoiceConsent: { true }, age: age,
                                       now: { Date(timeIntervalSince1970: 1_000_000) },
                                       sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
        await preparer.prepare(presenterAgeBreak(0), deadline: .seconds(10), onDeviceOnly: false)
        let ready = await readyBreak(preparer, 0)
        guard case .ready(let prepared) = ready else { return XCTFail("break should prepare: \(String(describing: ready))") }
        XCTAssertEqual(prepared.clips.map(\.audio.providerID), ["cloud"])
        age.clear()
        let taken = await preparer.takeBreak(afterTrack: 0)
        XCTAssertEqual(taken, .skipped(.paidVoiceRevoked))
        if case .ready(let played) = taken {
            XCTAssertFalse(played.clips.contains { $0.audio.providerID == "cloud" }, "take played a cloud break after the answer was cleared")
        }
    }

    /// A cloud intro staged while the answer was yes does not air after the answer is cleared,
    /// even when nothing called the access hook. The boundary checks on its own.
    @MainActor
    func testStagedCloudIntroDoesNotAirAfterTheAgeIsCleared() async {
        let age = PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage())
        age.record(isAdult: true)
        let session = await stagedIntroSession(age: age)
        let intro = stagedIntro(providerID: "cloud")
        XCTAssertEqual(intro.clips.map(\.audio.providerID), ["cloud"])
        session.stageStationIntro(intro)
        age.clear()
        let aired = await session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        if let aired {
            XCTAssertFalse(aired.clips.contains { $0.audio.providerID == "cloud" }, "a staged cloud intro aired after the age was cleared")
        } else {
            XCTAssertTrue(session.testReportedSkips.contains { $0 == (StationIntro.afterTrack, .paidVoiceRevoked) })
        }
    }

    /// Delete clears the answer while the boundary is suspended inside the intro skip,
    /// after the first check and before the intro would air. The post-await check refuses it.
    @MainActor
    func testStagedCloudIntroDoesNotAirWhenTheAgeIsClearedDuringTheSkip() async {
        let age = PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage())
        age.record(isAdult: true)
        let session = await stagedIntroSession(age: age)
        session.stageStationIntro(stagedIntro(providerID: "cloud"))
        let pause = IntroSkipPause()
        session.testStationIntroSkipSuspended = { await pause.suspend() }
        let run = Task { @MainActor in
            await session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        }
        for _ in 0..<500 where !pause.hasEntered() { await Task.yield() }
        XCTAssertTrue(pause.hasEntered(), "the boundary should suspend inside the intro skip")
        age.clear()
        pause.open()
        let aired = await run.value
        if let aired {
            XCTAssertFalse(aired.clips.contains { $0.audio.providerID == "cloud" }, "a staged cloud intro aired after the age was cleared during the skip")
        } else {
            XCTAssertTrue(session.testReportedSkips.contains { $0 == (StationIntro.afterTrack, .paidVoiceRevoked) })
        }
    }

    /// The same clear leaves an on-device staged intro on the air path.
    @MainActor
    func testStagedOnDeviceIntroStillAirsAfterTheAgeIsCleared() async {
        let age = PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage())
        age.record(isAdult: true)
        let session = await stagedIntroSession(age: age)
        let intro = stagedIntro(providerID: "device")
        session.stageStationIntro(intro)
        age.clear()
        let aired = await session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        XCTAssertEqual(aired?.clips.map(\.audio.providerID), ["device"])
        XCTAssertEqual(aired?.cues.map(\.text), intro.cues.map(\.text))
        XCTAssertFalse(session.testReportedSkips.contains { $0.1 == .paidVoiceRevoked })
    }

    /// Delete's access hook drops a staged cloud intro before the boundary, the same way it
    /// drops a prepared cloud break.
    @MainActor
    func testResetHookDropsAStagedCloudIntro() async {
        let age = PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage())
        age.record(isAdult: true)
        let session = await stagedIntroSession(age: age)
        session.stageStationIntro(stagedIntro(providerID: "cloud"))
        await PersonalDataReset.run(CountingReset(), age: age, onAgeCleared: {
            await session.paidVoiceAccessChanged()
        })
        XCTAssertTrue(session.testReportedSkips.contains { $0 == (StationIntro.afterTrack, .paidVoiceRevoked) })
        let aired = await session.naturalBoundary(afterTrack: 0, airStationIntro: true)
        XCTAssertNil(aired?.clips.first { $0.audio.providerID == "cloud" })
    }

    // App wiring (source checks).

    func testSettingsHasTheRowAndTheAppPassesTheProductionPurger() throws {
        let settings = try appSource("SettingsView.swift")
        XCTAssertTrue(settings.contains("PersonalDataResetSection(purger: personalDataReset, paidVoiceAge: paidVoiceAge,\n                                                 onAgeCleared: onAgeCleared)"))
        let section = try body(settings, "struct PersonalDataResetSection: View {")
        XCTAssertTrue(section.contains("confirmationDialog("), "one tap never deletes: it confirms first")
        XCTAssertTrue(section.contains("await PersonalDataReset.run(purger, age: paidVoiceAge, onAgeCleared: onAgeCleared)"))
        XCTAssertTrue(section.contains("role: .destructive"))
        let list = try appSource("StationListView.swift")
        XCTAssertTrue(list.contains("personalDataReset: dependencies.purger"))
        XCTAssertTrue(list.contains("paidVoiceAge: dependencies.paidVoiceAge"))
        XCTAssertTrue(list.contains("await djSession.paidVoiceAccessChanged()"))
        let deps = try appSource("AppDependencies.swift")
        XCTAssertTrue(deps.contains("let purger: NarrationPurger"))
        XCTAssertTrue(deps.contains("let paidVoiceAge: PaidVoiceAgeStore"))
        XCTAssertTrue(deps.contains("localFacts: localFacts,\n            purger: purger,\n            paidVoiceAge: PaidVoiceAgeStore.live)"),
                      "live hands its purger and the age store to the app")
        XCTAssertTrue(deps.contains("in the test station\n            purger: purger,\n            paidVoiceAge: PaidVoiceAgeStore.live)"),
                      "and so does the test station")
    }
}

private func presenterAgeBreak(_ k: Int) -> DJBreak {
    let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Line of break \(k).",
                           estimatedSeconds: 3, maxSeconds: 20, sourceItemID: nil, source: nil, provenance: nil)
    return DJBreak(afterTrack: k, cues: [cue], attributions: [cue.id: .presenter])
}

/// Parks `skipPlannedBreakForStationIntro` until `open`, so a test can clear the age there.
private final class IntroSkipPause: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hasEntered() -> Bool { lock.withLock { entered } }

    func suspend() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                entered = true
                if opened { return true }
                waiter = cont
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func open() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            opened = true
            let cont = waiter
            waiter = nil
            return cont
        }
        cont?.resume()
    }
}

/// Cloud provider that blocks inside `synthesize` until `releaseHold`.
private final class HeldVoice: VoiceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var entered = false

    func hasEntered() -> Bool { lock.withLock { entered } }

    func releaseHold() {
        lock.lock()
        released = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            entered = true
            if released {
                lock.unlock()
                cont.resume()
                return
            }
            waiter = cont
            lock.unlock()
        }
        return VoiceArtifact(data: Data("cloud:\(text)".utf8), durationSeconds: 1, billableUnits: text.count,
                             provider: "cloud", cacheKey: nil)
    }
}

private final class AccessCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var calls: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

@MainActor
private func stagedIntroSession(age: PaidVoiceAgeStore) async -> DJBreakSession {
    let renderer = VoiceRenderer(
        routes: [VoiceRoute(providerID: "cloud", provider: DJFakeVoice(id: "cloud"), voice: djVoice, leavesDevice: true),
                 VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
        budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(),
        cloudScope: { .transitionsOnly })
    let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s", talkOverEnabled: { false },
                                   cloudVoiceConsent: { true }, age: age,
                                   now: { Date(timeIntervalSince1970: 1_000_000) },
                                   sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
    let station = StationConfigurationModel(
        store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: StationConfiguration(commentary: .frequent)))),
        consent: StaticIntegrationConsent([:]))
    await station.load()
    return DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(), seed: 1, hour: { 14 })
}

private func stagedIntro(providerID: String) -> PreparedDJBreak {
    let cue = NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: "Morning Calm",
                           estimatedSeconds: 1, maxSeconds: 8, sourceItemID: nil, source: nil, provenance: nil)
    let clip = RenderedClip(cueID: cue.id,
                            audio: CachedAudio(data: Data([1]), seconds: 1, providerID: providerID, voiceID: "host"),
                            cacheKey: "intro", attempts: [])
    return PreparedDJBreak(afterTrack: StationIntro.afterTrack, cues: [cue], clips: [clip],
                           attributions: [cue.id: .presenter])
}

private func readyBreak(_ preparer: DJBreakPreparer, _ k: Int) async -> DJBreakOutcome? {
    for _ in 0..<500 {
        if let result = await preparer.testResult(afterTrack: k) { return result }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return nil
}

// MARK: Helpers

private func appSource(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("AeroDJ/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

/// From `marker` to the first line that closes a member at four spaces of indent.
private func body(_ source: String, _ marker: String) throws -> String {
    let start = try XCTUnwrap(source.range(of: marker), "missing \(marker)")
    let rest = source[start.lowerBound...]
    let end = try XCTUnwrap(rest.range(of: "\n    }\n") ?? rest.range(of: "\n}\n"), "no end for \(marker)")
    return String(rest[..<end.upperBound])
}
