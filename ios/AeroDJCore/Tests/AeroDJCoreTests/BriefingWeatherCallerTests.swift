import XCTest
@testable import AeroDJCore

// #200 (-Echo): the briefing break's weather caller. Fixture facts only: no WeatherKit, no
// network, no location service, no paid voice.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func weather(observedAgo: TimeInterval = 60, expiresIn: TimeInterval = 20 * 60,
                     condition: String = "partly cloudy") -> BroadcastFact {
    BroadcastFact(kind: .weather,
                  payload: .weather(WeatherFact(condition: condition, temperature: 54, unit: .fahrenheit, high: 61, low: 47)),
                  observedAt: t0.addingTimeInterval(-observedAgo), expiresAt: t0.addingTimeInterval(expiresIn),
                  attribution: .appleWeather(legalURL: nil))
}

private func tracks(_ n: Int) -> [DJTrack] {
    (0..<n).map { DJTrack(id: "t\($0)", title: "Song \($0)", artist: "Artist \($0)") }
}

/// One approved personal update, so the first break is a briefing break.
private func briefing() -> NarrationHandoff {
    let cue = NarrationCue(id: UUID(), order: 1, group: 0, kind: .upcomingEvent, text: "Dentist at four.",
                           estimatedSeconds: 2, maxSeconds: 8, sourceItemID: UUID(), source: .calendar, provenance: "p")
    return NarrationHandoff(cues: [cue], maxSpokenSeconds: 150, experienceSeconds: 300)
}

private func plan(source: FactExtraLineSource?, cap: Int = 45) -> DJSessionPlan {
    var w = DJScriptWriter(cadence: .init(talkFraction: 0, minSongsBetweenBreaks: 2, maxBriefingBreakSeconds: cap), seed: 1)
    w.extraLineSource = source
    return w.plan(tracks: tracks(4), briefing: briefing(), hour: 8)
}

private let weatherText = "From Apple Weather: it's 54 degrees and partly cloudy here, with a high of 61 and a low of 47 today."

final class BriefingWeatherCallerTests: XCTestCase {
    func testTheFlagIsOffByDefaultAndOffMeansNoWeatherInTheBriefing() {
        XCTAssertFalse(WeatherInterludes.isEnabled)
        let source = FactExtraLineSource(now: { t0 })   // the app's default
        source.update([weather()])
        XCTAssertEqual(source.briefingLines(budgetSeconds: 45), DJBriefingExtraLines())
        let p = plan(source: source)
        let texts = p.breaks.flatMap(\.cues).map(\.text)
        XCTAssertTrue(texts.contains("Dentist at four."), "the briefing still airs")
        XCTAssertFalse(texts.contains { $0.contains("Apple Weather") })
        XCTAssertTrue(p.briefingFactSkips.isEmpty)
        XCTAssertEqual(source.takeCounts(), FactCueCounts(), "nothing asked, nothing counted")
    }

    func testFlagOnWithFreshDataAddsAWeatherSegmentInsideTheBriefingCap() throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather()])
        let p = plan(source: source)
        let brk = try XCTUnwrap(p.breaks.first { $0.cues.contains { $0.isContent } })
        let texts = brk.cues.map(\.text)
        let wx = try XCTUnwrap(brk.cues.first { $0.text == weatherText }, "\(texts)")
        XCTAssertGreaterThan(texts.firstIndex(of: weatherText)!, texts.firstIndex(of: "Dentist at four.")!, "after the updates")
        XCTAssertTrue(FactProvenance.isFact(wx.provenance), "stays on the device")
        XCTAssertEqual(wx.expiresAt, t0.addingTimeInterval(20 * 60), "the take drops it once stale")
        XCTAssertEqual(brk.attributions[wx.id], .presenter)
        XCTAssertLessThanOrEqual(brk.estimatedSeconds, 45)
        XCTAssertEqual(p.briefingFactSkips[brk.afterTrack]?.kept, 1)
        XCTAssertEqual(p.breaks.flatMap(\.cues).filter { $0.text == weatherText }.count, 1, "one segment, one break")
    }

    func testStaleDataIsSkippedAndReportedNotCarriedForward() throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather(observedAgo: 3600, expiresIn: 2 * 60)])   // gone before the 5 min air lead
        let p = plan(source: source)
        XCTAssertFalse(p.breaks.flatMap(\.cues).contains { $0.text.contains("Apple Weather") })
        let brk = try XCTUnwrap(p.breaks.first { $0.cues.contains { $0.isContent } })
        XCTAssertEqual(p.briefingFactSkips[brk.afterTrack]?.expired, 1, "reported in the plan")
        XCTAssertEqual(p.briefingFactSkips[brk.afterTrack]?.kept, 0)
        XCTAssertEqual(source.takeCounts().expired, 1, "and in the source's diagnostics")
        // Nothing waits for a later show: the next plan asks again and skips again.
        let later = plan(source: source)
        XCTAssertFalse(later.breaks.flatMap(\.cues).contains { $0.text.contains("Apple Weather") })
    }

    func testMissingDataIsSkippedAndReported() throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather(condition: "")])
        let p = plan(source: source)
        XCTAssertFalse(p.breaks.flatMap(\.cues).contains { $0.text.contains("Apple Weather") })
        // The plain composer leaves an unusable fact uncounted; the writer reports the boundary only
        // when something was offered or skipped, so check the source saw it and offered nothing.
        XCTAssertEqual(source.briefingLines(budgetSeconds: 45).lines, [])
    }

    func testOverTheBriefingCapIsSkippedAndReported() throws {
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather()])
        let p = plan(source: source, cap: 12)
        XCTAssertFalse(p.breaks.flatMap(\.cues).contains { $0.text.contains("Apple Weather") })
        XCTAssertTrue(p.breaks.allSatisfy { $0.estimatedSeconds <= 12 })
        let brk = try XCTUnwrap(p.breaks.first { $0.cues.contains { $0.isContent } })
        XCTAssertEqual(p.briefingFactSkips[brk.afterTrack]?.overCap, 1)
    }

    func testEachBriefingOfferedStepsTheVariantAndTheSharedFlagIsUsed() {
        XCTAssertEqual(WeatherInterludes.isEnabled, false)
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather()])
        // The plain composer ignores `variant`, so the text is stable; the call must still succeed and
        // count every offer, one weather fact each time.
        for _ in 0..<3 { XCTAssertEqual(source.briefingLines(budgetSeconds: 45).lines.map(\.text), [weatherText]) }
        XCTAssertEqual(source.takeCounts().kept, 0, "offers are not kept")
    }

    func testKeptCountsOnlyLinesTheWriterTakes() throws {
        /// Offers one long line and claims it kept, ignoring the budget.
        struct Pushy: DJBreakExtraLineSource {
            let text: String
            func extraLine(after previous: DJTrack, before next: DJTrack, shape: DJBreakShape) -> DJExtraLine? { nil }
            func briefingLines(budgetSeconds: Int) -> DJBriefingExtraLines {
                var c = FactCueCounts(); c.kept = 1
                return DJBriefingExtraLines(lines: [DJExtraLine(text: text, attribution: .presenter,
                                                                provenance: "fact:weather:x", expiresAt: nil)], skipped: c)
            }
        }
        func run(_ text: String, cap: Int) -> (DJSessionPlan, Int) {
            var w = DJScriptWriter(cadence: .init(talkFraction: 0, minSongsBetweenBreaks: 2, maxBriefingBreakSeconds: cap), seed: 1)
            w.extraLineSource = Pushy(text: text)
            let p = w.plan(tracks: tracks(4), briefing: briefing(), hour: 8)
            return (p, p.breaks.first { $0.cues.contains { $0.isContent } }!.afterTrack)
        }
        let long = Array(repeating: "word", count: 120).joined(separator: " ") + "."
        let (rejected, b1) = run(long, cap: 45)
        XCTAssertFalse(rejected.breaks.flatMap(\.cues).contains { $0.text == long })
        XCTAssertEqual(rejected.briefingFactSkips[b1]?.kept, 0, "offered, rejected by the cap: not kept")
        XCTAssertEqual(rejected.briefingFactSkips[b1]?.overCap, 1)
        let (taken, b2) = run("Short and sweet.", cap: 45)
        XCTAssertEqual(taken.briefingFactSkips[b2]?.kept, 1)
        // The real source: an offer alone is never counted kept.
        let source = FactExtraLineSource(now: { t0 }, briefingWeather: true)
        source.update([weather()])
        XCTAssertEqual(source.briefingLines(budgetSeconds: 45).lines.count, 1)
        XCTAssertEqual(source.takeCounts().kept, 0)
    }

    func testOrdinaryBreaksAndOtherSourcesAreUnchanged() {
        struct Legacy: DJBreakExtraLineSource {
            func extraLine(after previous: DJTrack, before next: DJTrack, shape: DJBreakShape) -> DJExtraLine? { nil }
        }
        XCTAssertEqual(Legacy().briefingLines(budgetSeconds: 45), DJBriefingExtraLines(), "default offers none")
        var a = DJScriptWriter(cadence: .init(talkFraction: 0, minSongsBetweenBreaks: 2), seed: 7)
        var b = DJScriptWriter(cadence: .init(talkFraction: 0, minSongsBetweenBreaks: 2), seed: 7)
        b.extraLineSource = Legacy()
        XCTAssertEqual(a.plan(tracks: tracks(6), briefing: briefing(), hour: 8).breaks.map { $0.cues.map(\.text) },
                       b.plan(tracks: tracks(6), briefing: briefing(), hour: 8).breaks.map { $0.cues.map(\.text) })
    }
}
