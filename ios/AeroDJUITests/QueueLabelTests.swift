import XCTest
import UIKit

/// Queue VoiceOver label (#810/#811, -Nova): every `queue.affordance` control reads label
/// "Queue" with the next song as its value, "Up next: <title> by <artist>" (the playing
/// fixture queues "Slow Burn" by "Neon Harbor"). Test-only; no assertion elsewhere changed.
final class QueueLabelTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private static let upNextValue = "Up next: Slow Burn by Neon Harbor"

    /// Same capture launch as StudioScreenTests (playing scenario).
    @MainActor
    private func launchPlaying(largeText: Bool = false, segment: String? = nil,
                               orientation: UIDeviceOrientation = .portrait) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJResetContinuity", "YES"]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
        }
        if let segment { app.launchArguments += ["-AeroDJStudioCaptureSegment", segment] }
        XCUIDevice.shared.orientation = orientation
        app.launchUntilAccessible(readyIdentifiers: ["layout.compact", "layout.studio", "layout.studioStacked", "capture.failed"], in: self)
        return app
    }

    @MainActor
    private func assertQueueReading(_ queue: XCUIElement, _ what: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(queue.waitForExistence(timeout: 10), "\(what) missing\n", file: file, line: line)
        XCTAssertEqual(queue.label, "Queue", "\(what) label", file: file, line: line)
        XCTAssertEqual(queue.value as? String, Self.upNextValue, "\(what) value", file: file, line: line)
    }

    /// The folded bottom-toolbar Queue (`FoldedToolbar`). An iPhone in landscape is the centred
    /// column (wide, shorter than the Duo), which keeps that toolbar. Portrait is the closed
    /// reskin, whose Queue is the rail button instead.
    @MainActor
    func testFoldedToolbarQueueLabelAndValue() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                          "iPhone landscape is the centred column; an iPad in landscape is the Duo rail")
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launchPlaying(orientation: .landscapeLeft)
        let any = app.descendants(matching: .any)
        // Geometry, not device name (-Nova): the iPhone Duo window stays 466 x 678 portrait when
        // asked for landscape, so the folded toolbar is not reachable there. Skip before the
        // layout assertions. An iPhone that rotated is wider than tall and keeps running.
        let window = app.windows.firstMatch.frame
        if window.height >= window.width || any["folded.closedRail"].exists {
            throw XCTSkip("Folded toolbar not reachable: window did not rotate to landscape (e.g. iPhone Duo)")
        }
        XCTAssertTrue(any["layout.compact"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(any["folded.closedRail"].exists, "landscape should not be the closed reskin\n\(app.debugDescription)")
        assertQueueReading(app.buttons["queue.affordance"].firstMatch, "folded toolbar Queue")
    }

    /// The Up next card (`QueueAffordance`) in the stacked Studio's chrome bar, which the open
    /// layout shows at accessibility text sizes (`layout.studioStacked`).
    @MainActor
    func testStackedStudioUpNextCardLabelAndValue() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad,
                          "The stacked Studio is the open layout at accessibility text sizes")
        // The workspace segment defaults to Queue (`PlayingScreen` @SceneStorage default), and
        // the Studio hides the Up next card while Zone B shows the queue (`showsUpNext:
        // segment != .queue`, PlayingScreen.swift:405). Open on Tune so the card is drawn. -Nova
        let app = launchPlaying(largeText: true, segment: "tune")
        XCTAssertTrue(app.descendants(matching: .any)["layout.studioStacked"].waitForExistence(timeout: 15),
                      app.debugDescription)
        assertQueueReading(app.buttons["queue.affordance"].firstMatch, "Up next card")
    }
}
