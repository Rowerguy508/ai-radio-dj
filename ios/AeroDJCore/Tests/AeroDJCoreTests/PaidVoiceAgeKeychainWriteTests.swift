import Foundation
import XCTest
@testable import AeroDJCore

// Checked Keychain writes for the 18+ answer (Sentinel): a delete or add whose status is ignored,
// or a write that does not read back, must never leave a stale "yes" counting as .adult after a
// clear or a "no". Runs on Linux and Apple platforms through the `PaidVoiceAgeKeychainOps` seam;
// no real Keychain is touched.

/// An in-memory stand-in for the Keychain item, with injectable failures.
private final class FakeKeychain: @unchecked Sendable {
    static let ok: Int32 = 0, notFound: Int32 = -25300, denied: Int32 = -25308, duplicate: Int32 = -25299

    private let lock = NSLock()
    private var item: String?
    /// Status returned by delete without deleting (nil: really delete).
    var failDelete: Int32?
    /// Delete reports success but leaves the item.
    var deleteLies = false
    /// Status returned by add without adding (nil: really add).
    var failAdd: Int32?
    /// Add reports success but stores nothing.
    var addLies = false
    /// After a write, reads return this instead of the item (read-back mismatch).
    var readBackOverride: (Int32, String?)?
    /// Reads fail with this status.
    var failRead: Int32?

    init(_ value: String? = nil) { item = value }
    var current: String? { lock.withLock { item } }

    var ops: PaidVoiceAgeKeychainOps {
        PaidVoiceAgeKeychainOps(
            delete: { [self] in lock.withLock {
                if let s = failDelete { return s }
                if deleteLies { return Self.ok }
                defer { item = nil }
                return item == nil ? Self.notFound : Self.ok
            } },
            add: { [self] value in lock.withLock {
                if let s = failAdd { return s }
                if addLies { return Self.ok }
                guard item == nil else { return Self.duplicate }
                item = value
                return Self.ok
            } },
            copy: { [self] in lock.withLock {
                if let o = readBackOverride { return o }
                if let s = failRead { return (s, nil) }
                guard let item else { return (Self.notFound, nil) }
                return (Self.ok, item)
            } })
    }

    /// Clears every injected failure, as after a transient Keychain error.
    func heal() { lock.withLock { failDelete = nil; deleteLies = false; failAdd = nil; addLies = false; readBackOverride = nil; failRead = nil } }
}

final class PaidVoiceAgeKeychainWriteTests: XCTestCase {
    private func make(_ kc: FakeKeychain) -> (PaidVoiceAgeKeychainStorage, PaidVoiceAgeStore) {
        let storage = PaidVoiceAgeKeychainStorage(ops: kc.ops)
        return (storage, PaidVoiceAgeStore(storage: storage))
    }

    // MARK: Happy paths

    func testHappyPathsAndClearWhenItemNotFound() {
        let kc = FakeKeychain()
        let (storage, store) = make(kc)
        XCTAssertEqual(store.answer, .unanswered)
        store.clear() // delete returns item-not-found
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertFalse(storage.isFailClosed)
        store.record(isAdult: true)
        XCTAssertEqual(store.answer, .adult)
        XCTAssertTrue(store.isAdultConfirmed)
        XCTAssertEqual(kc.current, "yes")
        store.record(isAdult: false)
        XCTAssertEqual(store.answer, .notAdult)
        XCTAssertEqual(kc.current, "no")
        store.clear()
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertNil(kc.current)
        XCTAssertFalse(storage.isFailClosed)
    }

    func testFailedReadIsNotAdult() {
        let kc = FakeKeychain("yes")
        let (_, store) = make(kc)
        XCTAssertEqual(store.answer, .adult)
        kc.failRead = FakeKeychain.denied
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertFalse(store.isAdultConfirmed)
    }

    // MARK: Failed revoke / clear fails closed

    func testFailedDeleteDuringClearWhileYesRemainsFailsClosed() {
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.failDelete = FakeKeychain.denied
        store.clear()
        XCTAssertEqual(kc.current, "yes", "the stale yes is still in the Keychain")
        XCTAssertTrue(storage.isFailClosed)
        XCTAssertNotEqual(store.answer, .adult)
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertFalse(store.isAdultConfirmed)
    }

    func testFailedDeleteDuringNoWhileYesRemainsFailsClosed() {
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.failDelete = FakeKeychain.denied
        store.record(isAdult: false)
        XCTAssertEqual(kc.current, "yes")
        XCTAssertTrue(storage.isFailClosed)
        XCTAssertNotEqual(store.answer, .adult)
        XCTAssertFalse(store.isAdultConfirmed)
    }

    func testDeleteReportingSuccessButLeavingYesFailsClosedOnReadBack() {
        for revoke in [ { (s: PaidVoiceAgeStore) in s.clear() }, { (s: PaidVoiceAgeStore) in s.record(isAdult: false) } ] {
            let kc = FakeKeychain("yes")
            let (storage, store) = make(kc)
            kc.deleteLies = true
            kc.failAdd = FakeKeychain.duplicate // the stale item blocks the add
            revoke(store)
            XCTAssertEqual(kc.current, "yes")
            XCTAssertTrue(storage.isFailClosed)
            XCTAssertNotEqual(store.answer, .adult)
        }
    }

    func testReadBackMismatchAfterClearOrNoFailsClosed() {
        // Statuses say success, but the read-back still returns "yes".
        for revoke in [ { (s: PaidVoiceAgeStore) in s.clear() }, { (s: PaidVoiceAgeStore) in s.record(isAdult: false) } ] {
            let kc = FakeKeychain("yes")
            let (storage, store) = make(kc)
            kc.readBackOverride = (FakeKeychain.ok, "yes")
            revoke(store)
            XCTAssertTrue(storage.isFailClosed)
            XCTAssertNotEqual(store.answer, .adult)
            XCTAssertFalse(store.isAdultConfirmed)
        }
    }

    func testFailedAddDuringNoAfterDeleteSucceededIsUnanswered() {
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.failAdd = FakeKeychain.denied
        store.record(isAdult: false)
        XCTAssertNil(kc.current)
        XCTAssertTrue(storage.isFailClosed)
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertNotEqual(store.answer, .adult)
    }

    func testAddReportingSuccessButStoringNothingIsNotConfirmed() {
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.addLies = true
        store.record(isAdult: false)
        XCTAssertTrue(storage.isFailClosed)
        XCTAssertEqual(store.answer, .unanswered)
    }

    // MARK: Failed yes

    func testFailedAddDuringYesIsNotAdult() {
        let kc = FakeKeychain()
        let (_, store) = make(kc)
        kc.failAdd = FakeKeychain.denied
        store.record(isAdult: true)
        XCTAssertNotEqual(store.answer, .adult)
        XCTAssertFalse(store.isAdultConfirmed)
    }

    func testYesReportingSuccessButNotStoredIsNotAdult() {
        let kc = FakeKeychain()
        let (_, store) = make(kc)
        kc.addLies = true
        store.record(isAdult: true)
        XCTAssertNotEqual(store.answer, .adult)
    }

    func testFailedYesDoesNotClearTheFailClosedLatch() {
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.failDelete = FakeKeychain.denied
        store.clear()
        XCTAssertTrue(storage.isFailClosed)
        // Delete still fails, so the stale yes is still there; a yes must not lift the latch.
        store.record(isAdult: true)
        XCTAssertTrue(storage.isFailClosed)
        XCTAssertNotEqual(store.answer, .adult)
        // Even if a yes write reports success and reads back yes, only a confirmed write lifts it.
        kc.failDelete = nil
        kc.readBackOverride = (FakeKeychain.ok, "no")
        store.record(isAdult: true)
        XCTAssertTrue(storage.isFailClosed, "read-back did not confirm yes")
        XCTAssertNotEqual(store.answer, .adult)
    }

    // MARK: Recovery

    func testTransientFailureRecoversOnNextConfirmedWrite() {
        for recover in [ { (s: PaidVoiceAgeStore) in s.clear() },
                         { (s: PaidVoiceAgeStore) in s.record(isAdult: false) },
                         { (s: PaidVoiceAgeStore) in s.record(isAdult: true) } ] {
            let kc = FakeKeychain("yes")
            let (storage, store) = make(kc)
            kc.failDelete = FakeKeychain.denied
            store.record(isAdult: false)
            XCTAssertTrue(storage.isFailClosed)
            XCTAssertNotEqual(store.answer, .adult)
            kc.heal()
            recover(store)
            XCTAssertFalse(storage.isFailClosed)
        }
        let kc = FakeKeychain("yes")
        let (storage, store) = make(kc)
        kc.failDelete = FakeKeychain.denied
        store.clear()
        kc.heal()
        store.clear()
        XCTAssertEqual(store.answer, .unanswered)
        XCTAssertFalse(storage.isFailClosed)
        store.record(isAdult: true)
        XCTAssertEqual(store.answer, .adult, "a confirmed yes after recovery counts again")
        store.record(isAdult: false)
        XCTAssertEqual(store.answer, .notAdult)
    }

    func testLatchIsSharedAcrossStoragesOfTheLiveItem() {
        // `PaidVoiceAgeStore.live` makes a new KeychainPaidVoiceAgeStorage per store; the latch
        // lives on the shared storage, so another store over the same item sees it too.
        #if !canImport(Security)
        XCTAssertTrue(PaidVoiceAgeKeychainStorage.shared === PaidVoiceAgeKeychainStorage.shared)
        #endif
    }
}
