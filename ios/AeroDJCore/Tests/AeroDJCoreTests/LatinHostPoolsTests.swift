import XCTest
@testable import AeroDJCore

/// HELD for the owner's copy OK (-Echo). The Spanish and Spanglish back-announce and station-ID
/// pools (`LatinHostPools.swift`) are dark twice: no Spanish voice is installed today, and
/// `spanishBreakPoolsApproved` stays false until the owner OKs the copy. These tests cover the
/// structure (slots, depth, repeats, the 12 s cap, the Spanglish bounds) and the gates.
/// Naturalness, pronunciation and dialect are NOT TESTED: nobody has listened to the lines.
final class LatinHostPoolsTests: XCTestCase {
    private let allStyles = Set(SpanishVoiceStyle.allCases)

    /// Every host mode a Spanish-speaking host can be in.
    private var hosts: [(String, ResolvedHostLanguage)] {
        let modes: [(String, DJHostLanguagePreference)] = [
            ("es/off", .init(language: .spanish, spanglish: .off)),
            ("es/light", .init(language: .spanish, spanglish: .light)),
            ("es/conversational", .init(language: .spanish, spanglish: .conversational)),
            ("en/light", .init(language: .english, spanglish: .light)),
            ("en/conversational", .init(language: .english, spanglish: .conversational)),
        ]
        return modes.map { ($0.0, DJHostLanguageResolver.resolve($0.1, availableStyles: allStyles)) }
    }

    private var genres: [LatinGenre?] { [nil] + LatinGenre.allCases.map(Optional.some) }

    private func slots(_ s: String) -> [String] {
        WarmCasualCopyTests.slots(s).split(separator: " ").map(String.init)
    }

    // MARK: Structure

    func testEveryLineCarriesItsSlotsAndOnlyThose() {
        for l in LatinHostCopy.backAnnounce {
            XCTAssertEqual(slots(l.text), ["artist", "title"], l.text)
        }
        for l in LatinHostCopy.stationID {
            XCTAssertEqual(slots(l.text), ["station"], l.text)
            XCTAssertEqual(l.text.components(separatedBy: "{station}").count, 2, "one station slot: \(l.text)")
        }
    }

    func testNoRepeatsAndNoLineSharedWithAnotherPool() {
        for (name, bank) in [("backAnnounce", LatinHostCopy.backAnnounce), ("stationID", LatinHostCopy.stationID)] {
            let texts = bank.map(\.text)
            XCTAssertEqual(Set(texts).count, texts.count, "\(name) repeats a line")
        }
        let own = Set(LatinHostCopy.backAnnounce.map(\.text) + LatinHostCopy.stationID.map(\.text))
        let others = Set(LatinHostCopy.closing.map(\.text)
                         + DJPersonality.allCases.flatMap { p -> [String] in
                             let t = EditorialTone.forPersonality(p)
                             return t.backAnnounce + t.stationID + t.closing + t.artistFocus + t.combined
                         })
        XCTAssertTrue(own.isDisjoint(with: others), "\(own.intersection(others))")
    }

    func testEveryHostModeHasAtLeastTheEnglishPoolDepth() {
        let depthBack = EditorialTone.warm.backAnnounce.count
        let depthID = EditorialTone.warm.stationID.count
        for (name, host) in hosts {
            for genre in genres {
                XCTAssertGreaterThanOrEqual(LatinHostCopy.backAnnouncePool(host: host, genre: genre).count, depthBack, "back \(name) \(String(describing: genre))")
                XCTAssertGreaterThanOrEqual(LatinHostCopy.stationIDPool(host: host, genre: genre).count, depthID, "id \(name) \(String(describing: genre))")
            }
        }
    }

    func testNoDeadLinesAndNoLineBreaksTheScriptRules() {
        for bank in [LatinHostCopy.backAnnounce, LatinHostCopy.stationID] {
            for line in bank {
                let usable = hosts.filter { LatinHostScriptRules.problems(line, host: $0.1, genre: nil).isEmpty }
                XCTAssertFalse(usable.isEmpty, "no host mode can speak: \(line.text)")
                XCTAssertNil(line.genres, "no genre-tagged line: copy makes no genre claim: \(line.text)")
            }
        }
    }

    func testEveryPooledLineMeetsTheSpanglishBoundsOfItsHost() {
        for (name, host) in hosts {
            for line in LatinHostCopy.backAnnouncePool(host: host, genre: nil) + LatinHostCopy.stationIDPool(host: host, genre: nil) {
                XCTAssertTrue(LatinHostScriptRules.problems(line, host: host, genre: nil).isEmpty, "\(name): \(line.text)")
                XCTAssertLessThanOrEqual(line.switches, host.spanglish.maxSwitchesPerLine, "\(name): \(line.text)")
                if host.spanglish == .off { XCTAssertTrue(line.isAll(.spanish), "\(name): \(line.text)") }
            }
        }
    }

    func testEveryLineFitsTheTwelveSecondCapWithLongNames() {
        // A long title (six words), artist (three) and station name (three), then the repo's
        // 150 wpm estimate with a 1.2 allowance for Spanish syllables (an assumption, unmeasured).
        let values = ["title": "La Noche Que Nunca Termina Hoy", "artist": "Luna De Vega", "station": "Radio Luna Nueva"]
        for line in LatinHostCopy.backAnnounce + LatinHostCopy.stationID {
            let filled = try! XCTUnwrap(TemplatePool.fill(line.text, values))
            let words = SpokenDurationEstimate.wordCount(filled)
            XCTAssertLessThanOrEqual(SpokenDurationEstimate.seconds(filled), 12, filled)
            XCTAssertLessThanOrEqual(Double(words) / 2.5 * 1.2, 12, filled)
            XCTAssertLessThanOrEqual(SpokenDurationEstimate.wordCount(line.text), LatinHostScriptRules.maxClosingWords, line.text)
        }
    }

    // MARK: Off: unreachable

    func testTheApprovalFlagIsOff() {
        XCTAssertFalse(LatinHostCopy.spanishBreakPoolsApproved, "flip only with the owner's copy OK")
    }

    func testFlagOffEveryHostKeepsThePersonalitysBackAnnounceAndStationID() {
        for p in DJPersonality.allCases {
            let base = EditorialTone.forPersonality(p)
            for (name, host) in hosts {
                for genre in genres {
                    let hosted = base.hosted(by: host, genre: genre)
                    XCTAssertEqual(hosted.backAnnounce, base.backAnnounce, "\(p) \(name)")
                    XCTAssertEqual(hosted.stationID, base.stationID, "\(p) \(name)")
                    XCTAssertEqual(hosted, base.hosted(by: host, genre: genre, spanishBreakPoolsApproved: false))
                }
            }
        }
    }

    func testFlagOffEveryStationPreferenceKeepsThePersonalitysBackAnnounceAndStationID() {
        for p in DJPersonality.allCases {
            for language in DJHostLanguage.allCases {
                for spanglish in SpanglishIntensity.allCases {
                    for styles in [Set<SpanishVoiceStyle>(), allStyles] {
                        var config = StationConfiguration(genres: ["salsa"], personality: p)
                        config.hostLanguage = .init(language: language, spanglish: spanglish)
                        let tone = EditorialTone.forStation(config, spanishVoiceStyles: styles)
                        XCTAssertEqual(tone.backAnnounce, EditorialTone.forPersonality(p).backAnnounce, "\(p) \(language) \(spanglish) \(styles)")
                        XCTAssertEqual(tone.stationID, EditorialTone.forPersonality(p).stationID, "\(p) \(language) \(spanglish) \(styles)")
                    }
                }
            }
        }
    }

    // MARK: On: slots resolve

    func testFlagOnASpanishHostSwapsBackAnnounceAndStationIDAndNothingElseNew() {
        for p in DJPersonality.allCases {
            let base = EditorialTone.forPersonality(p)
            for (name, host) in hosts {
                let on = base.hosted(by: host, genre: nil, spanishBreakPoolsApproved: true)
                XCTAssertEqual(on.backAnnounce, LatinHostCopy.backAnnouncePool(host: host, genre: nil).map(\.text), "\(p) \(name)")
                XCTAssertEqual(on.stationID, LatinHostCopy.stationIDPool(host: host, genre: nil).map(\.text), "\(p) \(name)")
                var rest = on
                rest.backAnnounce = base.backAnnounce
                rest.stationID = base.stationID
                XCTAssertEqual(rest, base.hosted(by: host, genre: nil), "\(p) \(name): the other pools are unchanged by the flag")
            }
        }
    }

    func testFlagOnAnEnglishHostIsStillUnchanged() {
        let english = DJHostLanguageResolver.resolve(.default, availableStyles: allStyles)
        let noVoice = DJHostLanguageResolver.resolve(.init(language: .spanish, spanglish: .conversational), availableStyles: [])
        for p in DJPersonality.allCases {
            for host in [english, noVoice] {
                XCTAssertEqual(EditorialTone.forPersonality(p).hosted(by: host, genre: .salsa, spanishBreakPoolsApproved: true), .forPersonality(p))
            }
        }
    }

    func testFlagOnEverySlotResolvesAndStationNamesStayVerbatim() {
        let names = ["OnAirly", "Morning Calm", "Radio Ñandú", "La Mega 97.9", "ÉXITOS & Más"]
        for (name, host) in hosts {
            let on = EditorialTone.warm.hosted(by: host, genre: nil, spanishBreakPoolsApproved: true)
            var rng = SeededGenerator(seed: 7)
            var back = TemplatePool(on.backAnnounce)
            for _ in 0..<on.backAnnounce.count {
                let line = try! XCTUnwrap(back.next(filling: ["title": "Pa' Mi Gente", "artist": "Ana Vela"], using: &rng))
                XCTAssertFalse(line.contains("{") || line.contains("}"), "\(name): \(line)")
                XCTAssertTrue(line.contains("Pa' Mi Gente") && line.contains("Ana Vela"), "\(name): \(line)")
            }
            for station in names {
                var ids = TemplatePool(on.stationID)
                for _ in 0..<on.stationID.count {
                    let line = try! XCTUnwrap(ids.next(filling: ["station": station], using: &rng))
                    XCTAssertFalse(line.contains("{") || line.contains("}"), "\(name): \(line)")
                    XCTAssertTrue(line.contains(station), "\(name) keeps \(station) verbatim: \(line)")
                }
            }
        }
    }

    func testTheStationIDPoolNeverNamesALiteralStation() {
        for l in LatinHostCopy.stationID {
            XCTAssertFalse(l.text.contains("OnAirly"), l.text)
            XCTAssertFalse(l.text.contains("AeroDJ"), l.text)
        }
    }
}
