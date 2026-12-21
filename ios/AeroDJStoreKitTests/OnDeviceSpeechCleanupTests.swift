import AVFoundation
import AeroDJCore
import XCTest
@testable import AeroDJ

/// App-target coverage for #82 follow-ups (a) and (b), which AeroDJCore cannot reach because
/// `SpeechRenderJob` and `OnDeviceSpeechProvider` live in the app. Hosted in this existing bundle
/// (it already runs in CI on the simulator); nothing here touches StoreKit or the network.
/// Every file lives in a per-test directory under tmp, and no test touches the real
/// `tmp/aerodj-speech/` or the legacy files in tmp itself.
final class OnDeviceSpeechCleanupTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aerodj-82-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func touch(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data([0x01])))
    }

    // MARK: (a) SpeechRenderJob closed guard

    private func pcmBuffer(frames: AVAudioFrameCount = 256) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 22_050,
                                                 channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames  // silence: contents are irrelevant, the file is what matters
        return buffer
    }

    private func makeJob(file name: String) -> (SpeechRenderJob, URL) {
        let url = root.appendingPathComponent(name)
        return (SpeechRenderJob(text: "test", voiceID: "", url: url), url)
    }

    /// Control: before `closeFile()`, a buffer is written, so the closed-guard test below cannot
    /// pass just because `handle` never writes in a test process.
    func testRenderJobWritesBuffersBeforeClose() throws {
        let (job, url) = makeJob(file: "open.caf")
        job.handle(try pcmBuffer(frames: 256))
        XCTAssertTrue(exists(url), "a buffer before close must create the temp file")
        let (frames, rate) = job.closeFile()
        XCTAssertEqual(frames, 256)
        XCTAssertEqual(rate, 22_050)
    }

    /// A buffer that arrives after `closeFile()` is ignored and must not recreate the deleted
    /// temp file (`guard !completion.isFinished, !closed`).
    func testRenderJobIgnoresBufferAfterCloseAndDoesNotRecreateDeletedFile() throws {
        let (job, url) = makeJob(file: "closed.caf")
        job.handle(try pcmBuffer(frames: 256))
        XCTAssertTrue(exists(url))
        let (framesAtClose, rateAtClose) = job.closeFile()
        XCTAssertEqual(framesAtClose, 256)
        // What SpeechTempFiles.withFile does on every exit path.
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(exists(url))

        job.handle(try pcmBuffer(frames: 512))  // late buffer from the synthesizer's queue

        XCTAssertFalse(exists(url), "a late buffer must not recreate the deleted personal-audio file")
        let (framesAfter, rateAfter) = job.closeFile()
        XCTAssertEqual(framesAfter, framesAtClose, "a late buffer must not be counted")
        XCTAssertEqual(rateAfter, rateAtClose)
    }

    /// Same guard when the file was never opened: closing first means no buffer ever creates it.
    func testRenderJobClosedBeforeFirstBufferNeverCreatesFile() throws {
        let (job, url) = makeJob(file: "never-opened.caf")
        let (framesAtClose, _) = job.closeFile()
        XCTAssertEqual(framesAtClose, 0)

        job.handle(try pcmBuffer(frames: 256))
        job.handle(try pcmBuffer(frames: 256))

        XCTAssertFalse(exists(url))
        XCTAssertEqual(job.closeFile().0, 0)
    }

    // MARK: (b) OnDeviceSpeechProvider.init() runs the launch sweep

    private func makeFiles() -> SpeechTempFiles {
        SpeechTempFiles(directory: root.appendingPathComponent("aerodj-speech", isDirectory: true),
                        legacyDirectory: root.appendingPathComponent("legacy-tmp", isDirectory: true))
    }

    /// Provider init drives the sweep: leftovers in the speech directory and legacy
    /// `aerodj-tts-*.caf` files go; decoys stay. (AeroDJCore tests the sweep; this tests the wiring.)
    func testProviderInitSweepsSpeechDirectoryAndLegacyRootFiles() throws {
        let files = makeFiles()
        let leftover = files.directory.appendingPathComponent("\(SpeechTempFiles.prefix)left.caf")
        let legacy = files.legacyDirectory.appendingPathComponent("\(SpeechTempFiles.prefix)old.caf")
        let wrongExtension = files.legacyDirectory.appendingPathComponent("\(SpeechTempFiles.prefix)old.txt")
        let otherApp = files.legacyDirectory.appendingPathComponent("other-app.caf")
        for url in [leftover, legacy, wrongExtension, otherApp] { try touch(url) }
        let gate = SpeechLaunchSweep(files: files)
        XCTAssertFalse(gate.hasRun)

        _ = OnDeviceSpeechProvider(launchSweep: gate)

        XCTAssertTrue(gate.hasRun)
        XCTAssertFalse(exists(leftover), "init must sweep the speech temp directory")
        XCTAssertFalse(exists(legacy), "init must sweep legacy tmp/aerodj-tts-*.caf")
        XCTAssertTrue(exists(wrongExtension), "only .caf legacy files are removed")
        XCTAssertTrue(exists(otherApp), "files without the prefix are never removed")
    }

    /// Once per launch: later providers (one is made per voice route) must not sweep again, or a
    /// render in flight could lose its temp file.
    func testProviderInitSweepsOnlyOncePerGate() throws {
        let files = makeFiles()
        let gate = SpeechLaunchSweep(files: files)
        _ = OnDeviceSpeechProvider(launchSweep: gate)

        let inFlight = files.directory.appendingPathComponent("\(SpeechTempFiles.prefix)in-flight.caf")
        try touch(inFlight)
        _ = OnDeviceSpeechProvider(launchSweep: gate)
        _ = OnDeviceSpeechProvider(launchSweep: gate)

        XCTAssertTrue(exists(inFlight), "a second provider must not sweep a render's live temp file")
    }

    /// The public `init()` uses the process-wide gate, which sweeps the real shared locations.
    /// Checks the wiring without deleting anything outside a test directory: the gate has run
    /// after `init()`, and it points at `SpeechTempFiles.shared`.
    func testPublicInitRunsTheSharedLaunchSweep() {
        _ = OnDeviceSpeechProvider()
        XCTAssertTrue(SpeechLaunchSweep.shared.hasRun)
        XCTAssertEqual(SpeechLaunchSweep.shared.files.directory, SpeechTempFiles.shared.directory)
        XCTAssertEqual(SpeechLaunchSweep.shared.files.legacyDirectory, SpeechTempFiles.shared.legacyDirectory)
    }
}
