import Foundation

/// What the user says a share is. Never inferred from content.
public enum SharedSourceLabel: String, Codable, Sendable, CaseIterable {
    case email, message, other

    var sourceKind: ContextSourceKind {
        switch self {
        case .email: return .emailShared
        case .message: return .messagesShared
        case .other: return .userShared
        }
    }
}

public enum SharedReviewDecision: String, Codable, Sendable {
    case pending, approved, excluded
}

/// One shared item as the review screen shows it.
public struct SharedReviewEntry: Identifiable, Equatable, Sendable {
    public let item: SharedInboxItem
    public var label: SharedSourceLabel = .other
    public var decision: SharedReviewDecision = .pending
    /// User-edited text that replaces the shared content for narration.
    public var redactedText: String?
    /// "Read it anyway" for an item the sanitizer flags. Only meaningful while
    /// approved; cleared when the decision or the text changes.
    public var isReconfirmed = false

    public var id: UUID { item.id }
    public var displayText: String { redactedText ?? item.content }
}

public enum SharedReviewError: Error, Equatable, Sendable {
    case unknownItem
    case emptyRedaction
    case notApproved
    /// #426 (-Sentinel): the `Review/` folder could not be verified as excluded from backup, so
    /// nothing was written. The change is not applied; the user sees a plain-language alert.
    case backupExclusionUnverified
    /// #426 Echo's blocker (-Sentinel): an exclude, delete or edit went ahead (those only reduce
    /// what can be spoken, so a backup flag never blocks them), but the review file could not be
    /// verified as excluded from backup. The file was removed instead and every item is back to
    /// not included, in memory and on the next load.
    case reviewChoicesResetUnverified
}

/// Review, redact and delete user-shared items, and expose them as
/// `ContextItem`s. Only `.approved` entries get consent `.granted`; deleting
/// an entry removes its file and it is gone from the next `fetchItems()`.
public actor SharedInboxReview: ContextSource {
    public nonisolated let source: ContextSourceKind = .userShared
    public static let maxSummaryWords = 40
    public static let maxTitleCharacters = 60

    private let reader: SharedInboxReader
    private let store: SharedReviewStore?
    private let now: @Sendable () -> Date
    public private(set) var entries: [SharedReviewEntry] = []

    /// `store` persists decisions across relaunch; `nil` keeps them in memory only.
    public init(reader: SharedInboxReader, store: SharedReviewStore? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.store = store
        self.now = now
    }

    /// Reloads from disk, restoring persisted review state for items that
    /// still exist and pruning state for items that are gone.
    ///
    /// #313 (-Nova): with a store, the store is the one source of truth for every entry, not
    /// only new ones. The app has two reviews over the same App Group files (the Connections
    /// provider's and the "Shared with" sheet's). Before #313 an entry this instance had already
    /// loaded kept its in-memory decision, so an approval made in the sheet never reached the
    /// live briefing, and an exclusion or redaction there never reached it either (the old
    /// decision and text stayed speakable) until relaunch. A missing record loads as pending
    /// (fails closed). Without a store, in-memory state is all there is and is kept.
    @discardableResult
    public func refresh() throws -> SharedInboxLoadResult {
        let result = try reader.load(now: now())
        let saved = store?.load() ?? [:]
        let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        entries = result.items.map { item in
            if store == nil, let entry = previous[item.id] { return entry }
            var entry = SharedReviewEntry(item: item)
            if let record = saved[item.id] {
                entry.decision = record.decision
                entry.label = record.label
                if record.isRedacted { entry.redactedText = item.content }
                entry.isReconfirmed = record.isReconfirmed && record.decision == .approved
            }
            return entry
        }
        if store != nil, Set(saved.keys) != Set(entries.map(\.id)) || saved.count != entries.count {
            // #426 (-Sentinel): pruning only removes records, so a load must not fail because the
            // folder could not be verified as excluded. The prune waits for the next verified save.
            do { try persist() } catch SharedReviewError.backupExclusionUnverified {}
        }
        return result
    }

    public func setLabel(_ label: SharedSourceLabel, for id: UUID) throws {
        try update(id) { $0.label = label }
    }

    public func setDecision(_ decision: SharedReviewDecision, for id: UUID) throws {
        let change: (inout SharedReviewEntry) -> Void = {
            if $0.decision != decision { $0.isReconfirmed = false }
            $0.decision = decision
        }
        guard decision != .approved else { return try update(id, change) }
        // #426 (-Sentinel): an exclude is never blocked by the backup flag.
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw SharedReviewError.unknownItem }
        change(&entries[index])
        try persistReducingExposure()
    }

    /// Records that the user re-confirmed an approved item the injection
    /// sanitizer held back. Persisted; the briefing passes these ids as
    /// `reconfirmed`. Any later decision change or redaction revokes it.
    public func reconfirm(_ id: UUID) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { throw SharedReviewError.unknownItem }
        guard entry.decision == .approved else { throw SharedReviewError.notApproved }
        try update(id) { $0.isReconfirmed = true }
    }

    /// Approved, re-confirmed item ids (same ids as `fetchItems()`).
    public var reconfirmedItemIDs: Set<UUID> {
        Set(entries.filter { $0.decision == .approved && $0.isReconfirmed }.map(\.id))
    }

    /// Replaces the narrated text and rewrites the envelope on disk, so the
    /// unredacted original is gone (not kept until expiry).
    public func redact(_ id: UUID, to text: String) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw SharedReviewError.unknownItem }
        guard let replaced = entries[index].item.replacingContent(text) else { throw SharedReviewError.emptyRedaction }
        try reader.rewrite(replaced)
        var entry = SharedReviewEntry(item: replaced)
        entry.decision = entries[index].decision
        entry.label = entries[index].label
        entry.redactedText = replaced.content
        entries[index] = entry
        try persistReducingExposure()
    }

    /// Deletes the item from disk and from review immediately.
    public func delete(_ id: UUID) throws {
        guard entries.contains(where: { $0.id == id }) else { throw SharedReviewError.unknownItem }
        try reader.delete(id: id)
        entries.removeAll { $0.id == id }
        try persistReducingExposure()
    }

    public func fetchItems() async throws -> [ContextItem] {
        let current = now()
        return entries.filter { !$0.item.isExpired(at: current) }.map(Self.contextItem)
    }

    static func contextItem(_ entry: SharedReviewEntry) -> ContextItem {
        let text = entry.displayText
        let title: String
        if entry.redactedText == nil, entry.item.kind == .url, let host = URL(string: entry.item.content)?.host {
            title = "Link from \(host)"
        } else {
            let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            title = firstLine.count > maxTitleCharacters
                ? String(firstLine.prefix(maxTitleCharacters)) + "…" : firstLine
        }
        let words = text.split(whereSeparator: \.isWhitespace)
        // A raw URL would be read character by character; speak the title instead.
        let summary = entry.redactedText == nil && entry.item.kind == .url ? title : words.count <= maxSummaryWords
            ? words.joined(separator: " ")
            : words.prefix(maxSummaryWords).joined(separator: " ") + "…"
        let consent: ConsentState = switch entry.decision {
        case .approved: .granted
        case .excluded: .denied
        case .pending: .notRequested
        }
        return ContextItem(
            id: entry.id,
            source: entry.label.sourceKind,
            createdAt: entry.item.createdAt,
            title: title,
            summary: summary,
            sensitivity: .medium,
            consent: consent,
            expiresAt: entry.item.expiresAt,
            provenance: "shared-inbox:\(entry.id.uuidString)"
        )
    }

    /// Saves first, then commits (#313): `refresh()` reads the store as the truth, so an edit
    /// that could not be saved must not linger in memory as if it had been. A failed save
    /// throws and leaves this review unchanged.
    private func update(_ id: UUID, _ change: (inout SharedReviewEntry) -> Void) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw SharedReviewError.unknownItem }
        var next = entries
        change(&next[index])
        try persist(next)
        entries = next
    }

    private func persist() throws { try persist(entries) }

    /// #426 Echo's blocker (-Sentinel): saves after a change that has already been applied and only
    /// reduces exposure (exclude, delete, edit). If the save fails for any reason (#671: the backup
    /// exclusion can't be verified, the folder can't be created, an unreadable file can't be set
    /// aside, or the write itself fails), the review file is removed and every entry drops to
    /// pending, not reconfirmed, so a relaunch can't bring back an approval or a "Read it anyway"
    /// the change revoked. #593: if the removal fails, the store empties the file in place, and if
    /// that fails too it ignores the file (`SharedReviewStore.removeSavedChoices`). Memory is reset
    /// and `reviewChoicesResetUnverified` is thrown in every case.
    private func persistReducingExposure() throws {
        do {
            try persist()
        } catch {
            for i in entries.indices {
                entries[i].decision = .pending
                entries[i].isReconfirmed = false
            }
            store?.removeSavedChoices()
            throw SharedReviewError.reviewChoicesResetUnverified
        }
    }

    private func persist(_ entries: [SharedReviewEntry]) throws {
        guard let store else { return }
        try store.save(Dictionary(uniqueKeysWithValues: entries.map {
            ($0.id, SharedReviewRecord(decision: $0.decision, label: $0.label, isRedacted: $0.redactedText != nil,
                                       isReconfirmed: $0.isReconfirmed))
        }))
    }
}
