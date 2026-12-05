import XCTest
import UIKit

/// #426 (-Sentinel): the "Shared with" review when the review store can't verify its backup
/// exclusion. Turning on "Include in my briefing" shows the fail-closed alert and leaves the
/// toggle off. Deleting goes ahead and says the choices were reset (Echo's blocker on #591).
/// Saves `shared-inbox-save-failed` and `shared-inbox-delete-reset` (not required in ios.yml).
final class SharedInboxSaveFailedTests: XCTestCase {
    /// The fixture's one note row; present as soon as the review list has drawn.
    private static let noteText = "Lunch moved to noon on Friday."

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testIncludeShowsTheFailClosedAlertAndStaysOff() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJStudioCaptureScenario", "sharedInboxSaveFailed"]
        XCUIDevice.shared.orientation = .portrait
        // The shared helper (#654): waits for the foreground, the window and the note row after
        // launch, and relaunches once on the hosted-Mac accessibility-server error.
        app.launchUntilAccessible(readyIdentifier: Self.noteText, in: self)
        let toggle = app.switches["Include in my briefing"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "0")
        // Tap the switch itself, at its trailing edge, not the label. The switch can exist
        // before it is hittable or before its frame has settled (#728), so a trailing-edge
        // coordinate tap can be dropped (run 46807292334: the switch stayed off and no alert
        // came, with the app in the foreground). Wait until it exists and is hittable before
        // each tap, then tap again, up to three times, until the alert shows. A later tap is
        // only sent while no alert is showing.
        let alert = app.alerts["Something went wrong"]
        let trailing = CGVector(dx: 0.95, dy: 0.5)
        var shown = false
        for attempt in 1...3 where !shown {
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND isHittable == true"),
                object: toggle
            )
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, app.debugDescription)
            // #728: the first tap can be dropped while the list is still settling. Later taps
            // already happen only while no alert is showing; log them so repeats show up in CI,
            // same as the #654 relaunch warning.
            if attempt > 1 {
                let note = "#728 save-failed: first tap on the include switch raised no alert; tapping again (attempt \(attempt) of 3, \(name))"
                print("::warning::\(note)")
                NSLog("AERODJ-TAP-RETRY %@", note)
            }
            toggle.coordinate(withNormalizedOffset: trailing).tap()
            shown = alert.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(shown, app.debugDescription)
        XCTAssertTrue(alert.staticTexts["Couldn't save that change privately, so nothing changed. Please try again."].exists,
                      alert.debugDescription)
        save(app, "shared-inbox-save-failed")
        alert.buttons["OK"].tap()
        XCTAssertEqual(app.switches["Include in my briefing"].value as? String, "0", "not applied")
    }

    @MainActor
    func testDeleteGoesAheadAndSaysTheChoicesWereReset() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJStudioCaptureScenario", "sharedInboxSaveFailed"]
        XCUIDevice.shared.orientation = .portrait
        app.launchUntilAccessible(readyIdentifier: Self.noteText, in: self)
        let note = app.staticTexts[Self.noteText]
        XCTAssertTrue(note.waitForExistence(timeout: 30), app.debugDescription)
        // A swipe that lands while the list is still settling can be dropped (seen once on the
        // Duo after the 0e67e765 forward-merge), so swipe again, up to three times, before failing.
        let delete = app.buttons["Delete"]
        var revealed = false
        for _ in 0..<3 where !revealed {
            note.swipeLeft()
            revealed = delete.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(revealed, app.debugDescription)
        delete.tap()
        let alert = app.alerts["Something went wrong"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(alert.staticTexts["Done, but your choices couldn't be saved privately, so every item is set back to not included. Include the ones you want again."].exists,
                      alert.debugDescription)
        save(app, "shared-inbox-delete-reset")
        alert.buttons["OK"].tap()
        XCTAssertFalse(app.staticTexts[Self.noteText].waitForExistence(timeout: 3), "the delete went ahead")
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
