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

    /// Take checks consent only (`DJBreakPreparation.takeBreak`), not the age store. A cloud break
    /// prepared while the answer was yes still plays after `clear()` unless the reset tells the
    /// session. Consent stays accepted here, matching the app's separate consent closure.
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

private final class AccessCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var calls: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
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
