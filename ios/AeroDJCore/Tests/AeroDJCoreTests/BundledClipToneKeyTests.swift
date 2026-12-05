import XCTest
@testable import AeroDJCore

// Bundled presenter clips, widened to all four personalities and keyed by tone plus text hash
// (pre-render inventory, Echo). The shipped manifest stays empty and no clip exists anywhere:
// every fixture here is an in-process fake. No network, no proxy, no paid service, no audio.

private final class ToneSpy: VoiceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    var received: [String] { lock.withLock { texts } }
    func synthesize(_ text: String, voice: VoiceProfile, context: RequestContext) async throws -> VoiceArtifact {
        lock.withLock { texts.append(text) }
        return VoiceArtifact(data: Data("proxy:\(text)".utf8), durationSeconds: 1.5, billableUnits: text.count,
                             provider: "elevenlabs", cacheKey: nil)
    }
}

final class BundledClipToneKeyTests: XCTestCase {
    private let voice = "voice-A"
    private let bytes = Data("bundled-m4a".utf8)
    private let tones = BundledClipResolver.bundleablePersonalities
    private static let chatty = DJCadence(talkFraction: 1, minSongsBetweenBreaks: 1, maxPersonalUpdatesPerBreak: 2)

    // MARK: fixtures

    private func renderer(_ spy: ToneSpy) -> VoiceRenderer {
        VoiceRenderer(routes: [VoiceRoute(providerID: PremiumVoiceRoutes.providerID, provider: spy,
                                          voice: VoiceProfile(id: voice, name: "Paid"), leavesDevice: true),
                               VoiceRoute(providerID: "device", provider: DJFakeVoice(), voice: djVoice)],
                      budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(),
                      revocations: NarrationRevocations())
    }

    private func entry(_ tone: DJPersonality, _ text: String) -> BundledClipManifest.Entry {
        let h = BundledClipManifest.textHash(text)
        return .init(id: "\(tone.rawValue).test", tone: tone.rawValue, text: text, textSHA256: h, file: "\(tone.rawValue)-\(h).m4a", seconds: 2.5)
    }

    private func resolver(_ entries: [BundledClipManifest.Entry],
                          allowedTexts: [DJPersonality: Set<String>]? = BundledClipResolver.allowedTexts) -> BundledClipResolver {
        let b = bytes
        let m = BundledClipManifest(voiceID: voice, renderSettingsVersion: BundledClipManifest.currentRenderSettingsVersion, entries: entries)
        return BundledClipResolver(manifest: m, directory: URL(fileURLWithPath: "/bundle"), access: .proWithConsentForTests,
                                   allowedTexts: allowedTexts, readData: { _ in b })
    }

    private func cue(_ text: String, tone: DJPersonality?) -> NarrationCue {
        NarrationCue(id: UUID(), order: 0, group: -1, kind: .transition, text: text, estimatedSeconds: 3, maxSeconds: 20,
                     sourceItemID: nil, source: nil, provenance: nil, presenterTone: tone)
    }

    private func clip(_ r: BundledClipResolver, _ text: String, tone: DJPersonality?, spy: ToneSpy = ToneSpy()) -> RenderedClip? {
        r.clip(for: cue(text, tone: tone), attribution: .presenter, renderer: renderer(spy))
    }

    private func providers(_ cue: NarrationCue, _ r: BundledClipResolver, _ spy: ToneSpy) async -> [String] {
        let b = DJBreak(afterTrack: 0, cues: [cue], attributions: [cue.id: .presenter])
        let outcome = await DJBreakPreparer.render(b, renderer: renderer(spy), userID: "u", stationID: "s",
                                                   cap: .init(main: 15, closingCueID: nil, closing: 4), bundled: r)
        guard case .ready(let p) = outcome else { return [] }
        return p.clips.map(\.audio.providerID)
    }

    private func line(_ tone: DJPersonality, _ index: Int = 0) -> String { EditorialTone.forPersonality(tone).continuation[index] }

    // MARK: the eligible set, pinned to the inventory

    func testEligibleSetIsPinnedToTheInventoryCount() {
        // Inventory tiers 1 and 2 per tone: continuation 8 + atmosphere 20 + greetings 15 + opener setup 15 = 58.
        for tone in tones {
            XCTAssertEqual(BundledClipResolver.eligibleLines(for: tone).count, 58, tone.rawValue)
            XCTAssertEqual(BundledClipResolver.allowedTexts[tone], BundledClipResolver.eligibleLines(for: tone))
        }
        let pairs = tones.map { BundledClipResolver.eligibleLines(for: $0).count }.reduce(0, +)
        XCTAssertEqual(pairs, 232, "tone-keyed lines")
        let unique = Set(tones.flatMap { BundledClipResolver.eligibleLines(for: $0) })
        XCTAssertEqual(unique.count, 231, "unique texts: 'Evening, all.' is in two banks")
        // The inventory's 282 (tiers 1-3) minus the 51 station lines (stationID 8 and opener.station 5
        // per tone; minimal has 4) is 231.
        var station = Set<String>()
        for tone in tones {
            let t = EditorialTone.forPersonality(tone)
            for template in t.stationID + t.opener.station { station.insert(TemplatePool.fill(template, ["station": DJScriptWriter.builtInStationName])!) }
        }
        XCTAssertEqual(station.count, 51)
        XCTAssertEqual(unique.count + station.count, 282)
    }

    func testEligibleLinesAreFixedAndNameNoStation() {
        for tone in tones {
            let t = EditorialTone.forPersonality(tone)
            for text in BundledClipResolver.eligibleLines(for: tone) {
                XCTAssertFalse(text.contains("{") || text.contains("}"), text)
                XCTAssertFalse(text.localizedCaseInsensitiveContains(DJScriptWriter.builtInStationName), text)
            }
            for template in t.closing + t.backAnnounce + t.artistFocus + t.briefingLead + t.briefingOutro {
                XCTAssertFalse(BundledClipResolver.eligibleLines(for: tone).contains(template), template)
            }
        }
    }

    // MARK: station-ID lines are never eligible

    func testStationIDAndOpenerStationLinesAreNeverEligible() {
        for tone in tones {
            let t = EditorialTone.forPersonality(tone)
            for template in t.stationID + t.opener.station {
                for name in [DJScriptWriter.builtInStationName, "Night Bus Electronic", "Morning Calm"] {
                    let text = TemplatePool.fill(template, ["station": name])!
                    XCTAssertFalse(BundledClipResolver.eligibleLines(for: tone).contains(text), text)
                    let e = entry(tone, text)
                    XCTAssertTrue(BundledClipManifest.problems(of: e, allowedTexts: BundledClipResolver.allowedTexts)
                        .contains(.notAConstantPresenterLine(id: e.id)), text)
                    let r = resolver([e])
                    XCTAssertEqual(r.usableCount, 0, text)
                    XCTAssertNil(clip(r, text, tone: tone), text)
                }
                XCTAssertFalse(BundledClipResolver.eligibleLines(for: tone).contains(template), "the raw template")
            }
        }
    }

    // MARK: hit, miss, tone mismatch

    func testEntryForLineAndToneResolves() {
        for tone in tones {
            let text = line(tone)
            let r = resolver([entry(tone, text)])
            XCTAssertEqual(r.usableCount, 1, tone.rawValue)
            let hit = clip(r, text, tone: tone)
            XCTAssertEqual(hit?.audio.providerID, BundledClipResolver.providerID, tone.rawValue)
            XCTAssertEqual(hit?.audio.data, bytes)
            XCTAssertEqual(hit?.audio.seconds, 2.5)
        }
        // An opener setup line (tier 2, not accepted before) resolves too.
        let setup = EditorialTone.warm.opener.setup[.morning]![0]
        XCTAssertNotNil(clip(resolver([entry(.warm, setup)]), setup, tone: .warm))
    }

    func testMissFallsBackToLiveVoiceExactlyAsToday() async {
        let text = line(.upbeat)
        let withBundle = ToneSpy(), without = ToneSpy()
        let hitsNothing = resolver([entry(.upbeat, line(.upbeat, 1))])   // a different line
        let a = await providers(cue(text, tone: .upbeat), hitsNothing, withBundle)
        let b = await providers(cue(text, tone: .upbeat), resolver([]), without)
        XCTAssertEqual(a, [PremiumVoiceRoutes.providerID])
        XCTAssertEqual(a, b)
        XCTAssertEqual(withBundle.received, [text])
        XCTAssertEqual(withBundle.received, without.received, "the proxy path runs unchanged")
        // And the hit does skip the proxy.
        let spy = ToneSpy()
        let hit = await providers(cue(text, tone: .upbeat), resolver([entry(.upbeat, text)]), spy)
        XCTAssertEqual(hit, [BundledClipResolver.providerID])
        XCTAssertTrue(spy.received.isEmpty)
    }

    func testSameTextUnderAnotherToneDoesNotResolve() async {
        let warmOnly = line(.warm)
        XCTAssertFalse(tones.filter { $0 != .warm }.contains { BundledClipResolver.eligibleLines(for: $0).contains(warmOnly) })
        let r = resolver([entry(.warm, warmOnly)])
        XCTAssertNotNil(clip(r, warmOnly, tone: .warm))
        for other in tones where other != .warm { XCTAssertNil(clip(r, warmOnly, tone: other), other.rawValue) }
        XCTAssertNil(clip(r, warmOnly, tone: nil), "a cue with no tone never resolves")
        let spy = ToneSpy()
        let outcome = await providers(cue(warmOnly, tone: .upbeat), r, spy)
        XCTAssertEqual(outcome, [PremiumVoiceRoutes.providerID])
        XCTAssertEqual(spy.received, [warmOnly])

        // An entry that claims another tone for a line that tone does not have never loads.
        let wrongTone = resolver([entry(.upbeat, warmOnly)])
        XCTAssertEqual(wrongTone.usableCount, 0)
        XCTAssertNil(clip(wrongTone, warmOnly, tone: .upbeat))
        XCTAssertNil(clip(wrongTone, warmOnly, tone: .warm))
        XCTAssertTrue(BundledClipManifest.problems(of: entry(.upbeat, warmOnly), allowedTexts: BundledClipResolver.allowedTexts)
            .contains(.notAConstantPresenterLine(id: "upbeat.test")))
        // An entry with a tone that is not a personality has no key.
        let bogus = BundledClipManifest.Entry(id: "x", tone: "classic", text: warmOnly,
                                              textSHA256: BundledClipManifest.textHash(warmOnly), file: "x.m4a", seconds: 2)
        XCTAssertEqual(BundledClipManifest.problems(of: bogus, allowedTexts: BundledClipResolver.allowedTexts), [.unknownTone(id: "x")])
        XCTAssertEqual(resolver([bogus]).usableCount, 0)
    }

    func testALineTwoTonesShareNeedsOneEntryPerTone() {
        let shared = "Evening, all."
        let owners = tones.filter { BundledClipResolver.eligibleLines(for: $0).contains(shared) }
        XCTAssertEqual(Set(owners), [.upbeat, .minimal])
        let onlyUpbeat = resolver([entry(.upbeat, shared)])
        XCTAssertNotNil(clip(onlyUpbeat, shared, tone: .upbeat))
        XCTAssertNil(clip(onlyUpbeat, shared, tone: .minimal), "the other tone has no entry")
        let both = resolver([entry(.upbeat, shared), entry(.minimal, shared)])
        XCTAssertEqual(both.usableCount, 2, "same hash, different tone: not a duplicate")
        XCTAssertNotNil(clip(both, shared, tone: .minimal))
        XCTAssertEqual(BundledClipManifest(voiceID: voice, renderSettingsVersion: BundledClipManifest.currentRenderSettingsVersion,
                                           entries: [entry(.upbeat, shared), entry(.minimal, shared)]).problems(), [])
        // Two entries for the same tone and text stay ambiguous: neither plays.
        XCTAssertEqual(resolver([entry(.upbeat, shared), entry(.upbeat, shared)]).usableCount, 0)
    }

    // MARK: no false match

    func testWhitespaceAndCasingVariantsDoNotMatch() {
        for tone in tones {
            let text = line(tone)
            let r = resolver([entry(tone, text)])
            XCTAssertNotNil(clip(r, text, tone: tone))
            let variants = [text.lowercased(), text.uppercased(), " " + text, text + " ", text + "\n",
                            text.replacingOccurrences(of: " ", with: "  "), String(text.dropLast())]
            for v in variants where v != text {
                XCTAssertNil(clip(r, v, tone: tone), "'\(v)'")
            }
            // `SpeechDelivery.speakable` is the one normalization (times, and "m.." to "m."), so a line
            // plus a stray full stop after an "m" is the same spoken text; it is not a case or space variant.
            let stray = text + "."
            if BundledClipManifest.textHash(stray) != BundledClipManifest.textHash(text) {
                XCTAssertNil(clip(r, stray, tone: tone), "'\(stray)'")
            }
        }
    }

    // MARK: the writer stamps the tone that wrote the line

    func testWriterStampsItsPersonalityOnEveryCue() {
        let tracks = (1...12).map { DJTrack(id: "t\($0)", title: "Song \($0)", artist: "Artist \($0)", origin: .catalog) }
        for tone in tones {
            var writer = DJScriptWriter(cadence: Self.chatty, seed: 11, tone: .forPersonality(tone), shapes: .natural)
            let plan = writer.plan(tracks: tracks, briefing: nil, hour: 9)
            XCTAssertFalse(plan.breaks.isEmpty)
            for b in plan.breaks { for c in b.cues { XCTAssertEqual(c.presenterTone, tone, c.text) } }
        }
        // A bank that is none of the four (a custom or hosted bank) stamps nothing, so it never resolves.
        var custom = EditorialTone.warm
        custom.continuation = ["Stay right there, friend."]
        XCTAssertNil(custom.personality)
        var writer = DJScriptWriter(cadence: Self.chatty, seed: 11, tone: custom, shapes: .natural)
        let plan = writer.plan(tracks: tracks, briefing: nil, hour: 9)
        XCTAssertFalse(plan.breaks.isEmpty)
        for b in plan.breaks { for c in b.cues { XCTAssertNil(c.presenterTone, c.text) } }
        // A tone swap restamps.
        var swap = DJScriptWriter(cadence: Self.chatty, seed: 11, tone: .warm, shapes: .natural)
        swap.setTone(.upbeat)
        for b in swap.plan(tracks: tracks, briefing: nil, hour: 9).breaks { for c in b.cues { XCTAssertEqual(c.presenterTone, .upbeat) } }
    }

    func testPlannedPresenterLineResolvesOnlyForItsWritersTone() async {
        var writer = DJScriptWriter(cadence: Self.chatty, seed: 5, tone: .laidBack, shapes: .natural)
        let tracks = (1...20).map { DJTrack(id: "t\($0)", title: "Song \($0)", artist: "Artist \($0)", origin: .catalog) }
        let plan = writer.plan(tracks: tracks, briefing: nil, hour: 22)
        let pairs = plan.breaks.flatMap { b in b.cues.compactMap { c -> (NarrationCue, DJBreak)? in
            if case .presenter? = b.attributions[c.id], BundledClipResolver.eligibleLines(for: .laidBack).contains(c.text) { return (c, b) }
            return nil } }
        let first = try! XCTUnwrap(pairs.first, "the plan has a bundleable presenter line")
        let right = resolver([entry(.laidBack, first.0.text)])
        let wrong = resolver([entry(.warm, first.0.text)])
        XCTAssertNotNil(right.clip(for: first.0, attribution: .presenter, renderer: renderer(ToneSpy())))
        XCTAssertNil(wrong.clip(for: first.0, attribution: .presenter, renderer: renderer(ToneSpy())))
    }

    // MARK: the shipped manifest is still empty, and old JSON still decodes

    func testShippedManifestStaysEmptyAndResolvesNothing() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/\(BundledClipManifest.resourceName).\(BundledClipManifest.resourceExtension)")
        let shipped = BundledClipManifest.load(contentsOf: url)
        XCTAssertTrue(shipped.entries.isEmpty)
        XCTAssertNil(shipped.voiceID)
        for tone in tones {
            let r = BundledClipResolver(manifest: shipped, directory: URL(fileURLWithPath: "/bundle"), access: .proWithConsentForTests)
            XCTAssertEqual(r.usableCount, 0)
            XCTAssertNil(clip(r, line(tone), tone: tone))
        }
    }

    func testCueJSONWithoutAToneStillDecodes() throws {
        let c = cue("Stay right there.", tone: nil)
        let data = try JSONEncoder().encode(c)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("presenterTone"))
        XCTAssertEqual(try JSONDecoder().decode(NarrationCue.self, from: data), c)
        let stamped = cue("Stay right there.", tone: .minimal)
        XCTAssertEqual(try JSONDecoder().decode(NarrationCue.self, from: JSONEncoder().encode(stamped)).presenterTone, .minimal)
    }
}
