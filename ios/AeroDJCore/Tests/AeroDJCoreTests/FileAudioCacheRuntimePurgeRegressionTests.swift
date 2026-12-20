import XCTest
@testable import AeroDJCore

private final class Removals2: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    func fail(_ on: Bool) { lock.withLock { failing = on } }
    var ops: CacheFileOps {
        CacheFileOps(write: { try ProtectedFile.write($0, to: $1) },
                     remove: { url in
            if self.lock.withLock({ self.failing }) { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        })
    }
}

private final class Exclusion2: BackupExclusionMarking, @unchecked Sendable {
    let fails: Bool
    init(fails: Bool) { self.fails = fails }
    func markExcluded(_ directory: URL) throws { if fails { throw CocoaError(.fileWriteNoPermission) } }
    func isExcluded(_ directory: URL) -> Bool? { !fails }
}

/// Nova's two blocking regressions on 90f09262: backup-exclusion failure on open must still remove
/// allLinesClipTag-only clips, and a corrupt .purge-pending must keep quarantining until a full
/// checked retry succeeds.
final class FileAudioCacheRuntimePurgeRegressionTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-regress-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.deletingLastPathComponent().path)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: record)
    }

    private var record: URL { dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".purge-pending") }
    private var recordExists: Bool { FileManager.default.fileExists(atPath: record.path) }

    private func clip(_ byte: UInt8, sources: [UUID], provider: String = "device") -> CachedAudio {
        CachedAudio(data: Data([byte]), seconds: 1, providerID: provider, voiceID: "v", sourceItemIDs: sources)
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func served(_ cache: FileAudioCache, _ key: String) async -> Bool { await cache.audio(for: key) != nil }

    private func open(_ r: Removals2, exclusionFails: Bool) -> FileAudioCache {
        FileAudioCache(directory: dir, now: { Date() }, backupExclusion: Exclusion2(fails: exclusionFails),
                       backupExclusionLog: { _ in }, fileOps: r.ops)
    }

    // MARK: 1. Backup-exclusion failure on open

    func testFailedMarkOnOpenDeletesAllLinesOnlyClipsToo() async throws {
        let r = Removals2()
        let good = open(r, exclusionFails: false)
        await good.store(clip(1, sources: [VoiceRenderer.allLinesClipTag]), for: "allLines")
        await good.store(clip(2, sources: [UUID()]), for: "personal")
        await good.store(clip(3, sources: []), for: "generic")
        _ = open(r, exclusionFails: true)
        XCTAssertEqual(files(), ["generic.json"], "open failure removes allLines-only clips, as removePersonalGroups did")
    }

    func testFailedMarkOnOpenThatCannotDeleteWithholdsAllLinesOnlyClips() async throws {
        let r = Removals2()
        let good = open(r, exclusionFails: false)
        await good.store(clip(1, sources: [VoiceRenderer.allLinesClipTag]), for: "allLines")
        await good.store(clip(3, sources: []), for: "generic")
        r.fail(true)
        let reopened = open(r, exclusionFails: true)
        XCTAssertEqual(files(), ["allLines.json", "generic.json"])
        let a = await served(reopened, "allLines"), g = await served(reopened, "generic")
        XCTAssertFalse(a, "an allLines-only clip the open purge could not delete is withheld")
        XCTAssertTrue(g)
        r.fail(false)
        await reopened.purgeExpired()
        XCTAssertEqual(files(), ["generic.json"])
    }

    // MARK: 2. Corrupt record

    private func seedAndCorrupt(_ r: Removals2) async throws -> FileAudioCache {
        let cache = open(r, exclusionFails: false)
        await cache.store(clip(1, sources: [UUID()]), for: "personal")
        await cache.store(clip(2, sources: [VoiceRenderer.allLinesClipTag]), for: "allLines")
        await cache.store(clip(3, sources: [], provider: "cloud"), for: "cloudGeneric")
        await cache.store(clip(4, sources: []), for: "generic")
        try Data("not json".utf8).write(to: record)
        let reopened = open(r, exclusionFails: false)
        for key in ["personal", "allLines", "cloudGeneric", "generic"] {
            let s = await served(reopened, key)
            XCTAssertFalse(s, "\(key) is quarantined by a corrupt record")
        }
        return reopened
    }

    func testCorruptRecordWithFailingDeletesKeepsQuarantineAndRecordAcrossSweeps() async throws {
        let r = Removals2()
        let cache = try await seedAndCorrupt(r)
        r.fail(true)
        await cache.purgeExpired()
        await cache.purgeExpired()
        XCTAssertTrue(recordExists, "the corrupt record stays while deletes fail")
        XCTAssertEqual(files(), ["allLines.json", "cloudGeneric.json", "generic.json", "personal.json"])
        for key in ["personal", "allLines", "cloudGeneric", "generic"] {
            let s = await served(cache, key)
            XCTAssertFalse(s, "\(key) stays quarantined")
        }
        // Relaunch: still quarantined.
        let relaunched = open(r, exclusionFails: false)
        let p = await served(relaunched, "personal")
        XCTAssertFalse(p)

        r.fail(false)
        await relaunched.purgeExpired()
        XCTAssertEqual(files(), [], "once deletes succeed the sweep clears every quarantined clip")
        XCTAssertFalse(recordExists)
        await relaunched.store(clip(5, sources: []), for: "generic")
        let g = await served(relaunched, "generic")
        XCTAssertTrue(g, "withholding ends")
    }

    func testCorruptRecordListingFailureKeepsQuarantineAndRecord() async throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores directory permissions") }
        let r = Removals2()
        let cache = try await seedAndCorrupt(r)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        await cache.purgeExpired()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(recordExists)
        let p = await served(cache, "personal")
        XCTAssertFalse(p)
    }

    func testCorruptRecordIsNotClearedByANarrowerPurge() async throws {
        let r = Removals2()
        let cache = try await seedAndCorrupt(r)
        await cache.purge(sourceItemIDs: [UUID()])
        XCTAssertTrue(recordExists, "a narrower purge does not rewrite or delete the corrupt record")
        XCTAssertEqual(try Data(contentsOf: record), Data("not json".utf8))
        await cache.purgeClips(keepingProviders: ["device"])
        XCTAssertEqual(try Data(contentsOf: record), Data("not json".utf8))
        // Still quarantined in this process, not only after a relaunch.
        for key in files().map({ ($0 as NSString).deletingPathExtension }) {
            let s = await served(cache, key)
            XCTAssertFalse(s, "\(key) stays quarantined after narrower purges")
        }
        // Whatever the narrower purges removed, what is left stays quarantined, across relaunch too.
        let relaunched = open(r, exclusionFails: false)
        for key in files().map({ ($0 as NSString).deletingPathExtension }) {
            let s = await served(relaunched, key)
            XCTAssertFalse(s, "\(key) stays quarantined after relaunch")
        }
        XCTAssertFalse(files().isEmpty)
    }

    func testClipStoredAfterTheCorruptRecordWasSeenIsServed() async throws {
        let r = Removals2()
        let cache = try await seedAndCorrupt(r)
        await cache.store(clip(9, sources: []), for: "new")
        let n = await served(cache, "new")
        XCTAssertTrue(n)
        XCTAssertTrue(recordExists)
        XCTAssertEqual(try Data(contentsOf: record), Data("not json".utf8), "a store does not overwrite the corrupt record")
        let relaunched = open(r, exclusionFails: false)
        let n2 = await served(relaunched, "new")
        XCTAssertFalse(n2, "after relaunch the corrupt record quarantines everything on disk")
    }
}
