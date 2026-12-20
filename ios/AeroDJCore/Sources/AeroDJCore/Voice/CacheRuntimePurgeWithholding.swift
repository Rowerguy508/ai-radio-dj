import Foundation

/// Runtime purges (`purgeAllPersonal`, `purge(sourceItemIDs:)`, `purgeClips(keepingProviders:)`)
/// fail closed, like the launch purge (#637 P1): a file a purge could not delete stays withheld
/// from reads, and the deletion is retried on every sweep until it succeeds.
///
/// - A key is withheld while any of its files (`.json` metadata or audio beside it) is left from
///   a failed runtime purge. Only a successful store of that key, which replaces its `.json`,
///   lifts it early.
/// - When the cache folder cannot be listed, the purge cannot tell which files it should remove,
///   so every clip on disk is withheld except keys stored successfully after that. The pending
///   purges are kept and run again on the next sweep.
/// - The state is also written next to the cache folder (`<folder>.purge-pending`), because the
///   launch purge keeps `allLinesClipTag`-only clips and on-device cloud-consent clips, so a
///   relaunch alone would serve them again. If that file cannot be written, every clip already on
///   disk is withheld for the rest of this process ("unrecorded"); a later successful write ends it.
/// - If the file exists but cannot be read or parsed, every clip on disk is withheld until a
///   runtime purge lists the folder and removes what it must.
/// Holds file keys and item ids of pending purges only, never clip content, and logs nothing.
final class CacheRuntimePurgeWithholding: @unchecked Sendable {
    enum Rule: Codable, Equatable, Sendable {
        case allPersonal
        case personalItems
        case sources(Set<UUID>)
        case keepingProviders(Set<String>)

        func matches(_ clip: CachedAudio?) -> Bool {
            guard let clip else { return true }   // unattributable: every purge removes it
            switch self {
            case .allPersonal: return !clip.sourceItemIDs.isEmpty
            case .personalItems: return clip.hasPersonalItem
            case .sources(let ids): return !ids.isDisjoint(with: clip.sourceItemIDs)
            case .keepingProviders(let keep): return !keep.contains(clip.providerID)
            }
        }
    }

    private struct State: Codable, Equatable {
        var keys: Set<String> = []
        var blanket: [Rule] = []
        var fresh: Set<String> = []
        var isEmpty: Bool { keys.isEmpty && blanket.isEmpty }
    }

    private let lock = NSLock()
    private let file: URL
    private let directory: URL
    private var state = State()
    /// The record exists but could not be read or parsed.
    private var unreadable = false
    /// Keys on disk when a record write failed (nil: none pending).
    private var unrecorded: Set<String>?

    init(directory: URL) {
        self.directory = directory
        file = directory.deletingLastPathComponent()
            .appendingPathComponent(directory.lastPathComponent + ".purge-pending", isDirectory: false)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(State.self, from: data) {
            state = saved
        } else {
            unreadable = true
        }
    }

    /// Call with the disk gate held. `keyOnDisk`: whether the key still has a `.json` on disk.
    func withholds(_ key: String, keyOnDisk: () -> Bool) -> Bool {
        lock.withLock {
            let keyed = state.keys.contains(key)
            let blanket = (unreadable || !state.blanket.isEmpty) && !state.fresh.contains(key)
            let lost = unrecorded?.contains(key) ?? false
            guard keyed || blanket || lost else { return false }
            return keyOnDisk()
        }
    }

    /// A store of `key` succeeded: its `.json` is the new clip. Call with the disk gate held.
    func stored(_ key: String) {
        lock.withLock {
            var changed = state.keys.remove(key) != nil
            if unreadable || !state.blanket.isEmpty {
                if state.fresh.insert(key).inserted { changed = true }
            }
            if var pending = unrecorded, pending.remove(key) != nil { unrecorded = pending }
            if changed { persistLocked() }
        }
    }

    /// Records the outcome of a runtime purge. `failed`: keys that still have a file the purge
    /// should have removed. `present`: every key on disk after the purge. Call with the disk gate held.
    func record(rule: Rule, failed: Set<String>, present: Set<String>) {
        lock.withLock {
            let before = state
            let wasUnreadable = unreadable
            state.keys.formUnion(failed)
            state.keys.formIntersection(present)
            if !state.blanket.isEmpty { state.fresh.formIntersection(present) }
            // A corrupt record quarantines every clip on disk: a narrower purge never lifts it
            // and never overwrites the record, so the quarantine survives a relaunch.
            if wasUnreadable { return }
            if state != before || unrecorded != nil { persistLocked() }
        }
    }

    /// The folder could not be listed: keep the purge and withhold every clip on disk that is
    /// not stored successfully from now on. Call with the disk gate held.
    func listingFailed(rule: Rule) {
        lock.withLock {
            if !state.blanket.contains(rule) { state.blanket.append(rule) }
            state.fresh = []
            persistLocked()
        }
    }

    /// What a sweep must retry. Call with the disk gate held.
    var retryRules: [Rule] { lock.withLock { state.blanket } }
    var retryKeys: Set<String> { lock.withLock { state.keys } }
    var needsRetry: Bool { lock.withLock { !state.isEmpty || unreadable } }
    func isFresh(_ key: String) -> Bool { lock.withLock { state.fresh.contains(key) } }
    /// The record could not be read: every clip on disk not stored since is quarantined, and the
    /// sweep must remove all of them. Call with the disk gate held.
    var isQuarantined: Bool { lock.withLock { unreadable } }

    /// A sweep listed the folder (`present`: keys on disk after it) and retried every pending
    /// rule and key. `failed`: keys that still have a file to remove. Call with the disk gate held.
    func retried(failed: Set<String>, present: Set<String>) {
        lock.withLock {
            if unreadable {
                // Quarantine ends only when every quarantined clip is gone. Otherwise the
                // unreadable record stays as it is, on disk too.
                guard failed.isEmpty else { return }
                unreadable = false
                state = State()
                persistLocked()
                return
            }
            state.keys.formUnion(failed)
            state.keys.formIntersection(present)
            state.blanket = []
            state.fresh = []
            unreadable = false
            persistLocked()
        }
    }

    /// A launch purge listed the folder and removed what it removes. Keys it deleted are no
    /// longer withheld; keys it keeps (`allLinesClipTag`-only, failed removals) stay withheld.
    /// Call with the disk gate held.
    func launchPurgeListed(present: Set<String>) {
        lock.withLock {
            guard !state.keys.isEmpty else { return }
            let before = state.keys
            state.keys.formIntersection(present)
            if state.keys != before { persistLocked() }
        }
    }

    private func persistLocked() {
        // Never replace or delete a record that could not be read, except when the quarantine ends.
        guard !unreadable else { return }
        let fm = FileManager.default
        if state.isEmpty && !unreadable {
            if fm.fileExists(atPath: file.path) {
                try? fm.removeItem(at: file)
                if fm.fileExists(atPath: file.path) { unrecorded = keysOnDisk(); return }
            }
            unrecorded = nil
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(state).write(to: file, options: [.atomic])
            unrecorded = nil
        } catch {
            // Not recorded for the next launch: withhold what is on disk for this process.
            unrecorded = (unrecorded ?? []).union(keysOnDisk())
        }
    }

    private func keysOnDisk() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.map { ($0 as NSString).deletingPathExtension })
    }
}
