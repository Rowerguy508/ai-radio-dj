import XCTest

/// Source pins for the talk-over station-switch race at the same index (e.g. index 0 on both
/// stations). `TalkoverCoordinator` is app-target code (AVFoundation, MusicKit), so it is not
/// compiled here; these pins read its source, the same way `DJSessionRouteTests` does. The
/// behavioral check needs the Xcode/iOS run.
final class TalkoverStationSwitchRaceTests: XCTestCase {
    private func appSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text between `signature`'s opening brace and its matching closing brace.
    private func body(_ source: String, _ signature: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: signature), "missing \(signature)")
        let open = try XCTUnwrap(source.range(of: "{", range: start.upperBound..<source.endIndex))
        var depth = 1
        var i = open.upperBound
        while i < source.endIndex {
            let c = source[i]
            if c == "{" { depth += 1 } else if c == "}" { depth -= 1; if depth == 0 { break } }
            i = source.index(after: i)
        }
        return String(source[open.upperBound..<i])
    }

    func testTheClaimCapturesTheBoundaryKeyBeforeTheTake() throws {
        let tick = try body(appSource("TalkoverCoordinator.swift"), "private func tick()")
        let capture = try XCTUnwrap(tick.range(of: "takenKey = key(k)"))
        XCTAssertTrue(tick.contains("takenQueueGeneration = music.queueGeneration"), "the queue is captured too")
        XCTAssertTrue(tick.contains("book.claim(key(k))"), "BackgroundQueueTailTests pins this literal")
        let spawn = try XCTUnwrap(tick.range(of: "taking = Task"))
        XCTAssertLessThan(capture.lowerBound, spawn.lowerBound, "captured before the take can suspend")
        let take = try body(appSource("TalkoverCoordinator.swift"), "private func take(")
        let local = try XCTUnwrap(take.range(of: "let expectedKey = self.takenKey ?? key(k)"))
        XCTAssertNotNil(take.range(of: "let expectedQueueGeneration = self.takenQueueGeneration ?? music.queueGeneration"))
        let firstAwait = try XCTUnwrap(take.range(of: "await djSession.breakIsReady(afterTrack: k)"))
        XCTAssertLessThan(local.lowerBound, firstAwait.lowerBound, "the take reads its key before its first await")
    }

    func testBothAwaitsInTheTakeRecheckTheTrackAndTheQueue() throws {
        let take = try body(appSource("TalkoverCoordinator.swift"), "private func take(")
        let guardText = "guard token == generation, song?.index == k, sameBoundary(k, expectedKey, expectedQueueGeneration) else {"
        XCTAssertEqual(take.components(separatedBy: guardText).count - 1, 2, "both awaits re-check the key and the queue")
        let ready = try XCTUnwrap(take.range(of: "await djSession.breakIsReady(afterTrack: k)"))
        let afterReady = try XCTUnwrap(take.range(of: guardText))
        let boundary = try XCTUnwrap(take.range(of: "await djSession.naturalBoundary(afterTrack: k)"))
        let afterBoundary = try XCTUnwrap(take.range(of: guardText, range: boundary.upperBound..<take.endIndex))
        let held = try XCTUnwrap(take.range(of: "held = (k, prepared)"))
        XCTAssertLessThan(ready.upperBound, afterReady.lowerBound)
        XCTAssertLessThan(afterReady.upperBound, boundary.lowerBound)
        XCTAssertLessThan(boundary.upperBound, afterBoundary.lowerBound)
        XCTAssertLessThan(afterBoundary.upperBound, held.lowerBound, "checked before anything is held")
        // A stale take never releases or drops by the new station's key/index.
        XCTAssertFalse(take.contains("book.release(key(k))"))
        // Another queue or track at k (a station switch, even to the same track ID): release only
        // this take's claim; the session's break at k belongs to the new station.
        let stale = String(take[afterBoundary.upperBound..<held.lowerBound])
        let changed = try XCTUnwrap(stale.range(of: "if !sameBoundary(k, expectedKey, expectedQueueGeneration) {"))
        let release = try XCTUnwrap(stale.range(of: "book.release(expectedKey)"))
        let drop = try XCTUnwrap(stale.range(of: "djSession.talkoverDropped(afterTrack: k)"))
        XCTAssertLessThan(changed.upperBound, release.lowerBound)
        XCTAssertLessThan(release.upperBound, drop.lowerBound, "dropped only when the boundary is unchanged")
    }

    func testTheSameBoundaryNeedsTheSameTrackAndTheSameQueue() throws {
        let same = try body(appSource("TalkoverCoordinator.swift"), "private func sameBoundary(")
        XCTAssertTrue(same.contains("key(k) == takenKey && music.queueGeneration == takenQueueGeneration"),
                      "same track ID at index 0 on a new station still fails on the queue")
        let service = try appSource("MusicKitService.swift")
        XCTAssertTrue(service.contains("var queueGeneration: Int { attempts.queueGeneration }"), "read-only")
    }

    func testAnArmedRunAbortsWhenTheTrackOrTheQueueChangedAtTheSameIndex() throws {
        let source = try appSource("TalkoverCoordinator.swift")
        let still = try body(source, "private func stillArmed(_ k: Int")
        XCTAssertTrue(still.contains("&& sameBoundary(k, expectedKey, expectedQueueGeneration)"), "checked before the duck and before the voice")
        let wait = try body(source, "private func waitOnSongClock(")
        XCTAssertTrue(wait.contains("song?.index == k, sameBoundary(k, expectedKey, expectedQueueGeneration)"))
        let take = try body(source, "private func take(")
        // Both song-clock waits and both armed checks get this take's own immutable locals.
        XCTAssertEqual(take.components(separatedBy: "expectedKey: expectedKey, expectedQueueGeneration: expectedQueueGeneration)").count - 1, 4)
    }

    /// Sentinel's pre-review of eb7550f9: `take` returns right after starting `voiceTask`, which
    /// clears `taking`, so a later claim (a station switch to the same index and track ID) can
    /// overwrite the stored `takenKey` / `takenQueueGeneration` before the voice task's hop runs.
    /// The voice task must therefore capture and check `take`'s immutable locals.
    func testTheVoiceTaskChecksTheTakesOwnCapturedKeyAndQueue() throws {
        let source = try appSource("TalkoverCoordinator.swift")
        let take = try body(source, "private func take(")
        XCTAssertTrue(take.contains("let expectedKey = self.takenKey ?? key(k)"))
        XCTAssertTrue(take.contains("let expectedQueueGeneration = self.takenQueueGeneration ?? music.queueGeneration"))
        XCTAssertFalse(take.contains("let takenKey"), "no local shares a name with the stored property")
        XCTAssertFalse(take.contains("let takenQueueGeneration"), "no local shares a name with the stored property")
        let voice = try XCTUnwrap(take.range(of: "let voiceTask = Task"))
        let task = String(take[voice.lowerBound...])
        XCTAssertTrue(task.hasPrefix("let voiceTask = Task { @MainActor [weak self, expectedKey, expectedQueueGeneration] in"),
                      "explicit capture of the take's locals")
        XCTAssertTrue(task.contains("self.sameBoundary(k, expectedKey, expectedQueueGeneration) else {"))
        XCTAssertFalse(task.contains("takenKey"), "the voice task never reads the stored key")
        XCTAssertFalse(task.contains("takenQueueGeneration"), "the voice task never reads the stored queue generation")
        XCTAssertFalse(task.contains("sameTrack"))
        // Nothing outside `take` compares against the stored values.
        XCTAssertFalse(source.contains("sameTrack"))
    }
}
