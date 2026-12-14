import XCTest
import UIKit

/// S07 (-Nova): Previous is blocked because the song cannot be seeked. Launches the
/// `previousBlocked` capture (a speaking break, closed-Duo J) and saves it the same way
/// the other Studio captures do. Not listed in ios.yml. -Atlas
final class PreviousBlockedCaptureTests: XCTestCase {
    /// `railDDuoClosed`, the frame `previousBlocked` draws in.
    private static let closed = CGSize(width: 390, height: 844)

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        await MainActor.run { XCUIDevice.shared.orientation = .portrait }
        try await super.tearDown()
    }

    @MainActor
    func testPreviousBlockedShowsTheJRailPreviousBlocked() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJStudioCaptureScenario", "previousBlocked"]
        XCUIDevice.shared.orientation = .portrait
        app.launchUntilAccessible(readyIdentifiers: ["transport.playPause", "capture.failed"], in: self)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), "no window\n\(app.debugDescription)")
        try XCTSkipUnless(window.frame.width >= Self.closed.width && window.frame.height >= Self.closed.height,
                          "window \(window.frame.size) is smaller than the \(Self.closed) container")
        let loading = app.descendants(matching: .any)["capture.loading"]
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: loading)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 20), .completed, "capture still loading\n\(app.debugDescription)")
        let failed = app.descendants(matching: .any)["capture.failed"]
        if failed.exists { XCTFail(failed.label) }
        let previous = app.descendants(matching: .any)["transport.previous"]
        XCTAssertTrue(previous.waitForExistence(timeout: 15), "Previous is not in the J\n\(app.debugDescription)")
        XCTAssertFalse(previous.isEnabled, "Previous is blocked while the song cannot be seeked")
        save(app, "S07-previous-blocked")
    }

    @MainActor
    private func save(_ app: XCUIApplication, _ name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["STUDIO_SCREENSHOT_DIR"], !dir.isEmpty {
            let device = UIDevice.current.name.replacingOccurrences(of: " ", with: "-")
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name)_\(device).png")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }
}
