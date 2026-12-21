import XCTest
@testable import AeroDJCore

/// Choices store whose `save` can be held open, so a second change lands while the first is
/// suspended inside `store.save` (the actor-reentrancy window).
private actor GatedChoicesStore: ConnectionChoicesStore {
    private var choices: ConnectionChoices
    private var gateSaves = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var saves = 0
    private var saveWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(_ choices: ConnectionChoices = .init()) { self.choices = choices }

    func holdSaves() { gateSaves = true }

    func releaseSaves() {
        gateSaves = false
        let pending = held
        held = []
        for c in pending { c.resume() }
    }

    /// Suspends until at least `n` saves have started.
    func waitForSaves(_ n: Int) async {
        if saves >= n { return }
        await withCheckedContinuation { saveWaiters.append((n, $0)) }
    }

    func load() async throws -> ConnectionChoices { choices }

    func save(_ choices: ConnectionChoices) async throws {
        saves += 1
        let ready = saveWaiters.filter { saves >= $0.0 }
        saveWaiters.removeAll { saves >= $0.0 }
        for (_, c) in ready { c.resume() }
        if gateSaves { await withCheckedContinuation { held.append($0) } }
        self.choices = choices
    }

    func stored() -> ConnectionChoices { choices }
}

final class LiveConnectionsReentrancyTests: XCTestCase {
    /// A calendar revoke that lands while a note approval's save is in flight must not be undone.
    func testRevokeDuringAnInFlightSaveIsNotLost() async throws {
        let note = UUID()
        let store = GatedChoicesStore(ConnectionChoices(calendarIDs: ["work"]))
        let sources = LiveConnectionSources(calendar: nil, files: nil, store: store, shareInboxAvailable: false)
        _ = await sources.consentState(for: .calendar)   // warm the cache

        await store.holdSaves()
        let approve = Task { try await sources.setNoteItem(note, approved: true) }
        await store.waitForSaves(1)                       // approval is suspended inside store.save
        let revoke = Task { try await sources.clearSelection(.calendar) }
        // Give the revoke a chance to reach the actor while the approval's save is held.
        for _ in 0..<50 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
        await store.releaseSaves()
        try await approve.value
        try await revoke.value

        let stored = await store.stored()
        XCTAssertTrue(stored.calendarIDs.isEmpty, "revoked calendar persisted as still chosen")
        XCTAssertTrue(stored.revokedSources.contains(.calendar))
        XCTAssertTrue(stored.approvedNoteItems.contains(note), "note approval lost")
    }

    /// Two note approvals racing through their saves both stick.
    func testConcurrentNoteApprovalsBothStick() async throws {
        let a = UUID(), b = UUID()
        let store = GatedChoicesStore()
        let sources = LiveConnectionSources(calendar: nil, files: nil, store: store, shareInboxAvailable: false)
        _ = await sources.noteConsent(a)

        await store.holdSaves()
        let first = Task { try await sources.setNoteItem(a, approved: true) }
        await store.waitForSaves(1)
        let second = Task { try await sources.setNoteItem(b, approved: true) }
        for _ in 0..<50 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
        await store.releaseSaves()
        try await first.value
        try await second.value

        let stored = await store.stored()
        XCTAssertEqual(stored.approvedNoteItems, [a, b])
    }
}
