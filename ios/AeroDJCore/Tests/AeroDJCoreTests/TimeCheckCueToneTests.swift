import XCTest
@testable import AeroDJCore

// `DJBreakPreparer.cue(_:saying:)` rebuilds the planned time-check cue with its render-time words.
// It must keep the planned cue's `presenterTone` (#741), or a line from the tone bank would lose the
// tone half of its bundled-clip key. Today a time check carries a `{time}` slot, so it is never
// bundle-eligible; this pins the carry so it cannot silently drop if that changes. No audio, no spend.

final class TimeCheckCueToneTests: XCTestCase {
    private func planned(tone: DJPersonality?, text: String = "It's {time}.") -> NarrationCue {
        NarrationCue(id: UUID(), order: 3, group: -1, kind: .transition, text: text, estimatedSeconds: 3, maxSeconds: 10,
                     sourceItemID: nil, source: nil, provenance: nil, expiresAt: Date(timeIntervalSince1970: 1_000), presenterTone: tone)
    }

    func testTheRenderTimeCueKeepsThePlannedTone() {
        for tone in DJPersonality.allCases {
            let spoken = DJBreakPreparer.cue(planned(tone: tone), saying: "Almost 8.")
            XCTAssertEqual(spoken.presenterTone, tone, tone.rawValue)
            XCTAssertEqual(spoken.text, "Almost 8.")
        }
    }

    func testANilToneStaysNil() {
        XCTAssertNil(DJBreakPreparer.cue(planned(tone: nil), saying: "Almost 8.").presenterTone)
    }

    func testTheOtherPlannedFieldsAreStillCarried() {
        let p = planned(tone: .warm)
        let spoken = DJBreakPreparer.cue(p, saying: "Almost 8.")
        XCTAssertEqual(spoken.id, p.id)
        XCTAssertEqual(spoken.order, p.order)
        XCTAssertEqual(spoken.expiresAt, p.expiresAt)
        XCTAssertEqual(spoken.kind, p.kind)
    }

    /// If a fixed line of a tone ever came through `cue(_:saying:)`, it still resolves under its own tone
    /// and only that tone (the tone is what the lookup key uses).
    func testAnEligibleLineStillResolvesByItsToneAfterTheRebuild() throws {
        let tone = DJPersonality.upbeat
        let line = try XCTUnwrap(BundledClipResolver.eligibleLines(for: tone).sorted().first)
        let h = BundledClipManifest.textHash(line)
        let entry = BundledClipManifest.Entry(id: "t", tone: tone.rawValue, text: line, textSHA256: h, file: "t.m4a", seconds: 2)
        let manifest = BundledClipManifest(voiceID: "voice-A", renderSettingsVersion: BundledClipManifest.currentRenderSettingsVersion, entries: [entry])
        let data = Data("m4a".utf8)
        let resolver = BundledClipResolver(manifest: manifest, directory: URL(fileURLWithPath: "/bundle"),
                                           access: .proWithConsentForTests, readData: { _ in data })
        let renderer = VoiceRenderer(routes: [VoiceRoute(providerID: PremiumVoiceRoutes.providerID, provider: DJFakeVoice(),
                                                         voice: VoiceProfile(id: "voice-A", name: "Paid"), leavesDevice: true)],
                                     budget: VoiceBudget(dailyCapMicrodollars: 0), cache: InMemoryAudioCache(), revocations: NarrationRevocations())
        let rebuilt = DJBreakPreparer.cue(planned(tone: tone, text: "{x}"), saying: line)
        XCTAssertNotNil(resolver.clip(for: rebuilt, attribution: .presenter, renderer: renderer))
        let other = DJBreakPreparer.cue(planned(tone: .minimal, text: "{x}"), saying: line)
        XCTAssertNil(resolver.clip(for: other, attribution: .presenter, renderer: renderer), "same text, another tone: a miss")
        let dropped = DJBreakPreparer.cue(planned(tone: nil, text: "{x}"), saying: line)
        XCTAssertNil(resolver.clip(for: dropped, attribution: .presenter, renderer: renderer), "no tone: a miss")
    }
}
