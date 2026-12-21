import Foundation

/// Persisted review state for one shared item. Content is never stored here;
/// a redaction rewrites the inbox envelope itself.
public struct SharedReviewRecord: Codable, Equatable, Sendable {
    public var decision: SharedReviewDecision
    public var label: SharedSourceLabel
    public var isRedacted: Bool
    /// The user confirmed a flagged (instruction-like) item should be read anyway.
    public var isReconfirmed: Bool

    public init(decision: SharedReviewDecision = .pending, label: SharedSourceLabel = .other, isRedacted: Bool = false,
                isReconfirmed: Bool = false) {
        self.decision = decision
        self.label = label
        self.isRedacted = isRedacted
        self.isReconfirmed = isReconfirmed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decision = try c.decode(SharedReviewDecision.self, forKey: .decision)
        label = try c.decode(SharedSourceLabel.self, forKey: .label)
        isRedacted = try c.decode(Bool.self, forKey: .isRedacted)
        // State written before reconfirmation existed loads as not reconfirmed.
        isReconfirmed = try c.decodeIfPresent(Bool.self, forKey: .isReconfirmed) ?? false
    }
}

/// File-backed store so include/exclude/label decisions survive relaunch.
/// One JSON file, written atomically with Data Protection; records for items
/// no longer in the inbox are pruned, so retention follows the inbox.
///
/// Sentinel's n2 (-Nova): the store's folder (`Review/`) is marked excluded from backup on every
/// save, the same marker and read-back `FileAudioCache` uses (`BackupExclusionMarking`).
///
/// #426 (-Sentinel): fails closed, like the voice cache (#416). If the mark throws or reads back
/// unset, one content-free line is logged and the save throws
/// `SharedReviewError.backupExclusionUnverified` before anything is written or moved. The caller
/// keeps its previous state (`SharedInboxReview.update`), so the decision is not applied and the
/// user is told; nothing new lands in a folder that may be backed up. A file already on disk is
/// left as it was, and the next save tries the mark again. A change that only reduces exposure
/// (exclude, delete, edit) is never blocked: `SharedInboxReview` removes the file instead
/// (`removeSavedChoices`), so every item loads as pending.
public struct SharedReviewStore: Sendable {
    public let file: URL
    let backupExclusion: any BackupExclusionMarking
    let backupExclusionLog: @Sendable (String) -> Void
    /// Test seam (#424 n1, -Nova): the move used to set an unreadable store aside. Production
    /// always uses `FileManager.default.moveItem`; tests swap it to prove a failed set-aside
    /// leaves the previous `.unreadable` copy in place. No behavior change.
    var setAsideMove: @Sendable (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
    /// Test seam (#671, -Sentinel): the final protected write. Production always uses
    /// `ProtectedFile.write`; tests swap it to prove a failed write after a verified mark still
    /// fails closed in `SharedInboxReview`. No behavior change.
    var writeFile: @Sendable (Data, URL) throws -> Void = { try ProtectedFile.write($0, to: $1) }
    /// Test seams (#593, -Sentinel): the three steps `removeSavedChoices` takes in order. Production
    /// removes the file, then overwrites it in place (open, truncate, write; no new file, no rename),
    /// then writes the ignore marker. Tests swap each one to force it to fail. No behavior change.
    var removeFile: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    var overwriteFile: @Sendable (Data, URL) throws -> Void = { data, url in
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
    var writeIgnoreMarker: @Sendable (URL) throws -> Void = { try ProtectedFile.write(Data(), to: $0) }
    var removeIgnoreMarker: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    /// Sink for the codes-only lines below (`removalFailureMessage`). Default is the same public sink
    /// the backup-exclusion line uses.
    var removalLog: @Sendable (String) -> Void = SharedReviewStore.emitBackupExclusionFailure

    public init(file: URL, backupExclusion: any BackupExclusionMarking = FoundationBackupExclusion(),
                backupExclusionLog: @escaping @Sendable (String) -> Void = SharedReviewStore.emitBackupExclusionFailure) {
        self.file = file
        self.backupExclusion = backupExclusion
        self.backupExclusionLog = backupExclusionLog
    }

    /// The only line logged when the `Review/` folder could not be marked excluded. No path, no error text.
    public static let backupExclusionFailureMessage = "AeroDJ.review backup exclusion failed"

    public static let emitBackupExclusionFailure: @Sendable (String) -> Void = { line in
        CacheBackupExclusionLog.emit(line)
    }

    /// Marks the folder excluded and reads it back. False (after the log line) on a throw or an
    /// unset read-back; a nil read-back (Linux) counts as excluded. A false result blocks the save (#426).
    @discardableResult
    func markFolderExcludedFromBackup() -> Bool {
        let directory = file.deletingLastPathComponent()
        var ok = true
        do {
            try backupExclusion.markExcluded(directory)
            if try backupExclusion.isExcluded(directory) == false { ok = false }
        } catch { ok = false }
        if !ok { backupExclusionLog(Self.backupExclusionFailureMessage) }
        return ok
    }

    /// Missing or unreadable state loads as empty (fails closed: pending). So does a file that
    /// `removeSavedChoices` could neither remove nor empty (#593): see `isIgnoringFile`.
    public func load() -> [UUID: SharedReviewRecord] {
        guard !isIgnoringFile else { return [:] }
        guard let decoded = decodedFile() else { return [:] }
        return Dictionary(uniqueKeysWithValues: decoded.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }

    /// Where an unreadable store is moved before the next save (Fry's #402 nit): `<file>.unreadable`.
    /// Fry's and Sentinel's #414 n1 (-Nova): only the newest copy is kept. Setting a new one aside
    /// removes every older `<file>.unreadable` and `<file>.unreadable-<uuid>` (left by earlier builds).
    public var unreadableBackupPrefix: URL { file.appendingPathExtension("unreadable") }

    public func save(_ records: [UUID: SharedReviewRecord]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard markFolderExcludedFromBackup() else { throw SharedReviewError.backupExclusionUnverified }
        try setAsideUnreadableFile()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let keyed = Dictionary(uniqueKeysWithValues: records.map { ($0.key.uuidString, $0.value) })
        try writeFile(encoder.encode(keyed), file)
        // The file now holds only what this save wrote, so the ignore state (#593) can end. If the
        // marker can't be cleared this throws, the caller keeps its state, and the file stays ignored.
        try clearIgnoreState()
    }

    /// How `removeSavedChoices` left the file. All four mean the old approvals and reconfirms can
    /// no longer be loaded in this process; the last one is weaker across a relaunch.
    public enum SavedChoicesRemoval: Equatable, Sendable {
        /// The file is gone.
        case removed
        /// The file could not be removed, but it was overwritten in place with an empty record set.
        case overwritten
        /// Neither worked. `load()` ignores the file, and a sidecar marker keeps it ignored after a relaunch.
        case ignoredOnDisk
        /// Neither worked and the marker could not be written either. `load()` ignores the file for the
        /// rest of this process only; a relaunch would read it, so that is the floor this can promise.
        case ignoredInMemoryOnly
    }

    /// Codes-only lines (#593): which step failed, never a path, an id, an error text or any content.
    /// 1 = remove, 2 = overwrite, 3 = ignore marker write, 4 = ignore marker clear.
    public static func removalFailureMessage(code: Int) -> String {
        "AeroDJ.review saved choices cleanup failed code=\(code)"
    }

    /// #426 (-Sentinel), #593: removes the saved choices so every item loads as pending, failing
    /// closed at each step. Used when a change that reduces exposure can't be saved privately.
    /// Writes no choices. Set-aside `.unreadable` copies are never loaded and are left alone.
    ///
    /// 1. Remove the file.
    /// 2. If that fails, overwrite it in place with an empty record set (no ids, no decisions). The
    ///    result is read back; anything but an empty set counts as a failure.
    /// 3. If that fails too, ignore the file: `load()` returns empty while the ignore state is set,
    ///    held in memory for this process and in a sidecar marker (`<file>.ignore`) for a relaunch.
    ///    If the marker can't be written, the in-memory ignore is all there is, so a relaunch could
    ///    read the old file. That is reported as `.ignoredInMemoryOnly`.
    ///
    /// The ignore state ends only after a later successful save or removal. Never throws: the caller
    /// resets memory and tells the user either way.
    @discardableResult
    public func removeSavedChoices() -> SavedChoicesRemoval {
        guard FileManager.default.fileExists(atPath: file.path) else {
            try? clearIgnoreState()
            return .removed
        }
        do {
            try removeFile(file)
            try? clearIgnoreState()
            return .removed
        } catch { removalLog(Self.removalFailureMessage(code: 1)) }
        do {
            try overwriteFile(Data("{}".utf8), file)
            guard let readBack = decodedFile(), readBack.isEmpty else { throw SharedReviewError.reviewChoicesResetUnverified }
            try? clearIgnoreState()
            return .overwritten
        } catch { removalLog(Self.removalFailureMessage(code: 2)) }
        Self.ignoredFiles.insert(ignoreKey)
        do {
            try writeIgnoreMarker(ignoreMarker)
            return .ignoredOnDisk
        } catch {
            removalLog(Self.removalFailureMessage(code: 3))
            return .ignoredInMemoryOnly
        }
    }

    /// Sidecar next to the store; its presence (any content, none is written) means "ignore the file".
    var ignoreMarker: URL { file.appendingPathExtension("ignore") }

    /// True while an earlier `removeSavedChoices` could neither remove nor empty the file.
    var isIgnoringFile: Bool {
        Self.ignoredFiles.contains(ignoreKey) || FileManager.default.fileExists(atPath: ignoreMarker.path)
    }

    private var ignoreKey: String { file.standardizedFileURL.path }

    /// Ends the ignore state. Throws, and leaves the state set, if the marker can't be removed.
    private func clearIgnoreState() throws {
        if FileManager.default.fileExists(atPath: ignoreMarker.path) {
            do { try removeIgnoreMarker(ignoreMarker) } catch {
                removalLog(Self.removalFailureMessage(code: 4))
                throw error
            }
        }
        Self.ignoredFiles.remove(ignoreKey)
    }

    /// Files ignored for the life of the process, shared by every store instance (the key is never logged).
    private final class IgnoredFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        func insert(_ key: String) { lock.withLock { _ = keys.insert(key) } }
        func remove(_ key: String) { lock.withLock { _ = keys.remove(key) } }
        func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }
        func removeAll() { lock.withLock { keys.removeAll() } }
    }
    private static let ignoredFiles = IgnoredFiles()

    /// Test hook (#593): forgets the in-memory ignore state, as a relaunch would. The sidecar stays.
    static func forgetInMemoryIgnoreForTesting() { ignoredFiles.removeAll() }

    private func decodedFile() -> [String: SharedReviewRecord]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([String: SharedReviewRecord].self, from: data)
    }

    /// Fry's #402 nit (-Nova): an unreadable store still loads as empty (pending, nothing invented),
    /// but the next save no longer overwrites it. The file is moved aside first, so the saved
    /// approvals in it are kept on disk; they are never read back as approvals. If it cannot be
    /// moved, the save throws and the caller keeps its state unchanged (`SharedInboxReview.update`).
    private func setAsideUnreadableFile() throws {
        let fm = FileManager.default
        // Only a regular file is set aside; anything else at the path is left for the write to fail on.
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              decodedFile() == nil else { return }
        // Move aside under a fresh name first, so a failed move leaves every older copy in place.
        let fresh = file.appendingPathExtension("unreadable-\(UUID().uuidString)")
        try setAsideMove(file, fresh)
        for old in unreadableCopies() where old.lastPathComponent != fresh.lastPathComponent {
            try? fm.removeItem(at: old)
        }
        // Best effort: the kept copy takes the plain name. If the rename fails it stays as `-<uuid>`.
        try? fm.moveItem(at: fresh, to: unreadableBackupPrefix)
    }

    /// Every set-aside copy next to the store: `<file>.unreadable` and `<file>.unreadable-*`.
    /// Never loaded back; listed only to cap them.
    func unreadableCopies() -> [URL] {
        let dir = file.deletingLastPathComponent()
        let base = unreadableBackupPrefix.lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0 == base || $0.hasPrefix(base + "-") }.map { dir.appendingPathComponent($0) }
    }
}
