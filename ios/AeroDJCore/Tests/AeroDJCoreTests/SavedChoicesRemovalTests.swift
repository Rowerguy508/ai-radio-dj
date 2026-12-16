import XCTest
@testable import AeroDJCore

/// #593 (-Sentinel): `removeSavedChoices` fails closed when the file can't be removed. The old
/// approvals and reconfirms must not load again, in this process or after a relaunch where that
/// can be promised, and no log line carries a path or an id.
final class SavedChoicesRemovalTests: XCTestCase {
    private struct Boom: Error {}

    private final class Verified: BackupExclusionMarking, @unchecked Sendable {
        func markExcluded(_ directory: URL) throws {}
        func isExcluded(_ directory: URL) throws -> Bool? { true }
    }

    private final class Switches: @unchecked Sendable {
        private let lock = NSLock()
        private var failing: Set<String> = []
        private var lines: [String] = []
        func fail(_ steps: String...) { lock.withLock { failing = Set(steps) } }
        func fails(_ step: String) -> Bool { lock.withLock { failing.contains(step) } }
        func log(_ line: String) { lock.withLock { lines.append(line) } }
        var logged: [String] { lock.withLock { lines } }
    }

    private struct Fixture {
        let root: URL
        let file: URL
        let switches: Switches
        var store: SharedReviewStore
        let ids: [UUID]
        var records: [UUID: SharedReviewRecord]
    }

    /// A store whose seams all go to the real file system unless a switch says otherwise.
    private func makeStore(_ file: URL, _ s: Switches) -> SharedReviewStore {
        var store = SharedReviewStore(file: file, backupExclusion: Verified(), backupExclusionLog: { _ in })
        store.writeFile = { data, url in if s.fails("write") { throw Boom() }; try ProtectedFile.write(data, to: url) }
        store.removeFile = { url in if s.fails("remove") { throw Boom() }; try FileManager.default.removeItem(at: url) }
        let realOverwrite = store.overwriteFile
        store.overwriteFile = { data, url in
            if s.fails("overwrite") { throw Boom() }
            if s.fails("overwriteLeavesOld") { return }   // "succeeds" but writes nothing
            try realOverwrite(data, url)
        }
        store.writeIgnoreMarker = { url in if s.fails("marker") { throw Boom() }; try ProtectedFile.write(Data(), to: url) }
        store.removeIgnoreMarker = { url in if s.fails("markerClear") { throw Boom() }; try FileManager.default.removeItem(at: url) }
        store.removalLog = { s.log($0) }
        return store
    }

    /// A store holding two approvals, one of them reconfirmed, saved through the real write.
    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b593-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Review/state.json")
        let switches = Switches()
        let store = makeStore(file, switches)
        let ids = [UUID(), UUID()]
        let records = [ids[0]: SharedReviewRecord(decision: .approved, label: .other),
                       ids[1]: SharedReviewRecord(decision: .approved, label: .other, isReconfirmed: true)]
        try store.save(records)
        XCTAssertEqual(store.load(), records)
        return Fixture(root: root, file: file, switches: switches, store: store, ids: ids, records: records)
    }

    private func assertNoIdentifyingLines(_ f: Fixture, extra: [String] = [], file: StaticString = #filePath, line: UInt = #line) {
        let forbidden = [f.file.path, f.root.path, f.root.lastPathComponent, "state.json"] + f.ids.map(\.uuidString) + extra
        for l in f.switches.logged {
            XCTAssertTrue(l.hasPrefix("AeroDJ.review saved choices cleanup failed code="), l, file: file, line: line)
            for bad in forbidden { XCTAssertFalse(l.contains(bad), "a log line carries identifying text", file: file, line: line) }
        }
    }

    // MARK: (a) remove fails, overwrite works

    func testARemoveThatFailsIsFollowedByAnInPlaceOverwriteWithNoRecords() throws {
        let f = try fixture()
        let before = try Data(contentsOf: f.file)
        f.switches.fail("remove")
        XCTAssertEqual(f.store.removeSavedChoices(), .overwritten)
        XCTAssertTrue(f.store.load().isEmpty)
        let text = try String(contentsOf: f.file, encoding: .utf8)
        for id in f.ids { XCTAssertFalse(text.contains(id.uuidString), "no prior id left on disk") }
        XCTAssertNotEqual(try Data(contentsOf: f.file), before)
        XCTAssertFalse(text.contains("approved"), "no prior decision left on disk")
        XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, "a fresh instance with default seams loads empty")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.store.ignoreMarker.path), "no marker needed")
        XCTAssertEqual(f.switches.logged, [SharedReviewStore.removalFailureMessage(code: 1)])
        assertNoIdentifyingLines(f)
    }

    func testAnOverwriteThatWritesNothingIsNotTrustedAndFallsToIgnore() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwriteLeavesOld")
        XCTAssertEqual(f.store.removeSavedChoices(), .ignoredOnDisk)
        XCTAssertTrue(f.store.load().isEmpty)
        XCTAssertEqual(f.switches.logged, [SharedReviewStore.removalFailureMessage(code: 1),
                                           SharedReviewStore.removalFailureMessage(code: 2)])
        assertNoIdentifyingLines(f)
    }

    // MARK: (b) remove and overwrite both fail

    func testWhenRemoveAndOverwriteBothFailTheFileIsIgnoredAcrossARelaunch() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite")
        XCTAssertEqual(f.store.removeSavedChoices(), .ignoredOnDisk)
        XCTAssertTrue(f.store.load().isEmpty, "this instance")
        XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, "another instance in this process")
        // The old file really is still there; only the ignore state hides it.
        XCTAssertTrue(try String(contentsOf: f.file, encoding: .utf8).contains(f.ids[0].uuidString))
        // Relaunch: nothing in memory, a brand-new store on the same file.
        SharedReviewStore.forgetInMemoryIgnoreForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.store.ignoreMarker.path))
        XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, "the marker keeps it ignored after a relaunch")
        XCTAssertEqual(f.switches.logged, [SharedReviewStore.removalFailureMessage(code: 1),
                                           SharedReviewStore.removalFailureMessage(code: 2)])
        assertNoIdentifyingLines(f)
    }

    func testWhenTheMarkerCannotBeWrittenEitherTheIgnoreHoldsForThisProcess() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite", "marker")
        XCTAssertEqual(f.store.removeSavedChoices(), .ignoredInMemoryOnly)
        XCTAssertTrue(f.store.load().isEmpty)
        XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, "another instance in this process")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.store.ignoreMarker.path))
        XCTAssertEqual(f.switches.logged.map { $0.suffix(1) }, ["1", "2", "3"])
        assertNoIdentifyingLines(f)
    }

    // MARK: (c) a later success ends the ignore state

    func testALaterSuccessfulSaveClearsTheIgnoreState() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite")
        f.store.removeSavedChoices()
        XCTAssertTrue(f.store.load().isEmpty)
        f.switches.fail()
        let fresh = [f.ids[0]: SharedReviewRecord(decision: .excluded, label: .other)]
        try f.store.save(fresh)
        XCTAssertEqual(f.store.load(), fresh, "the new save loads, the old approvals do not")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.store.ignoreMarker.path))
        SharedReviewStore.forgetInMemoryIgnoreForTesting()
        XCTAssertEqual(SharedReviewStore(file: f.file).load(), fresh, "still loads after a relaunch")
    }

    func testALaterSuccessfulRemovalClearsTheIgnoreState() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite", "marker")
        f.store.removeSavedChoices()
        f.switches.fail()
        XCTAssertEqual(f.store.removeSavedChoices(), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
        let fresh = [f.ids[1]: SharedReviewRecord(decision: .excluded, label: .other)]
        try f.store.save(fresh)
        XCTAssertEqual(f.store.load(), fresh, "ignore state is gone: a new save loads")
    }

    func testASaveThatCannotClearTheMarkerThrowsAndTheFileStaysIgnored() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite")
        f.store.removeSavedChoices()
        f.switches.fail("markerClear")
        XCTAssertThrowsError(try f.store.save([f.ids[0]: SharedReviewRecord(decision: .approved, label: .other)]))
        XCTAssertTrue(f.store.load().isEmpty, "still ignored")
        SharedReviewStore.forgetInMemoryIgnoreForTesting()
        XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, "still ignored after a relaunch")
        XCTAssertEqual(f.switches.logged.map { $0.suffix(1) }, ["1", "2", "4"])
        assertNoIdentifyingLines(f)
    }

    func testAFailedSaveWhileIgnoredLeavesTheFileIgnored() throws {
        let f = try fixture()
        f.switches.fail("remove", "overwrite")
        f.store.removeSavedChoices()
        f.switches.fail("write")
        XCTAssertThrowsError(try f.store.save([f.ids[0]: SharedReviewRecord(decision: .approved, label: .other)]))
        XCTAssertTrue(f.store.load().isEmpty)
    }

    // MARK: End to end through SharedInboxReview

    private func reviewFixture(_ s: Switches, items: Int = 2) async throws -> (SharedInboxReview, Fixture, [UUID]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b593-e2e-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let now = Date()
        var ids: [UUID] = []
        for n in 0..<items {
            let item = try XCTUnwrap(SharedInboxItem(kind: .text, content: "Shared note \(n).", now: now.addingTimeInterval(Double(n))))
            try JSONEncoder().encode(item).write(to: inbox.appendingPathComponent("\(item.id.uuidString).json"))
            ids.append(item.id)
        }
        let file = root.appendingPathComponent("Review/state.json")
        let store = makeStore(file, s)
        let review = SharedInboxReview(reader: SharedInboxReader(directory: inbox), store: store, now: { now.addingTimeInterval(60) })
        _ = try await review.refresh()
        let f = Fixture(root: root, file: file, switches: s, store: store, ids: ids, records: [:])
        return (review, f, ids)
    }

    func testEveryExposureReducingChangeFailsClosedWhenSaveAndRemoveFailButOverwriteWorks() async throws {
        for change in ["exclude", "delete", "redact"] {
            let s = Switches()
            let (review, f, ids) = try await reviewFixture(s)
            for id in ids { try await review.setDecision(.approved, for: id) }
            try await review.reconfirm(ids[1])
            s.fail("write", "remove")
            do {
                switch change {
                case "exclude": try await review.setDecision(.excluded, for: ids[0])
                case "delete": try await review.delete(ids[0])
                default: try await review.redact(ids[0], to: "Edited.")
                }
                XCTFail("\(change): must throw")
            } catch { XCTAssertEqual(error as? SharedReviewError, .reviewChoicesResetUnverified, change) }
            let entries = await review.entries
            XCTAssertTrue(entries.allSatisfy { $0.decision == .pending && !$0.isReconfirmed }, change)
            let text = try String(contentsOf: f.file, encoding: .utf8)
            for id in ids { XCTAssertFalse(text.contains(id.uuidString), "\(change): no id left on disk") }
            XCTAssertTrue(SharedReviewStore(file: f.file).load().isEmpty, change)
            assertNoIdentifyingLines(f)
        }
    }

    func testEveryExposureReducingChangeFailsClosedWhenSaveRemoveAndOverwriteAllFail() async throws {
        for change in ["exclude", "delete", "redact"] {
            let s = Switches()
            let (review, f, ids) = try await reviewFixture(s)
            for id in ids { try await review.setDecision(.approved, for: id) }
            try await review.reconfirm(ids[1])
            s.fail("write", "remove", "overwrite")
            do {
                switch change {
                case "exclude": try await review.setDecision(.excluded, for: ids[0])
                case "delete": try await review.delete(ids[0])
                default: try await review.redact(ids[0], to: "Edited.")
                }
                XCTFail("\(change): must throw")
            } catch { XCTAssertEqual(error as? SharedReviewError, .reviewChoicesResetUnverified, change) }
            let entries = await review.entries
            XCTAssertTrue(entries.allSatisfy { $0.decision == .pending && !$0.isReconfirmed }, change)
            let reconfirmed = await review.reconfirmedItemIDs
            XCTAssertTrue(reconfirmed.isEmpty, change)
            // Relaunch: a new review on the same files reads every item as pending.
            SharedReviewStore.forgetInMemoryIgnoreForTesting()
            let inbox = f.root.appendingPathComponent("Inbox")
            let fresh = SharedInboxReview(reader: SharedInboxReader(directory: inbox), store: SharedReviewStore(file: f.file))
            _ = try await fresh.refresh()
            let relaunched = await fresh.entries
            XCTAssertFalse(relaunched.isEmpty, change)
            XCTAssertTrue(relaunched.allSatisfy { $0.decision == .pending && !$0.isReconfirmed }, change)
            assertNoIdentifyingLines(f)
        }
    }
}
