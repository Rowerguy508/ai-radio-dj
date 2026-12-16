import XCTest
@testable import AeroDJCore

// Pins BundledClipManifest.currentRenderSettingsVersion to the settings the TTS proxy
// actually sends today (DEFAULT_MODEL_ID and VOICE_SETTINGS in services/aerodj-tts/src/handler.ts).
// The test reads that file the same way BackgroundQueueTailTests reads app sources, so a change
// on either side fails. Nothing here renders audio or spends anything.

final class BundledClipRenderSettingsVersionTests: XCTestCase {
    /// Repo root: this file lives at ios/AeroDJCore/Tests/AeroDJCoreTests/.
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.repo.appendingPathComponent(path), encoding: .utf8)
    }

    private func firstGroup(_ text: String, _ pattern: String, _ label: String) throws -> String {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..., in: text)
        let match = try XCTUnwrap(regex.firstMatch(in: text, range: range), label)
        let g = try XCTUnwrap(Range(match.range(at: 1), in: text), label)
        return String(text[g])
    }

    /// The constant must equal the default model and VOICE_SETTINGS the proxy sends for that model
    /// (`eleven_flash_v2_5` is a v2-family model, so `voiceSettingsFor` returns `VOICE_SETTINGS`).
    func testTheConstantMatchesTheProxyDefaultSettings() throws {
        let proxy = try source("services/aerodj-tts/src/handler.ts")
        let model = try firstGroup(proxy, #"const DEFAULT_MODEL_ID = '([^']+)'"#, "DEFAULT_MODEL_ID")
        let settings = try firstGroup(proxy,
                                      #"export const VOICE_SETTINGS = Object\.freeze\(\{([^}]+)\}\)"#,
                                      "VOICE_SETTINGS")
        let stability = try firstGroup(settings, #"stability:\s*([0-9.]+)"#, "stability")
        let similarity = try firstGroup(settings, #"similarity_boost:\s*([0-9.]+)"#, "similarity_boost")
        let speed = try firstGroup(settings, #"speed:\s*([0-9.]+)"#, "speed")
        let expected = "\(model);stability=\(stability);similarity=\(similarity);speed=\(speed)"
        XCTAssertEqual(BundledClipManifest.currentRenderSettingsVersion, expected,
                       "currentRenderSettingsVersion must match DEFAULT_MODEL_ID and VOICE_SETTINGS in services/aerodj-tts/src/handler.ts")
        XCTAssertEqual(model, "eleven_flash_v2_5")
        XCTAssertFalse(settings.contains("style") || settings.contains("speaker_boost"),
                       "style and use_speaker_boost are deliberately omitted (API defaults); they are not part of the version string")
    }
}
