import Foundation
import XCTest
@testable import AeroDJCore

/// #526 G3 (-Nova): gap-break clips decoded before the boundary are reused at play, and stale
/// pre-decoded players are dropped on take, overwrite or clear.
final class GapBreakPredecodeCacheTests: XCTestCase {
    private final class FakePlayer {
        let name: String
        init(_ name: String) { self.name = name }
    }

    private let a = Data([1, 1, 1])
    private let b = Data([2, 2, 2])
    private let c = Data([3, 3, 3])

    func testPredecodedClipsAreReusedInOrder() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 4, clips: [a, b], players: [FakePlayer("a"), FakePlayer("b")])
        XCTAssertEqual(cache.count, 2)
        let taken = cache.take(afterTrack: 4, clips: [a, b])
        XCTAssertEqual(taken.map { $0?.name }, ["a", "b"], "play reuses the players decoded before the boundary")
        XCTAssertTrue(cache.isEmpty, "the take consumes the cache")
        XCTAssertNil(cache.afterTrack)
    }

    func testClipNotPredecodedDecodesOnDemand() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        XCTAssertEqual(cache.take(afterTrack: 4, clips: [a, b]).map { $0?.name }, [nil, nil],
                       "nothing pre-decoded (a direct play): every clip decodes at play")
        cache.store(afterTrack: 4, clips: [a], players: [FakePlayer("a")])
        // A time-check line inserted after the pre-decode: `a` is reused, `c` decodes at play.
        XCTAssertEqual(cache.take(afterTrack: 4, clips: [c, a]).map { $0?.name }, [nil, "a"])
    }

    func testNarrowedBreakReusesOnlyTheClipsItKept() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 2, clips: [a, b, c], players: [FakePlayer("a"), FakePlayer("b"), FakePlayer("c")])
        XCTAssertEqual(cache.take(afterTrack: 2, clips: [a, c]).map { $0?.name }, ["a", "c"])
        XCTAssertTrue(cache.isEmpty, "the dropped clip's player is released with the take")
    }

    func testFailedPredecodeIsNotStored() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 1, clips: [a, b], players: [FakePlayer("a"), nil])
        XCTAssertEqual(cache.take(afterTrack: 1, clips: [a, b]).map { $0?.name }, ["a", nil],
                       "a clip that failed to pre-decode is decoded again at play, which applies its own rule")
        cache.store(afterTrack: 1, clips: [a], players: [FakePlayer("a"), FakePlayer("b")])
        XCTAssertTrue(cache.isEmpty, "a count mismatch stores nothing")
    }

    func testOtherBoundaryIsNotReused() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 3, clips: [a], players: [FakePlayer("a")])
        XCTAssertEqual(cache.take(afterTrack: 4, clips: [a]).map { $0?.name }, [nil],
                       "players decoded for another boundary are never played")
        XCTAssertTrue(cache.isEmpty)
    }

    func testOverwriteReplacesEarlierPredecode() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 3, clips: [a], players: [FakePlayer("old")])
        cache.store(afterTrack: 5, clips: [b], players: [FakePlayer("new")])
        XCTAssertEqual(cache.afterTrack, 5)
        XCTAssertEqual(cache.count, 1, "the earlier boundary's players are dropped")
        XCTAssertEqual(cache.take(afterTrack: 5, clips: [a, b]).map { $0?.name }, [nil, "new"])
    }

    func testClearDropsStoredPlayers() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 7, clips: [a, b], players: [FakePlayer("a"), FakePlayer("b")])
        cache.clear()
        XCTAssertTrue(cache.isEmpty)
        XCTAssertNil(cache.afterTrack)
        XCTAssertEqual(cache.take(afterTrack: 7, clips: [a, b]).map { $0?.name }, [nil, nil])
    }

    func testEachStoredPlayerIsHandedOutOnce() {
        var cache = GapBreakPredecodeCache<FakePlayer>()
        cache.store(afterTrack: 1, clips: [a], players: [FakePlayer("a")])
        XCTAssertEqual(cache.take(afterTrack: 1, clips: [a, a]).map { $0?.name }, ["a", nil],
                       "a repeated clip gets the stored player once; the repeat decodes its own")
    }

    /// Source check: the app's pre-decode path makes players only through `decodeTalkover`
    /// (`AVAudioPlayer(data:)`, no `prepareToPlay()`), and never touches `AVAudioSession`.
    func testAppPredecodePathHasNoSessionCalls() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let adapter = try String(contentsOf: ios.appendingPathComponent("AeroDJ/InterludePlaybackAdapter.swift"), encoding: .utf8)
        let deps = try String(contentsOf: ios.appendingPathComponent("AeroDJ/AppDependencies.swift"), encoding: .utf8)
        func body(after marker: String, in source: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker), marker).upperBound
            let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start..<source.endIndex)).upperBound
            return String(source[start..<end])
        }
        let predecode = try body(after: "func predecodeGapBreak(clips: [Data], afterTrack k: Int) {", in: adapter)
        XCTAssertTrue(predecode.contains("decodeTalkover(clips)"))
        for banned in ["AVAudioSession", "prepareToPlay", "setActive", "setCategory"] {
            XCTAssertFalse(predecode.contains(banned), "predecodeGapBreak must not call \(banned)")
        }
        let decode = try body(after: "func decodeTalkover(_ clips: [Data]) -> [AVAudioPlayer?] {", in: adapter)
        XCTAssertTrue(decode.contains("AVAudioPlayer(data: data)"))
        for banned in ["AVAudioSession", "prepareToPlay"] {
            XCTAssertFalse(decode.contains(banned), "decodeTalkover must not call \(banned)")
        }
        let wiring = try body(after: "private static func predecodeGapBreaks(preparer: DJBreakPreparer, purger: NarrationPurger,", in: deps)
        XCTAssertTrue(wiring.contains("readyClips(afterTrack: k)"))
        XCTAssertTrue(wiring.contains("interlude.predecodeGapBreak(clips: clips, afterTrack: k, ifNotRevokedSince: revocation)"))
        XCTAssertFalse(wiring.contains("AVAudioSession"))
        XCTAssertTrue(adapter.contains("let predecoded = gapPredecode.take(afterTrack: afterTrack, clips: clips)"),
                      "play consumes the pre-decode for its own boundary")
    }

    /// Echo's pre-review (-Nova): a consent revoke or personal-data purge drops the pre-decoded
    /// clips, and a pre-decode read that started before it cannot store them again.
    func testAppClearsPredecodedClipsOnRevokeAndPurge() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let adapter = try String(contentsOf: ios.appendingPathComponent("AeroDJ/InterludePlaybackAdapter.swift"), encoding: .utf8)
        let deps = try String(contentsOf: ios.appendingPathComponent("AeroDJ/AppDependencies.swift"), encoding: .utf8)
        func body(after marker: String, in source: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker), marker).upperBound
            let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start..<source.endIndex)).upperBound
            return String(source[start..<end])
        }
        let clear = try body(after: "func clearPredecodedGapBreak() {", in: adapter)
        XCTAssertTrue(clear.contains("gapPredecodeRevocation += 1"))
        XCTAssertTrue(clear.contains("gapPredecode.clear()"))
        let guarded = try body(after: "func predecodeGapBreak(clips: [Data], afterTrack k: Int, ifNotRevokedSince revocation: Int) -> Bool {", in: adapter)
        XCTAssertTrue(guarded.contains("guard revocation == gapPredecodeRevocation else { return false }"))
        // The session's revoke stop hook (consent, deletion, commentary off) clears, even while idle.
        let stop = try body(after: "nonisolated func stopCurrentInterlude(reason: InterludeStopReason, afterTrack: Int? = nil) {", in: adapter)
        XCTAssertTrue(stop.contains("if reason == .sourceRevoked { self.clearPredecodedGapBreak() }"))
        // Every completed purge on the purger's feed clears (item purge, purge-all / PersonalDataReset).
        let wiring = try body(after: "private static func predecodeGapBreaks(preparer: DJBreakPreparer, purger: NarrationPurger,", in: deps)
        XCTAssertTrue(wiring.contains("for await _ in purger.feed.updates() { interlude.clearPredecodedGapBreak() }"))
        // A skipped prepared break (revoke, cloud-voice decline, purge, cancel) drops its clips.
        XCTAssertTrue(wiring.contains("|| reason == .sourceRevoked || reason == .paidVoiceRevoked"))
        XCTAssertTrue(wiring.contains("interlude.gapPredecodedAfterTrack == k"))
        XCTAssertTrue(wiring.contains("let revocation = interlude.gapPredecodeRevocation"))
        for text in [clear, guarded, stop, wiring] {
            XCTAssertFalse(text.contains("AVAudioSession"), "revoke/purge clearing adds no session call")
        }
        XCTAssertEqual(deps.components(separatedBy: "predecodeGapBreaks(preparer: preparer, purger: purger, interlude: interlude)").count - 1, 2,
                       "wired in the live and the test-station composition, after the purger exists")
    }
    /// Atlas's pre-review (-Nova): a cancel or abandon while the pre-decode read is in flight,
    /// with nothing stored yet, must still stop that read from storing the dropped clips.
    /// The adapter is app-only, so this models its revocation rule (every clear bumps the
    /// counter, and the guarded store refuses an older token) and checks the adapter's source.
    func testCancelWhilePredecodeReadInFlightDropsClips() throws {
        final class AdapterModel {
            var cache = GapBreakPredecodeCache<FakePlayer>()
            private(set) var revocation = 0
            var afterTrack: Int? { cache.afterTrack }
            func clearPredecodedGapBreak() { revocation += 1; cache.clear() }
            @discardableResult
            func store(afterTrack k: Int, clips: [Data], players: [FakePlayer?], ifNotRevokedSince token: Int) -> Bool {
                guard token == revocation else { return false }
                cache.store(afterTrack: k, clips: clips, players: players)
                return true
            }
        }
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let adapter = try String(contentsOf: ios.appendingPathComponent("AeroDJ/InterludePlaybackAdapter.swift"), encoding: .utf8)
        // The rule the model copies is the adapter's.
        let clear = try XCTUnwrap(adapter.range(of: "func clearPredecodedGapBreak() {")).upperBound
        let clearEnd = try XCTUnwrap(adapter.range(of: "\n    }\n", range: clear..<adapter.endIndex)).lowerBound
        let clearBody = String(adapter[clear..<clearEnd])
        XCTAssertTrue(clearBody.contains("gapPredecodeRevocation += 1"), "a clear bumps the counter even from an empty cache")
        XCTAssertTrue(adapter.contains("guard revocation == gapPredecodeRevocation else { return false }"))

        // .prepared(k): the read takes its token, then awaits readyClips(k). Nothing stored yet.
        let model = AdapterModel()
        let token = model.revocation
        XCTAssertNil(model.afterTrack, "nothing is stored while the read is in flight")
        // Station change / stop mid-read: .skipped(k, .cancelled) clears from the empty state.
        model.clearPredecodedGapBreak()
        XCTAssertEqual(model.revocation, token + 1, "clearing an empty cache still bumps the counter")
        // The read returns k's clips and tries to store them with the earlier token.
        XCTAssertFalse(model.store(afterTrack: 4, clips: [a, b], players: [FakePlayer("a"), FakePlayer("b")], ifNotRevokedSince: token),
                       "a read that started before the cancel stores nothing")
        XCTAssertTrue(model.cache.isEmpty)
        XCTAssertNil(model.afterTrack)
        // A read that starts after the cancel stores normally.
        XCTAssertTrue(model.store(afterTrack: 5, clips: [a], players: [FakePlayer("a")], ifNotRevokedSince: model.revocation))
        XCTAssertEqual(model.afterTrack, 5)
    }

    /// Atlas's pre-review (-Nova): every drop of the pre-decoded clips in the adapter goes through
    /// `clearPredecodedGapBreak()`, and a cancel or cut song clears without waiting for a store.
    func testAppClearPathsAllBumpRevocation() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let adapter = try String(contentsOf: ios.appendingPathComponent("AeroDJ/InterludePlaybackAdapter.swift"), encoding: .utf8)
        let deps = try String(contentsOf: ios.appendingPathComponent("AeroDJ/AppDependencies.swift"), encoding: .utf8)
        func body(after marker: String, in source: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker), marker).upperBound
            let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start..<source.endIndex)).upperBound
            return String(source[start..<end])
        }
        // The five clear paths Atlas named.
        for marker in ["func abandonHandOut() {",
                       "guard admission.startAudio else {",
                       "private func abandonUnplayedBreak(_ reason: HandedOutBreakSkip, afterTrack: Int, skip: DJBreakSkipReason) {",
                       "private func cancelledPendingPlay(resumeMusic: Bool) async {",
                       "func discardPlayersAfterMediaServicesReset() {"] {
            let path = try body(after: marker, in: adapter)
            XCTAssertTrue(path.contains("clearPredecodedGapBreak()"), "\(marker) drops the pre-decoded clips through clearPredecodedGapBreak()")
            XCTAssertFalse(path.contains("gapPredecode.clear()"), "\(marker) must not clear without bumping gapPredecodeRevocation")
        }
        // Nothing else in the adapter empties the cache directly: only clearPredecodedGapBreak does.
        XCTAssertEqual(adapter.components(separatedBy: "gapPredecode.clear()").count - 1, 1,
                       "gapPredecode.clear() appears only inside clearPredecodedGapBreak()")
        let clear = try body(after: "func clearPredecodedGapBreak() {", in: adapter)
        XCTAssertTrue(clear.contains("gapPredecode.clear()"))
        // .skipped(k, .cancelled) (and a cut song, revoke, paid-voice revoke) clears even when
        // nothing is stored yet, so a read still in flight is rejected.
        let wiring = try body(after: "private static func predecodeGapBreaks(preparer: DJBreakPreparer, purger: NarrationPurger,", in: deps)
        let skipped = try XCTUnwrap(wiring.range(of: "if case .skipped(let k, let reason) = event {")).upperBound
        let skippedEnd = try XCTUnwrap(wiring.range(of: "return", range: skipped..<wiring.endIndex)).lowerBound
        let skipBody = String(wiring[skipped..<skippedEnd])
        XCTAssertTrue(skipBody.contains("reason == .cancelled || reason == .notNaturalBoundary"))
        XCTAssertTrue(skipBody.contains("interlude.clearPredecodedGapBreak()"))
        XCTAssertFalse(skipBody.contains("AVAudioSession"))
        // The guard on the stored boundary only decides the remaining reasons; it never gates a cancel.
        let condition = try XCTUnwrap(skipBody.range(of: "if reason == .cancelled")).lowerBound
        let guardStored = try XCTUnwrap(skipBody.range(of: "interlude.gapPredecodedAfterTrack == k")).lowerBound
        XCTAssertLessThan(condition, guardStored)
        XCTAssertTrue(skipBody[condition..<guardStored].contains("||"), "a cancel clears regardless of gapPredecodedAfterTrack")
    }
}
