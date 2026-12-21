import XCTest
@testable import AeroDJCore

/// #145 (-Echo): call-level contract of `TapPlaySequence.run` for a held (loaded but deferred) tap.
///
/// `HeldTapOldQueueTests` and `FirstBreakOrderingTests` pin the outcome through a real
/// `DJBreakSession`. In that setup `releaseQueueSetup` is a no-op once `beginQueueInBackground`
/// has set `queueSetupTask`, so a mutant that schedules *and also* releases on a deferral
/// survives them. These tests use counting fakes, so the contract holds without relying on the
/// session's own guard:
///
/// - held start: schedule break prep exactly once, never release, rethrow the same error
/// - genuine failure: release exactly once, never schedule, rethrow
/// - cancellation: not a held start, releases
/// - success: schedule once, never release, the predicate is never consulted
@MainActor
final class TapPlayDeferralContractTests: XCTestCase {

    private struct PlayFailed: Error, Equatable {}

    private final class Calls {
        var reserved = 0
        var scheduled: [Int] = []
        var released: [Int] = []
        var predicateSaw: [String] = []
    }

    private func run(_ calls: Calls, play: @escaping @MainActor () async throws -> Void) async -> (any Error)? {
        do {
            _ = try await TapPlaySequence.run(
                reserve: { calls.reserved += 1; return calls.reserved },
                play: play,
                scheduleBreakPrep: { calls.scheduled.append($0); return Task {} },
                release: { calls.released.append($0) },
                loadedButDeferred: { error in
                    calls.predicateSaw.append(String(describing: error))
                    return LoadedButDeferredStart.isLoadedButDeferred(error)
                })
            return nil
        } catch {
            return error
        }
    }

    func testHeldStartSchedulesBreakPrepOnceAndNeverReleases() async {
        let calls = Calls()
        let error = await run(calls) { throw LoadedButDeferredStart.onHold }
        XCTAssertEqual(error as? LoadedButDeferredStart, .onHold, "the hold banner still reports through the throw")
        XCTAssertEqual(calls.scheduled, [1], "break prep is scheduled once, for this tap's reservation")
        XCTAssertEqual(calls.released, [], "a held start is not a failed play: the reservation is not released (#145)")
    }

    func testGenuineFailureReleasesOnceAndSchedulesNothing() async {
        let calls = Calls()
        let error = await run(calls) { throw PlayFailed() }
        XCTAssertEqual(error as? PlayFailed, PlayFailed())
        XCTAssertEqual(calls.released, [1])
        XCTAssertEqual(calls.scheduled, [], "a failed play schedules no break prep for a queue that never loaded")
    }

    func testCancellationIsNotAHeldStart() async {
        let calls = Calls()
        let error = await run(calls) { throw CancellationError() }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(calls.released, [1], "a cancelled tap releases its reservation")
        XCTAssertEqual(calls.scheduled, [])
    }

    func testUnrelatedErrorWithTheHoldBannerTextIsNotAHeldStart() async {
        struct Copycat: LocalizedError {
            var errorDescription: String? { PlaybackFailureCopy.message(for: .onHold) }
        }
        let calls = Calls()
        let error = await run(calls) { throw Copycat() }
        XCTAssertTrue(error is Copycat)
        XCTAssertEqual(calls.released, [1], "recognition is by type, never by the banner text")
        XCTAssertEqual(calls.scheduled, [])
    }

    func testSuccessSchedulesOnceNeverReleasesAndNeverConsultsThePredicate() async {
        let calls = Calls()
        let error = await run(calls) {}
        XCTAssertNil(error)
        XCTAssertEqual(calls.scheduled, [1])
        XCTAssertEqual(calls.released, [])
        XCTAssertEqual(calls.predicateSaw, [], "the deferral check only looks at a thrown error")
    }

    func testEachTapGetsItsOwnReservationAcrossHeldThenFailedTaps() async {
        let calls = Calls()
        _ = await run(calls) { throw LoadedButDeferredStart.onHold }
        _ = await run(calls) { throw PlayFailed() }
        XCTAssertEqual(calls.scheduled, [1], "only the held tap schedules")
        XCTAssertEqual(calls.released, [2], "only the failed tap releases, and only its own reservation")
    }
}
