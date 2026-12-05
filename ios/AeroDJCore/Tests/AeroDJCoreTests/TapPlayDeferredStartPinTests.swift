import Foundation
import XCTest
@testable import AeroDJCore

/// #145 follow-up (-Fry): `TapPlaySequence.run(reserve:...)` takes `loadedButDeferred` with no
/// default, and both live callers pass `LoadedButDeferredStart.isLoadedButDeferred`. The app target
/// does not build on Linux, so these are source-text pins (the compiler enforces the required
/// parameter; these pin the intent and the two live call sites). Linux green is not device evidence.
final class TapPlayDeferredStartPinTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Every `TapPlaySequence.run(` call in `text`: from its opening parenthesis to the matching one.
    private func calls(in text: String) -> [String] {
        var found: [String] = []
        var from = text.startIndex
        while let hit = text.range(of: "TapPlaySequence.run(", range: from..<text.endIndex) {
            var depth = 1
            var i = hit.upperBound
            while i < text.endIndex, depth > 0 {
                if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                i = text.index(after: i)
            }
            found.append(String(text[hit.upperBound..<i]))
            from = i
        }
        return found
    }

    func testTheDeferredStartParameterIsRequired() throws {
        let text = try source("AeroDJCore/Sources/AeroDJCore/Playback/TapPlayOrdering.swift")
        let lines = text.components(separatedBy: "\n").filter { $0.contains("loadedButDeferred:") && $0.contains("->") }
        XCTAssertEqual(lines.count, 1, "one declaration of the parameter")
        let declaration = try XCTUnwrap(lines.first)
        XCTAssertFalse(declaration.contains("="), "no default value: \(declaration)")
        XCTAssertTrue(text.contains("loadedButDeferred: @MainActor (any Error) -> Bool\n"))
    }

    func testTheSongTapPathPassesTheDeferredStartCheck() throws {
        let runs = calls(in: try source("AeroDJ/PlaybackActions.swift"))
        XCTAssertEqual(runs.count, 1, "PlaybackActions has one TapPlaySequence.run call")
        XCTAssertTrue(runs.allSatisfy { $0.contains("loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred") })
    }

    func testTheStationQueueStartPassesTheDeferredStartCheck() throws {
        let runs = calls(in: try source("AeroDJ/StationQueuePlayer.swift"))
        XCTAssertEqual(runs.count, 1, "StationQueuePlayer has one TapPlaySequence.run call")
        XCTAssertTrue(runs.allSatisfy { $0.contains("loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred") })
    }

    /// No other app file may call the ordered `run` without the check.
    func testNoOtherAppFileCallsTheOrderedRunWithoutTheCheck() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for call in calls(in: text) where call.contains("reserve:") {
                checked += 1
                XCTAssertTrue(call.contains("loadedButDeferred:"), "\(url.lastPathComponent) omits loadedButDeferred")
            }
        }
        XCTAssertEqual(checked, 2, "exactly the two live call sites")
    }

    /// Behavior the check exists for: a recognised held-start throw keeps the new queue's break
    /// prep (not released) and is rethrown; any other throw releases.
    @MainActor
    func testARecognisedHeldStartKeepsBreakPrepAndAnyOtherThrowReleases() async {
        struct Other: Error {}
        var events: [String] = []
        do {
            _ = try await TapPlaySequence.run(
                reserve: { 1 },
                play: { throw LoadedButDeferredStart.onHold },
                scheduleBreakPrep: { _ in events.append("schedule"); return Task {} },
                release: { _ in events.append("release") },
                loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
            XCTFail("rethrows")
        } catch { XCTAssertEqual(error as? LoadedButDeferredStart, .onHold) }
        XCTAssertEqual(events, ["schedule"])
        events = []
        do {
            _ = try await TapPlaySequence.run(
                reserve: { 1 },
                play: { throw Other() },
                scheduleBreakPrep: { _ in events.append("schedule"); return Task {} },
                release: { _ in events.append("release") },
                loadedButDeferred: LoadedButDeferredStart.isLoadedButDeferred)
            XCTFail("rethrows")
        } catch { XCTAssertTrue(error is Other) }
        XCTAssertEqual(events, ["release"])
    }
}
