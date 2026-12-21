import XCTest
@testable import AeroDJCore

// Bundled-clip render manifest (Echo). The list of lines `BundledClipResolver` would accept, as a
// CSV the owner can read before making the cost call (docs/bundled-clips/render-manifest.csv, and
// the markdown built from it by scripts/bundled-clips/gen_render_manifest.py).
//
// The resolver is the source of truth. This test generates the rows from it and fails when the
// committed CSV differs, so the doc cannot drift from the code. Regenerate with:
//   BUNDLED_CLIPS_WRITE_MANIFEST=1 swift test --filter BundledClipRenderManifestTests/testCommittedRenderManifestMatchesTheResolver
// Nothing here renders audio, calls a provider, or spends anything.

final class BundledClipRenderManifestTests: XCTestCase {
    private let tones = BundledClipResolver.bundleablePersonalities

    /// `tone,pool,text,chars,billed_chars,sha256` for every line the resolver accepts, in a stable order.
    /// `pool` is found by looking the line up in the tone's own banks, using the same four sources
    /// `eligibleLines` reads; the test asserts the labelled set equals `eligibleLines`.
    static func rows(for tones: [DJPersonality]) -> [[String]] {
        var out: [[String]] = []
        for personality in tones {
            let bank = EditorialTone.forPersonality(personality)
            var labelled: [(pool: String, text: String)] = bank.continuation.map { ("continuation", $0) }
            for part in DayPart.allCases { labelled += (bank.atmosphere[part] ?? []).map { ("atmosphere.\(part.rawValue)", $0) } }
            for part in DayPart.allCases { labelled += (bank.greetings[part] ?? []).map { ("greeting.\(part.rawValue)", $0) } }
            for part in DayPart.allCases { labelled += (bank.opener.setup[part] ?? []).map { ("opener.setup.\(part.rawValue)", $0) } }
            let eligible = BundledClipResolver.eligibleLines(for: personality)
            var seen = Set<String>()
            for (pool, text) in labelled where eligible.contains(text) && seen.insert(text).inserted {
                out.append([personality.rawValue, pool, text, String(text.count),
                            String(SpeechDelivery.speakable(text).count), BundledClipManifest.textHash(text)])
            }
        }
        return out
    }

    private static func csv(_ rows: [[String]]) -> String {
        func field(_ s: String) -> String {
            s.contains(where: { ",\"\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        let header = "tone,pool,text,chars,billed_chars,sha256"
        return ([header] + rows.map { $0.map(field).joined(separator: ",") }).joined(separator: "\n") + "\n"
    }

    private var csvURL: URL {
        // .../ios/AeroDJCore/Tests/AeroDJCoreTests/<this file> -> repo root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("docs/bundled-clips/render-manifest.csv")
    }

    func testLabelledRowsAreExactlyTheLinesTheResolverAccepts() {
        let rows = Self.rows(for: tones)
        for tone in tones {
            let mine = Set(rows.filter { $0[0] == tone.rawValue }.map { $0[2] })
            XCTAssertEqual(mine, BundledClipResolver.eligibleLines(for: tone), tone.rawValue)
            XCTAssertEqual(rows.filter { $0[0] == tone.rawValue }.count, 58, "\(tone.rawValue): one row per line, no repeats within a tone")
        }
        XCTAssertEqual(rows.count, 232)
        XCTAssertEqual(Set(rows.map { $0[2] }).count, 231)
    }

    func testNoRowCarriesASlotOrAStationName() {
        for row in Self.rows(for: tones) {
            XCTAssertFalse(row[2].contains("{") || row[2].contains("}"), row[2])
            XCTAssertFalse(row[2].localizedCaseInsensitiveContains(DJScriptWriter.builtInStationName), row[2])
            XCTAssertFalse(row[1].hasPrefix("stationID") || row[1].hasPrefix("opener.station"), row[1])
        }
    }

    func testCommittedRenderManifestMatchesTheResolver() throws {
        let generated = Self.csv(Self.rows(for: tones))
        if ProcessInfo.processInfo.environment["BUNDLED_CLIPS_WRITE_MANIFEST"] == "1" {
            try FileManager.default.createDirectory(at: csvURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try generated.write(to: csvURL, atomically: true, encoding: .utf8)
        }
        let committed = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertEqual(committed, generated, "docs/bundled-clips/render-manifest.csv is stale: regenerate it (see this file's header)")
    }

    // MARK: file sharing between two tones

    /// The one text two tones share ("Evening, all.") can be rendered once and listed under both tones
    /// with the same file name: the resolver keys by tone + hash and never checks file uniqueness.
    func testTwoTonesMayPointOneSharedFileAtTheSameText() throws {
        let rows = Self.rows(for: tones)
        let byText = Dictionary(grouping: rows, by: { $0[2] }).filter { $0.value.count > 1 }
        let shared = try XCTUnwrap(byText.first, "expected at least one text that two tones share")
        let text = shared.key
        let sharedTones = shared.value.map { $0[0] }
        XCTAssertGreaterThan(sharedTones.count, 1)
        let hash = BundledClipManifest.textHash(text)
        let entries = sharedTones.map {
            BundledClipManifest.Entry(id: "\($0).shared", tone: $0, text: text, textSHA256: hash, file: "shared-\(hash).m4a", seconds: 2.0)
        }
        let manifest = BundledClipManifest(voiceID: "voice-A", renderSettingsVersion: BundledClipManifest.currentRenderSettingsVersion, entries: entries)
        XCTAssertEqual(manifest.problems(), [], "one file under two tones is not a manifest problem")
        let data = Data("m4a".utf8)
        let resolver = BundledClipResolver(manifest: manifest, directory: URL(fileURLWithPath: "/bundle"),
                                           access: .proWithConsentForTests, readData: { _ in data })
        XCTAssertEqual(resolver.usableCount, sharedTones.count)
    }
}
