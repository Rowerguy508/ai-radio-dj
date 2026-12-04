import XCTest
@testable import AeroDJCore

// #200 (-Echo): DJ house-style weather lines. Fixture facts only: no WeatherKit, no network,
// no location service, no paid voice.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func wx(_ condition: String, _ temp: Int, unit: TemperatureUnit = .fahrenheit, high: Int? = nil, low: Int? = nil,
                rain: Int? = nil, observedAgo: TimeInterval = 60, expiresIn: TimeInterval = 20 * 60) -> BroadcastFact {
    BroadcastFact(kind: .weather,
                  payload: .weather(WeatherFact(condition: condition, temperature: temp, unit: unit, high: high, low: low,
                                                precipitationChancePercent: rain)),
                  observedAt: t0.addingTimeInterval(-observedAgo), expiresAt: t0.addingTimeInterval(expiresIn),
                  attribution: .appleWeather(legalURL: nil))
}

private let house = FactInterludeComposer(weatherHouseStyle: true)

final class WeatherHouseStyleTests: XCTestCase {
    // MARK: Flag

    func testTheFlagIsOffByDefaultAndOffKeepsThePlainTemplates() {
        XCTAssertFalse(WeatherHouseStyle.isEnabled)
        XCTAssertFalse(FactInterludeComposer().weatherHouseStyle)
        var counts = FactCueCounts()
        let plain = FactInterludeComposer().extraLine(from: [wx("partly cloudy", 54)], airBy: t0, counts: &counts)
        XCTAssertEqual(plain?.text, "It's 54 degrees and partly cloudy here, says Apple Weather.")
        let source = FactExtraLineSource(now: { t0 })
        source.update([wx("partly cloudy", 54)])
        let a = DJTrack(id: "a", title: "A", artist: "X"), b = DJTrack(id: "b", title: "B", artist: "Y")
        XCTAssertEqual(source.extraLine(after: a, before: b, shape: .classic)?.text,
                       "It's 54 degrees and partly cloudy here, says Apple Weather.", "the app's default source is plain")
    }

    // MARK: Template selection

    func testBucketsComeFromTheConditionThenTheTemperature() {
        func b(_ c: String, _ t: Int, _ u: TemperatureUnit = .fahrenheit) -> WeatherHouseStyle.Bucket {
            WeatherHouseStyle.bucket(condition: c, temperature: t, unit: u)
        }
        XCTAssertEqual(b("scattered thunderstorms", 95), .severe)
        XCTAssertEqual(b("flurries", 30), .snow)
        XCTAssertEqual(b("wintry mix", 34), .snow)
        XCTAssertEqual(b("heavy rain", 95), .rain, "precipitation beats temperature")
        XCTAssertEqual(b("breezy", 70), .windy)
        XCTAssertEqual(b("mostly clear", 91), .hot)
        XCTAssertEqual(b("mostly clear", 89), .clear)
        XCTAssertEqual(b("cloudy", 32), .cold)
        XCTAssertEqual(b("cloudy", 33), .general)
        XCTAssertEqual(b("sunny", 32, .celsius), .hot)
        XCTAssertEqual(b("sunny", 0, .celsius), .cold)
        XCTAssertEqual(b("foggy", 50), .general)
    }

    func testEachBucketSpeaksItsOwnTemplateAndCreditsAppleWeather() {
        var counts = FactCueCounts()
        let snow = house.extraLine(from: [wx("snow", 28)], airBy: t0, counts: &counts)
        XCTAssertEqual(snow?.text, "Snow and 28 degrees out there, per Apple Weather.")
        let hot = house.extraLine(from: [wx("sunny", 96)], airBy: t0, counts: &counts)
        XCTAssertEqual(hot?.text, "A hot one: 96 degrees and sunny, per Apple Weather.")
        XCTAssertEqual(hot?.fields, [.temperature, .condition, .source])
        for bucket in WeatherHouseStyle.Bucket.allCases {
            XCTAssertGreaterThanOrEqual(WeatherHouseStyle.short[bucket]?.count ?? 0, 2, "\(bucket) needs variety")
        }
        XCTAssertTrue(WeatherHouseStyle.allTemplates.filter { $0 != WeatherHouseStyle.precipitation }
                        .allSatisfy { $0.contains("{source}") }, "every line names Apple Weather aloud")
        XCTAssertFalse(WeatherHouseStyle.allTemplates.contains { $0.contains(" here") }, "never places the listener")
    }

    func testConsecutiveBreaksVaryTheLine() {
        let fact = wx("light rain", 48)
        var texts: [String] = []
        for v in 0..<3 {
            var counts = FactCueCounts()
            // variant / 2 picks the template (even variants put weather first).
            texts.append(house.extraLine(from: [fact], airBy: t0, variant: v * 2, counts: &counts)?.text ?? "")
        }
        XCTAssertEqual(Set(texts).count, 3, "\(texts)")
    }

    func testEveryPlaceholderIsAFactFieldAndAMissingFieldMakesItUnusable() {
        for template in WeatherHouseStyle.allTemplates {
            var rest = Substring(template)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                let name = String(rest[rest.index(after: open)..<close])
                let key = name.prefix(1).lowercased() + name.dropFirst()
                XCTAssertNotNil(BroadcastFactField(rawValue: key), "\(template): \(name)")
                rest = rest[rest.index(after: close)...]
            }
        }
        XCTAssertNil(FactLineTemplates.fill(WeatherHouseStyle.short[.clear]![0], [.temperature: "70", .source: "Apple Weather"]))
    }

    func testOneDegreeIsSingular() {
        var counts = FactCueCounts()
        XCTAssertEqual(house.extraLine(from: [wx("cloudy", 1)], airBy: t0, counts: &counts)?.text,
                       "Bundle up: 1 degree and cloudy, per Apple Weather.")
    }

    // MARK: Missing and stale data

    func testMissingOrOddDataIsSkippedAndReported() {
        var counts = FactCueCounts()
        XCTAssertNil(house.extraLine(from: [wx("", 54)], airBy: t0, counts: &counts))
        XCTAssertNil(house.extraLine(from: [wx("cloudy <b>", 54)], airBy: t0, counts: &counts))
        XCTAssertNil(house.extraLine(from: [wx("cloudy", 400)], airBy: t0, counts: &counts))
        XCTAssertEqual(counts.unavailable, 3)
        XCTAssertEqual(counts.kept, 0)
    }

    func testAStaleReadingIsNeverSpokenEvenBeforeItsExpiry() {
        var counts = FactCueCounts()
        let old = wx("cloudy", 54, observedAgo: WeatherHouseStyle.maxAge + 1, expiresIn: 3600)
        XCTAssertNil(house.extraLine(from: [old], airBy: t0, counts: &counts))
        XCTAssertTrue(house.briefingLines(from: [old], airBy: t0, counts: &counts).isEmpty)
        XCTAssertEqual(counts.expired, 2, "reported, not silently lost")
        let fresh = wx("cloudy", 54, observedAgo: WeatherHouseStyle.maxAge, expiresIn: 3600)
        XCTAssertNotNil(house.extraLine(from: [fresh], airBy: t0, counts: &counts), "at the limit is still fresh")
        let future = wx("cloudy", 54, observedAgo: -10 * 60)
        XCTAssertNil(house.extraLine(from: [future], airBy: t0, counts: &counts), "a reading from the future is not trusted")
    }

    func testAReadingIsNotHeldForALaterShow() {
        var counts = FactCueCounts()
        let fact = wx("cloudy", 54, observedAgo: 60, expiresIn: 10 * 60)
        XCTAssertNotNil(house.extraLine(from: [fact], airBy: t0, counts: &counts))
        // The same fact, asked about for a show 40 minutes later, is gone (stale, counted).
        XCTAssertNil(house.extraLine(from: [fact], airBy: t0.addingTimeInterval(40 * 60), counts: &counts))
        XCTAssertTrue(house.briefingLines(from: [fact], airBy: t0.addingTimeInterval(40 * 60), counts: &counts).isEmpty)
        XCTAssertEqual(counts.expired, 2)
    }

    // MARK: Duration caps

    func testEstimateUsesTheMeasuredCharsPerSecondWhenItIsLonger() {
        XCTAssertEqual(WeatherHouseStyle.measuredCharsPerSecond, 14.0)
        let text = String(repeating: "a", count: 141)   // one word, 141 chars: 11 s at 14 chars/s
        XCTAssertEqual(WeatherHouseStyle.estimatedSeconds(text), 11)
        XCTAssertEqual(WeatherHouseStyle.estimatedSeconds("one two three four five six seven eight nine ten"), 4)
    }

    func testOrdinaryLineFitsItsCapOrIsSkippedAsOverCap() {
        var counts = FactCueCounts()
        for (c, t) in [("clear", 70), ("snow", 25), ("light rain", 50), ("windy", 60), ("sunny", 98), ("cloudy", 10),
                       ("scattered thunderstorms", 80), ("partly cloudy", 54)] {
            for v in 0..<6 {
                if let line = house.extraLine(from: [wx(c, t)], airBy: t0, variant: v * 2, counts: &counts) {
                    XCTAssertLessThanOrEqual(line.estimatedSeconds, house.maxExtraLineSeconds, line.text)
                    XCTAssertLessThanOrEqual(WeatherHouseStyle.estimatedSeconds(line.text), 12)
                }
            }
        }
        let tight = FactInterludeComposer(maxExtraLineSeconds: 2, weatherHouseStyle: true)
        var c2 = FactCueCounts()
        XCTAssertNil(tight.extraLine(from: [wx("clear", 70)], airBy: t0, counts: &c2))
        XCTAssertEqual(c2.overCap, 1)
    }

    func testBriefingLineFitsFortyFiveSecondsAndCarriesTheRange() {
        var counts = FactCueCounts()
        let lines = house.briefingLines(from: [wx("light snow", 29, high: 33, low: 21, rain: 70)], airBy: t0, counts: &counts)
        XCTAssertEqual(lines.map(\.text), [
            "Here's the weather from Apple Weather: 29 degrees and light snow right now, with a high of 33 and a low of 21 today. The chance of precipitation today is 70 percent. Take it easy on the roads.",
        ])
        XCTAssertLessThanOrEqual(lines.map(\.estimatedSeconds).reduce(0, +), 45)
        XCTAssertEqual(lines.first?.fields, [.source, .temperature, .condition, .high, .low, .precipitationChance])
        let noRange = house.briefingLines(from: [wx("clear", 70)], airBy: t0, variant: 1, counts: &counts)
        XCTAssertEqual(noRange.map(\.text), ["Your weather, from Apple Weather: it's clear and 70 degrees."])
        var cadence = DJCadence()
        cadence.maxBriefingBreakSeconds = 3
        let small = FactInterludeComposer(cadence: cadence, weatherHouseStyle: true)
        var c2 = FactCueCounts()
        XCTAssertTrue(small.briefingLines(from: [wx("clear", 70)], airBy: t0, counts: &c2).isEmpty)
        XCTAssertEqual(c2.overCap, 1)
    }

    /// `AERODJ_PRINT_WEATHER_SAMPLES=1 swift test --filter WeatherHouseStyleTests` prints the PR samples.
    func testPrintSamples() throws {
        guard ProcessInfo.processInfo.environment["AERODJ_PRINT_WEATHER_SAMPLES"] != nil else { return }
        let cases: [(String, BroadcastFact, Bool, Int)] = [
            ("clear", wx("clear", 72), false, 0), ("clear", wx("mostly sunny", 68), false, 4),
            ("rain", wx("light rain", 48), false, 2), ("snow", wx("snow", 28), false, 4),
            ("hot", wx("sunny", 96), false, 2), ("cold", wx("cloudy", 18), false, 0),
            ("windy", wx("windy", 55), false, 2), ("thunderstorms", wx("thunderstorms", 81), false, 0),
            ("clear, high/low, briefing", wx("clear", 74, high: 81, low: 63), true, 0),
            ("rain, high/low + 80%, briefing", wx("heavy rain", 52, high: 55, low: 47, rain: 80), true, 1),
            ("hot, high only, briefing", wx("sunny", 93, high: 97), true, 2),
            ("cold, no high/low, briefing", wx("partly cloudy", -3, unit: .celsius), true, 0),
        ]
        for (label, fact, briefing, v) in cases {
            var counts = FactCueCounts()
            let line = briefing ? house.briefingLines(from: [fact], airBy: t0, variant: v, counts: &counts).first
                                : house.extraLine(from: [fact], airBy: t0, variant: v, counts: &counts)
            let text = try XCTUnwrap(line?.text, label)
            print("SAMPLE\t\(label)\t\(briefing ? "briefing" : "ordinary")\t\(text.count)\t\(line!.estimatedSeconds)\t\(text)")
        }
    }
}
