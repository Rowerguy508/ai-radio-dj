import XCTest
@testable import AeroDJCore

/// #465 item 10 (onboarding, -Nova) pinned the prompt view's own literals. #625 changes
/// `LocalAreaConsentCopy` (and the Tune card title) per build. The view still only references
/// that copy; its own literals stay the layout-pass strings.
final class LocalAreaPromptCopyTests: XCTestCase {
    /// privacy.md line 41, the geocoding sentence, word for word.
    private let appleGeocodingSentence = "To find the name of your city or region, OnAirly uses Apple's geocoding service, which works over the network: it sends Apple the rounded coordinate when you allow approximate location, or the city or ZIP you type."
    /// The next sentence. privacy.md's markdown link is spelled out for a prompt.
    private let appleHandlesSentence = "Apple handles WeatherKit and geocoding data under Apple's Privacy Policy (https://www.apple.com/legal/privacy/)."
    private let nothingElse = "Nothing else leaves your device for this feature."
    private let newsSentence = "Your city or region is sent to the news source."
    private let cloudVoiceSentences = "Your coordinates and your location itself are never sent to the voice service. If you turn on the cloud voice, the words of weather and news lines are sent to it, and a local headline can name your city or area."
    /// Shared plist purpose. Weather in every build, local news in the tester build.
    private let locationPurpose = "OnAirly uses your approximate location, only while the app is open, to mention local weather and news between songs."
    private let weatherLeadIn = "OnAirly can mention your local weather between songs. It uses your approximate location only, while the app is open."
    private let newsLeadIn = "OnAirly can mention your local weather and headlines between songs. It uses your approximate location only, while the app is open."

    func testConsentCopyForThisBuild() {
        XCTAssertEqual(LocalAreaConsentCopy.version, 2)
        XCTAssertEqual(LocalAreaConsentCopy.useApproximate, "Use approximate location")
        XCTAssertEqual(LocalAreaConsentCopy.enterPlace, "Enter a city or ZIP instead")
        XCTAssertEqual(LocalAreaConsentCopy.notNow, "Not now")
        XCTAssertEqual(LocalAreaConsentCopy.placeFieldPrompt, "City or ZIP")
        XCTAssertEqual(LocalAreaConsentCopy.usageDescription, [locationPurpose, appleGeocodingSentence, appleHandlesSentence].joined(separator: " "))
        XCTAssertTrue(LocalAreaConsentCopy.usageDescription.hasPrefix(locationPurpose + " "))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(appleGeocodingSentence))
        XCTAssertTrue(LocalAreaConsentCopy.usageDescription.contains(appleGeocodingSentence))
        XCTAssertFalse(LocalAreaConsentCopy.body.hasPrefix(locationPurpose), "the in-app body is not the system purpose string")

        #if AERODJ_TESTER_VOICE && !AERODJ_OWNER_AB
        XCTAssertEqual(LocalAreaConsentCopy.title, "Local weather and news?")
        XCTAssertEqual(LocalFactsCopy.title, "Local weather & news")
        XCTAssertEqual(LocalAreaConsentCopy.body, [newsLeadIn, appleGeocodingSentence, appleHandlesSentence, newsSentence, cloudVoiceSentences].joined(separator: " "))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(newsSentence))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(cloudVoiceSentences))
        XCTAssertFalse(LocalAreaConsentCopy.body.contains(nothingElse))
        #elseif AERODJ_OWNER_AB || AERODJ_TESTER_VOICE
        // Owner A/B, including both flags: news is not compiled; this build can offer a cloud voice.
        XCTAssertEqual(LocalAreaConsentCopy.title, "Local weather?")
        XCTAssertEqual(LocalFactsCopy.title, "Local weather")
        XCTAssertEqual(LocalAreaConsentCopy.body, [weatherLeadIn, appleGeocodingSentence, appleHandlesSentence, cloudVoiceSentences].joined(separator: " "))
        XCTAssertFalse(LocalAreaConsentCopy.body.contains(newsSentence))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(cloudVoiceSentences))
        XCTAssertFalse(LocalAreaConsentCopy.body.contains(nothingElse))
        #else
        XCTAssertEqual(LocalAreaConsentCopy.title, "Local weather?")
        XCTAssertEqual(LocalFactsCopy.title, "Local weather")
        XCTAssertEqual(LocalAreaConsentCopy.body, [weatherLeadIn, appleGeocodingSentence, appleHandlesSentence, nothingElse].joined(separator: " "))
        #endif
    }

    /// Version 2. The App Store in-app prompt names Apple geocoding and does not mention
    /// news or the cloud voice. The shared purpose string does name news, because tester
    /// builds use the same plist for local news. Other compilations are pinned above.
    func testVersionIs2AndStoreVariantNamesAppleGeocodingNotNewsOrCloudVoice() throws {
        XCTAssertEqual(LocalAreaConsentCopy.version, 2)
        let privacy = try privacyPolicy()
        XCTAssertTrue(privacy.contains(appleGeocodingSentence), "privacy.md geocoding sentence drifted")
        XCTAssertTrue(privacy.contains("Apple handles WeatherKit and geocoding data under [Apple's Privacy Policy](https://www.apple.com/legal/privacy/)."))
        XCTAssertEqual(LocalAreaConsentCopy.usageDescription, [locationPurpose, appleGeocodingSentence, appleHandlesSentence].joined(separator: " "))
        #if !AERODJ_OWNER_AB && !AERODJ_TESTER_VOICE
        let inApp = [LocalAreaConsentCopy.title, LocalAreaConsentCopy.body, LocalFactsCopy.title].joined(separator: "\n")
        XCTAssertTrue(LocalAreaConsentCopy.body.contains("Apple's geocoding service"))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(appleGeocodingSentence))
        XCTAssertTrue(LocalAreaConsentCopy.body.contains(nothingElse))
        XCTAssertFalse(inApp.localizedCaseInsensitiveContains("news"))
        XCTAssertFalse(inApp.localizedCaseInsensitiveContains("cloud voice"))
        XCTAssertFalse(inApp.localizedCaseInsensitiveContains("voice service"))
        XCTAssertFalse(LocalAreaConsentCopy.usageDescription.localizedCaseInsensitiveContains("cloud voice"))
        #endif
    }

    private func privacyPolicy() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("docs/site/privacy.md"), encoding: .utf8)
    }

    /// The app view's own string literals, read from the source: exactly the strings and
    /// identifiers it had on integration 1072d46c, none added, none changed, none removed.
    /// Every other piece of text it shows comes from `LocalAreaConsentCopy`, pinned above.
    func testThePromptViewHasTheSameStringLiteralsAndCopyReferences() throws {
        let source = try promptSource()
        let literals = matches(#""((?:[^"\\]|\\.)*)""#, in: source)
        XCTAssertEqual(literals, [
            "", // `place` starts empty
            "localArea.place",
            "Use letters, numbers, spaces and commas only.",
            "Save",
            "localArea.save",
            "localArea.approximate",
            "localArea.manual",
            "localArea.notNow",
        ])
        let copy = matches(#"LocalAreaConsentCopy\.(\w+)"#, in: source)
        XCTAssertEqual(copy, ["title", "body", "placeFieldPrompt", "useApproximate", "enterPlace", "notNow"])
        // The actions: each button still calls exactly what it called.
        for call in ["store.chooseApproximate()", "await location.requestWhenInUse()", "store.decline()",
                     "store.chooseManual(place)", "Button(\"Save\", action: saveTyped)",
                     "Button(LocalAreaConsentCopy.enterPlace) { typing = true }"] {
            XCTAssertTrue(source.contains(call), "missing \(call)")
        }
    }

    private func promptSource() throws -> String {
        // ios/AeroDJCore/Tests/AeroDJCoreTests/ -> ios/AeroDJ/LocalAreaPrompt.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/LocalAreaPrompt.swift")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("app source not next to the package: \(url.path)")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func matches(_ pattern: String, in text: String) -> [String] {
        // Comments may quote button names; only code lines count.
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }
}
