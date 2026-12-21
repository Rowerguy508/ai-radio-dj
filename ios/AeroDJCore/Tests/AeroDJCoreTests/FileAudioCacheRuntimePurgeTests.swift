import XCTest
@testable import AeroDJCore

/// Injected removal failures by file name, for the runtime purges.
private final class Removals: @unchecked Sendable {
    private let lock = NSLock()
    private var failing: Set<String> = []
    func fail(_ names: Set<String>) { lock.withLock { failing = names } }
    var ops: CacheFileOps {
        CacheFileOps(write: { try ProtectedFile.write($0, to: $1) },
                     remove: { url in
            if self.lock.withLock({ self.failing.contains(url.lastPathComponent) }) {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        })
    }
}

/// Runtime purges (`purgeAllPersonal`, `purge(sourceItemIDs:)`, `purgeClips(keepingProviders:)`)
/// fail closed: a clip whose file could not be deleted is never served again, and the deletion is
/// retried on every `purgeExpired` sweep. The state survives a new `FileAudioCache` on the folder.
final class FileAudioCacheRuntimePurgeTests: XCTestCase {
    private var dir: URL!
    private let itemA = UUID(), itemB = UUID()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-purge-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        for url in [dir!, record] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private var record: URL { dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".purge-pending") }

    private func clip(_ byte: UInt8, sources: [UUID], provider: String = "device") -> CachedAudio {
        CachedAudio(data: Data([byte]), seconds: 1, providerID: provider, voiceID: "v", sourceItemIDs: sources)
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func served(_ cache: FileAudioCache, _ key: String) async -> Bool {
        await cache.audio(for: key) != nil
    }

    /// personal (item A), other (item B), generic (no sources), cloudGeneric (cloud provider, no sources).
    private func seed(_ cache: FileAudioCache) async throws {
        await cache.store(clip(1, sources: [itemA]), for: "personal")
        await cache.store(clip(2, sources: [itemB]), for: "other")
        await cache.store(clip(3, sources: []), for: "generic")
        await cache.store(clip(4, sources: [], provider: "cloud"), for: "cloudGeneric")
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json", "other.json", "personal.json"])
    }

    // MARK: purgeAllPersonal

    func testFailedPurgeAllWithholdsPersonalClipsAndTheSweepRetriesUntilRemoved() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        try await seed(cache)
        r.fail(["personal.json", "other.json"])
        await cache.purgeAllPersonal()
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json", "other.json", "personal.json"])
        let p1 = await served(cache, "personal"), p2 = await served(cache, "other")
        XCTAssertFalse(p1, "a personal clip the purge could not delete is withheld")
        XCTAssertFalse(p2)
        let g1 = await served(cache, "generic"), g2 = await served(cache, "cloudGeneric")
        XCTAssertTrue(g1, "clips the purge keeps are still served")
        XCTAssertTrue(g2)

        // Deletes still failing: the sweep keeps them withheld and on disk.
        await cache.purgeExpired()
        let p3 = await served(cache, "personal")
        XCTAssertFalse(p3)
        XCTAssertTrue(files().contains("personal.json"))

        r.fail([])
        await cache.purgeExpired()
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json"], "the sweep removes what the purge could not")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "nothing pending: no record left")
        // The key is free again: a new clip stored there is served.
        await cache.store(clip(9, sources: [itemA]), for: "personal")
        let p4 = await served(cache, "personal")
        XCTAssertTrue(p4)
    }

    func testFailedPurgeAllWithholdingSurvivesANewCacheOnTheSameFolder() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        await cache.store(clip(5, sources: [VoiceRenderer.allLinesClipTag]), for: "allLines")
        await cache.store(clip(3, sources: []), for: "generic")
        r.fail(["allLines.json"])
        await cache.purgeAllPersonal()
        XCTAssertTrue(files().contains("allLines.json"))

        // Relaunch: the launch purge keeps allLinesClipTag-only clips, so only the record withholds it.
        let relaunched = FileAudioCache(directory: dir, fileOps: r.ops)
        await relaunched.purgePersonalItems()
        XCTAssertTrue(files().contains("allLines.json"))
        let a = await served(relaunched, "allLines"), g = await served(relaunched, "generic")
        XCTAssertFalse(a, "an allLines-only clip left by a failed purge-all stays withheld after relaunch")
        XCTAssertTrue(g)
        r.fail([])
        await relaunched.purgeExpired()
        XCTAssertEqual(files(), ["generic.json"])
    }

    // MARK: purge(sourceItemIDs:)

    func testFailedSourcePurgeWithholdsOnlyMatchingClipsAndTheSweepRetries() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        try await seed(cache)
        r.fail(["personal.json"])
        await cache.purge(sourceItemIDs: [itemA])
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json", "other.json", "personal.json"])
        let p = await served(cache, "personal")
        XCTAssertFalse(p, "a revoked item's clip the purge could not delete is withheld")
        for key in ["other", "generic", "cloudGeneric"] {
            let s = await served(cache, key)
            XCTAssertTrue(s, "\(key) is not affected")
        }
        r.fail([])
        await cache.purgeExpired()
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json", "other.json"])
    }

    func testFailedSourcePurgeWithholdingSurvivesANewCache() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        // A clip tagged only with the revoked item plus the all-lines tag is kept by the launch purge.
        await cache.store(clip(6, sources: [itemA, VoiceRenderer.allLinesClipTag]), for: "tagged")
        // Make it all-lines only? No: it has itemA, so it is personal. Use an all-lines clip carrying itemA is personal too.
        r.fail(["tagged.json"])
        await cache.purge(sourceItemIDs: [itemA])
        let relaunched = FileAudioCache(directory: dir, fileOps: r.ops)
        let before = await served(relaunched, "tagged")
        XCTAssertFalse(before)
    }

    // MARK: purgeClips(keepingProviders:)

    func testFailedProviderPurgeWithholdsDisallowedClipsAndTheSweepRetries() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        try await seed(cache)
        r.fail(["cloudGeneric.json"])
        await cache.purgeClips(keepingProviders: ["device"])
        XCTAssertEqual(files(), ["cloudGeneric.json", "generic.json", "other.json", "personal.json"])
        let c = await served(cache, "cloudGeneric")
        XCTAssertFalse(c, "a cloud clip the consent purge could not delete is withheld")
        for key in ["other", "generic", "personal"] {
            let s = await served(cache, key)
            XCTAssertTrue(s, "\(key) is kept")
        }

        // Relaunch before the retry: still withheld.
        let relaunched = FileAudioCache(directory: dir, fileOps: r.ops)
        await relaunched.purgePersonalItems()
        XCTAssertTrue(files().contains("cloudGeneric.json"), "the launch purge keeps on-device... cloud generic clip")
        let c2 = await served(relaunched, "cloudGeneric")
        XCTAssertFalse(c2, "still withheld after relaunch")

        r.fail([])
        await relaunched.purgeExpired()
        XCTAssertFalse(files().contains("cloudGeneric.json"))
        let g = await served(relaunched, "generic")
        XCTAssertTrue(g)
    }

    // MARK: Partial deletes

    func testPartialDeleteLeavingOnlyAudioKeepsRetryingTheOrphan() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        await cache.store(clip(1, sources: [itemA]), for: "personal")
        try Data([0]).write(to: dir.appendingPathComponent("personal.wav"))
        r.fail(["personal.wav"])
        await cache.purgeAllPersonal()
        XCTAssertEqual(files(), ["personal.wav"], "metadata removed, audio left")
        r.fail([])
        await cache.purgeExpired()
        XCTAssertEqual(files(), [], "the orphaned audio is retried and removed")
    }

    func testPartialDeleteLeavingMetadataWithholdsTheClip() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        await cache.store(clip(1, sources: [itemA]), for: "personal")
        try Data([0]).write(to: dir.appendingPathComponent("personal.wav"))
        r.fail(["personal.json"])
        await cache.purge(sourceItemIDs: [itemA])
        XCTAssertEqual(files(), ["personal.json"], "audio removed, metadata left")
        let p = await served(cache, "personal")
        XCTAssertFalse(p)
        r.fail([])
        await cache.purgeExpired()
        XCTAssertEqual(files(), [])
    }

    // MARK: New stores and counts

    func testASuccessfulStoreOfAWithheldKeyServesTheNewClip() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        await cache.store(clip(1, sources: [itemA]), for: "personal")
        r.fail(["personal.json"])
        await cache.purgeAllPersonal()
        let old = await served(cache, "personal")
        XCTAssertFalse(old)
        r.fail([])
        await cache.store(clip(8, sources: [itemA]), for: "personal")
        let new = await cache.audio(for: "personal")
        XCTAssertEqual(new?.data, Data([8]), "a new clip written after the purge replaces the old bytes")
    }

    func testAFailedStoreOfAWithheldKeyKeepsItWithheld() async throws {
        let r = Removals()
        let failWrite = WriteSwitch()
        let ops = CacheFileOps(write: { data, url in
            if failWrite.on { throw CocoaError(.fileWriteOutOfSpace) }
            try ProtectedFile.write(data, to: url)
        }, remove: r.ops.remove)
        let cache = FileAudioCache(directory: dir, fileOps: ops)
        await cache.store(clip(1, sources: [itemA]), for: "personal")
        r.fail(["personal.json"])
        await cache.purgeAllPersonal()
        failWrite.on = true
        await cache.store(clip(8, sources: [itemA]), for: "personal")
        failWrite.on = false
        let p = await cache.audio(for: "personal")
        XCTAssertNil(p, "a write that failed leaves the old bytes, which stay withheld")
    }

    func testFileCountStillReportsFilesLeftByAFailedPurge() async throws {
        let r = Removals()
        let cache = FileAudioCache(directory: dir, fileOps: r.ops)
        try await seed(cache)
        r.fail(["personal.json"])
        await cache.purgeAllPersonal()
        let count = await cache.fileCount()
        XCTAssertEqual(count.files, 3)
        XCTAssertEqual(count.personal, 1)
    }
}

private final class WriteSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var on: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
