import XCTest
@testable import AeroDJCore

/// #680 line memory (-Echo): the Latin host's catchphrases ("Seguimos", "mi gente") may not
/// recur inside `RecentSpokenTemplates.cappedPhraseWindow` breaks, and a pool with nothing left
/// falls back to the least recently aired line. Core only: no voice, no network, no UI.
final class LatinHostLineMemoryTests: XCTestCase {
    private let dense = DJCadence(talkFraction: 1, minSongsBetweenBreaks: 1)
    private let window = RecentSpokenTemplates.cappedPhraseWindow

    private static let prefs: [(name: String, pref: DJHostLanguagePreference)] = [
        ("es/off", .init(language: .spanish, spanglish: .off)),
        ("es/light", .init(language: .spanish, spanglish: .light)),
        ("es/conv", .init(language: .spanish, spanglish: .conversational)),
        ("en/light", .init(language: .english, spanglish: .light)),
        ("en/conv", .init(language: .english, spanglish: .conversational)),
    ]
    private static let genres: [LatinGenre?] = [nil, .merengue, .bachata, .regionalMexican, .reggaeton]

    private func tone(_ pref: DJHostLanguagePreference, genre: LatinGenre?) -> EditorialTone {
        let host = DJHostLanguageResolver.resolve(pref, availableStyles: Set(SpanishVoiceStyle.allCases))
        return EditorialTone.warm.hosted(by: host, genre: genre)
    }

    /// Every break of one 40-song session, as the lines it speaks.
    private func breaks(_ tone: EditorialTone, seed: UInt64, tracks: Int = 40) -> [[String]] {
        var writer = DJScriptWriter(cadence: dense, seed: seed, tone: tone, shapes: .natural)
        return writer.plan(tracks: djTracks(tracks, origin: .catalog), briefing: nil, hour: 10)
            .breaks.map { $0.cues.map(\.text) }
    }

    private func carries(_ line: String, _ phrase: String) -> Bool {
        let words = line.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).joined(separator: " ")
        return " \(words) ".contains(" \(phrase) ")
    }

    /// Breaks in some `window`-long run that carry `phrase`, beyond the one allowed.
    private func violations(_ all: [[String]], phrase: String) -> Int {
        let flags = all.map { $0.contains { carries($0, phrase) } }
        var bad = 0
        for start in flags.indices {
            let run = flags[start..<min(flags.count, start + window)]
            if run.filter({ $0 }).count > 1 { bad += 1 }
        }
        return bad
    }

    // MARK: the cap

    func testNoSeguimosLineWithinTheWindowOfAnother() {
        var seguimosBreaks = 0
        for (name, pref) in Self.prefs {
            for genre in Self.genres {
                for seed in UInt64(0)..<12 {
                    let all = breaks(tone(pref, genre: genre), seed: seed)
                    XCTAssertEqual(violations(all, phrase: "seguimos"), 0, "\(name) \(String(describing: genre)) seed \(seed)")
                    seguimosBreaks += all.filter { $0.contains { carries($0, "seguimos") } }.count
                }
            }
        }
        XCTAssertGreaterThan(seguimosBreaks, 0, "the cap must still let Seguimos air")
    }

    func testMiGenteAtMostOncePerWindow() {
        var miGenteBreaks = 0
        for (name, pref) in Self.prefs where pref.spanglish != .off {
            for genre in Self.genres {
                for seed in UInt64(0)..<12 {
                    let all = breaks(tone(pref, genre: genre), seed: seed)
                    XCTAssertEqual(violations(all, phrase: "mi gente"), 0, "\(name) \(String(describing: genre)) seed \(seed)")
                    miGenteBreaks += all.filter { $0.contains { carries($0, "mi gente") } }.count
                }
            }
        }
        XCTAssertGreaterThan(miGenteBreaks, 0, "the cap must still let mi gente air")
    }

    func testCappedKeysReadTheTemplateNotWhatASongTitleFillsIn() {
        XCTAssertEqual(RecentSpokenTemplates.cappedKeys("Seguimos con {nextTitle}, de {nextArtist}."), ["seguimos"])
        XCTAssertEqual(RecentSpokenTemplates.cappedKeys("¡Dale! Seguimos con {nextArtist}."), ["seguimos"])
        XCTAssertEqual(RecentSpokenTemplates.cappedKeys("Con calma, seguimos con {nextArtist}."), ["seguimos"])
        XCTAssertEqual(RecentSpokenTemplates.cappedKeys("Mi gente,"), ["mi gente"])
        XCTAssertEqual(RecentSpokenTemplates.cappedKeys("Okay, {nextTitle} is next, mi gente."), ["mi gente"])
        XCTAssertTrue(RecentSpokenTemplates.cappedKeys("Ahora viene {nextTitle}.").isEmpty)
        XCTAssertTrue(RecentSpokenTemplates.cappedKeys("Sigue {nextArtist} con {nextTitle}.").isEmpty)
        XCTAssertTrue(RecentSpokenTemplates.cappedKeys("Seguimientos").isEmpty, "whole words only")
    }

    func testTheCapReachesTheClosingBankAsShipped() {
        let capped = LatinHostCopy.closing.filter { line in
            !RecentSpokenTemplates.cappedKeys(line.text).isEmpty
        }
        XCTAssertEqual(LatinHostCopy.closing.count, 22)
        XCTAssertEqual(capped.count, 9, "7 Seguimos lines and 2 mi gente lines")
    }

    func testEnglishPoolsCarryNoCappedPhrase() {
        for p in DJPersonality.allCases {
            let tone = EditorialTone.forPersonality(p)
            let all = tone.closing + tone.backAnnounce + tone.artistFocus + tone.stationID + tone.continuation
                + tone.briefingLead + tone.briefingOutro + tone.combined
            XCTAssertTrue(all.allSatisfy { RecentSpokenTemplates.cappedKeys($0).isEmpty }, p.rawValue)
        }
    }

    // MARK: exhausted pool

    /// Every closing is capped: three "Seguimos" lines and nothing else.
    private func allCappedTone() -> EditorialTone {
        var tone = EditorialTone.warm
        tone.closing = ["Seguimos con {nextTitle}.", "Seguimos aquí, {nextTitle}.", "Seguimos un rato con {nextTitle}."]
        tone.combined = []
        return tone
    }

    private func closingLines(_ all: [[String]]) -> [String] {
        // "Song 17" -> "Song": the template, not the track it names.
        all.compactMap { $0.last(where: { $0.hasPrefix("Seguimos") }) }
            .map { $0.replacingOccurrences(of: #"\d+"#, with: "", options: .regularExpression) }
    }

    func testExhaustedPoolFallsBackToTheLeastRecentlyAiredLine() {
        for seed in UInt64(0)..<30 {
            let all = breaks(allCappedTone(), seed: seed)
            let lines = closingLines(all)
            XCTAssertGreaterThan(lines.count, 8, "seed \(seed): the pool going quiet is the failure this guards")
            for i in lines.indices.dropFirst() {
                XCTAssertNotEqual(lines[i], lines[i - 1], "seed \(seed): the exact line back to back")
            }
            // Least recently used over a three-line pool is a strict rotation after the first cycle.
            for i in lines.indices.dropFirst(3) {
                XCTAssertEqual(lines[i], lines[i - 3], "seed \(seed) closing \(i): not the least recently aired line")
            }
            XCTAssertEqual(Set(lines).count, 3, "seed \(seed)")
        }
    }

    func testExhaustedPoolNeverGoesSilent() {
        // A natural session closes most breaks; with every line capped, none may lose its closing
        // to the cap. Compare against the same session with the capped words swapped for plain ones.
        var plain = allCappedTone()
        plain.closing = ["Ahora viene {nextTitle}.", "Aquí está {nextTitle}.", "Sigue {nextTitle}."]
        for seed in UInt64(0)..<30 {
            let capped = breaks(allCappedTone(), seed: seed)
            let free = breaks(plain, seed: seed)
            XCTAssertEqual(capped.count, free.count, "seed \(seed)")
            XCTAssertEqual(capped.map(\.count), free.map(\.count), "seed \(seed): the cap changed which breaks speak")
        }
    }

    func testTheFallbackIsLeastRecentAtTheMemoryLevel() {
        var memory = RecentSpokenTemplates(window: 6, hereWindow: 3)
        let bank = ["Seguimos con {nextTitle}.", "Seguimos aquí.", "Seguimos un rato."]
        memory.record([bank[1]])
        memory.record([bank[0]])
        memory.record(["Ahora viene {nextTitle}."])
        memory.record([bank[2]])
        XCTAssertEqual(memory.breaksSinceAired(bank[2]), 0)
        XCTAssertEqual(memory.breaksSinceAired(bank[0]), 2)
        XCTAssertEqual(memory.breaksSinceAired(bank[1]), 3)
        XCTAssertEqual(memory.breaksSinceAired("Never aired."), Int.max)

        var pool = TemplatePool(bank)
        var rng = SeededGenerator(seed: 1)
        let fallback = memory.leastRecentFallback()
        let tiers: [(String) -> Bool] = [
            { memory.rejects($0, sameBreak: [], isOpener: false) },
            { memory.rejects($0, sameBreak: [], isOpener: false, firstWordRule: false) },
            { memory.rejects($0, sameBreak: [], isOpener: false, firstWordRule: false, hereWindow: 2) },
            { memory.capRejects($0, sameBreak: []) || memory.repeats($0, sameBreak: [], window: 2) },
            { memory.repeats($0, sameBreak: []) },
            { memory.repeats($0, sameBreak: [], window: 2) },
        ]
        // Everything is capped; the last two breaks aired bank[2] and a plain line, so bank[1],
        // aired longest ago, is the pick.
        let picked = pool.next(filling: [:], avoiding: tiers, strictTiers: 4, lru: fallback, using: &rng)
        XCTAssertEqual(picked?.template, bank[1])
    }

    // MARK: determinism

    func testASeedReplaysTheSameSequenceAndAnotherSeedVaries() {
        let t = tone(.init(language: .spanish, spanglish: .conversational), genre: nil)
        let a = breaks(t, seed: 5), b = breaks(t, seed: 5)
        XCTAssertEqual(a, b)
        let others = (UInt64(6)..<16).map { breaks(t, seed: $0) }
        XCTAssertTrue(others.contains { $0 != a }, "the seed still decides which line airs")
    }

    func testTheExhaustedFallbackIsDeterministicPerSeed() {
        for seed in UInt64(0)..<10 {
            XCTAssertEqual(breaks(allCappedTone(), seed: seed), breaks(allCappedTone(), seed: seed))
        }
    }
}
