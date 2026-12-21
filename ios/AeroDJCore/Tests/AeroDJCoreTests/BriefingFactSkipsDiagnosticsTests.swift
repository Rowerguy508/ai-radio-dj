import XCTest
@testable import AeroDJCore

// #200 (-Echo): DJBreakSession copies `plan.briefingFactSkips` into session diagnostics,
// shifted by the plan's queue offset, the same way it copies `ordinaryCapReport`.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func weather(observedAgo: TimeInterval = 60, expiresIn: TimeInterval = 20 * 60) -> BroadcastFact {
    BroadcastFact(kind: .weather,
                  payload: .weather(WeatherFact(condition: "partly cloudy", temperature: 54, unit: .fahrenheit, high: 61, low: 47)),
                  observedAt: t0.addingTimeInterval(-observedAgo), expiresAt: t0.addingTimeInterval(expiresIn),
                  attribution: .appleWeather(legalURL: nil))
}

private func briefing(updates: Int = 1) -> NarrationHandoff {
    let cues = (0..<updates).map { i in
        NarrationCue(id: UUID(), order: i + 1, group: 0, kind: .upcomingEvent, text: "Update \(i).",
                     estimatedSeconds: 2, maxSeconds: 8, sourceItemID: UUID(), source: .calendar, provenance: "p\(i)")
    }
    return NarrationHandoff(cues: cues, maxSpokenSeconds: 150, experienceSeconds: 300)
}

private final class HourBox: @unchecked Sendable {
    var value: Int
    init(_ value: Int) { self.value = value }
}

@MainActor
final class BriefingFactSkipsDiagnosticsTests: XCTestCase {
    private func session(source: (any DJBreakExtraLineSource)?,
                         hour: @escaping () -> Int = { 8 },
                         cap: Int = 45) async -> DJBreakSession {
        let config = StationConfiguration(commentary: .frequent)
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(snapshot: .init(state: .init(active: config))),
            consent: StaticIntegrationConsent([:]))
        await station.load()
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache())
        let cadence = DJCadence(maxBriefingBreakSeconds: cap)
        let preparer = DJBreakPreparer(renderer: renderer, userID: "u", stationID: "s",
                                       cadence: config.cadence(base: cadence))
        let session = DJBreakSession(preparer: preparer, station: station, dj: DJPresentationStore(),
                                     base: cadence, seed: 1, hour: hour, now: { t0 },
                                     extraLineSource: source)
        await session.start()
        return session
    }

    private func start(_ session: DJBreakSession, source: FactExtraLineSource?,
                       fact: BroadcastFact? = weather(), updates: Int = 1) async {
        source?.update(fact.map { [$0] } ?? [])
        let handoff = briefing(updates: updates)
        await session.queueStarted(djTracks(24), briefing: handoff, sources: approvedSources(handoff))
    }

    func testFreshWeatherLineCountsAreCopiedAtQueueIndices() async throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        let session = await session(source: source)
        await start(session, source: source)
        let brk = try XCTUnwrap(session.testPlannedBreaks.values.first { $0.hasBriefing })
        XCTAssertEqual(session.briefingFactSkips[brk.afterTrack]?.kept, 1)
        XCTAssertEqual(session.briefingFactSkips.count, 1)
        XCTAssertTrue(session.briefingFactSkips.keys.allSatisfy { session.testPlannedBreaks[$0]?.hasBriefing == true })
        await session.stop()
    }

    func testStaleAndOverCapCountsAreCopied() async throws {
        let stale = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        let staleSession = await session(source: stale)
        await start(staleSession, source: stale, fact: weather(observedAgo: 3600, expiresIn: 2 * 60))
        let staleBreak = try XCTUnwrap(staleSession.testPlannedBreaks.values.first { $0.hasBriefing })
        XCTAssertEqual(staleSession.briefingFactSkips[staleBreak.afterTrack]?.expired, 1)
        XCTAssertEqual(staleSession.briefingFactSkips[staleBreak.afterTrack]?.kept, 0)
        await staleSession.stop()

        let tight = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        let tightSession = await session(source: tight, cap: 12)
        await start(tightSession, source: tight)
        let tightBreak = try XCTUnwrap(tightSession.testPlannedBreaks.values.first { $0.hasBriefing })
        XCTAssertEqual(tightSession.briefingFactSkips[tightBreak.afterTrack]?.overCap, 1)
        XCTAssertTrue(tightSession.testPlannedBreaks.values.allSatisfy { $0.estimatedSeconds <= 12 })
        await tightSession.stop()
    }

    func testFlagOffAndNoSourceLeaveTheReportEmpty() async {
        let off = FactExtraLineSource(now: { t0 })   // briefingWeather defaults to the off flag
        let offSession = await session(source: off)
        await start(offSession, source: off)
        XCTAssertTrue(offSession.briefingFactSkips.isEmpty)
        XCTAssertTrue(offSession.testPlannedBreaks.values.contains { $0.hasBriefing }, "the briefing still airs")
        await offSession.stop()

        let none = await session(source: nil)
        let handoff = briefing()
        await none.queueStarted(djTracks(24), briefing: handoff, sources: approvedSources(handoff))
        XCTAssertTrue(none.briefingFactSkips.isEmpty)
        await none.stop()
    }

    func testSuffixReplanShiftsKeysByThePlanOffsetAndKeepsThePrefix() async throws {
        let hour = HourBox(8)
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        let session = await session(source: source, hour: { hour.value })
        await start(session, source: source, updates: 2)
        let first = try XCTUnwrap(session.testPlannedBreaks.values.sorted { $0.afterTrack < $1.afterTrack }
            .first { $0.hasBriefing })
        XCTAssertEqual(session.briefingFactSkips[first.afterTrack]?.kept, 1)
        let prefix = first.afterTrack

        await session.songStarted(index: prefix, remaining: .seconds(180))
        hour.value = 14
        session.timeOfDayMayHaveChanged()

        XCTAssertEqual(session.briefingFactSkips[prefix]?.kept, 1, "the kept prefix is not dropped")
        let later = session.briefingFactSkips.filter { $0.key > prefix }
        XCTAssertFalse(later.isEmpty, "the suffix briefing is reported at a shifted queue index")
        XCTAssertTrue(later.keys.allSatisfy { session.testPlannedBreaks[$0]?.hasBriefing == true })
        XCTAssertTrue(later.values.contains { $0.kept == 1 })
        XCTAssertGreaterThan(later.keys.min() ?? 0, prefix)
        await session.stop()
    }

    func testStopAndANewQueueClearThePreviousReport() async throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        let session = await session(source: source)
        await start(session, source: source)
        XCTAssertFalse(session.briefingFactSkips.isEmpty)
        await session.stop()
        XCTAssertTrue(session.briefingFactSkips.isEmpty, "stop clears the planned report")

        await session.queueStarted(djTracks(24))
        XCTAssertTrue(session.briefingFactSkips.isEmpty, "a new queue without a briefing starts empty")
        await session.stop()
    }
}
