import XCTest
import UIKit

/// #465 item 10 (-Nova): Library, Stations and Settings at the unfolded Duo's inner display
/// (640 × 820 pt, compact class) and at narrow Split View (340 × 760 pt, compact class). The
/// captures (`AppWideCaptureScenario`) draw the real screens in a fixed container, so these run
/// on any simulator whose window is big enough. Saves `duo-wide-library`, `duo-wide-stations`
/// and `duo-wide-settings` (required in ios.yml, like `duo-wide-ready`) plus the narrow shots.
final class AppWideLayoutTests: XCTestCase {
    private static let duo = CGSize(width: 640, height: 820)
    private static let duoLandscape = CGSize(width: 820, height: 640)
    private static let narrow = CGSize(width: 340, height: 760)

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ scenario: String, size: CGSize,
                        orientation: UIDeviceOrientation = .portrait) throws -> (XCUIApplication, CGRect) {
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJStudioCaptureScenario", scenario]
        XCUIDevice.shared.orientation = orientation
        app.launchUntilAccessible(readyIdentifier: "capture.appWideContainer", in: self)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), "no window\n\(app.debugDescription)")
        try XCTSkipUnless(window.frame.width >= size.width && window.frame.height >= size.height,
                          "window \(window.frame.size) is smaller than the \(size) container")
        let loading = app.descendants(matching: .any)["capture.loading"]
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: loading)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 20), .completed, "capture still loading\n\(app.debugDescription)")
        let failed = app.descendants(matching: .any)["capture.failed"]
        if failed.exists { XCTFail(failed.label) }
        return (app, try settledContainer(app, size: size))
    }

    /// The container's frame once it has its final size, polled, never a fixed sleep.
    @MainActor
    private func settledContainer(_ app: XCUIApplication, size: CGSize) throws -> CGRect {
        let container = app.descendants(matching: .any)["capture.appWideContainer"]
        XCTAssertTrue(container.waitForExistence(timeout: 10), "container missing\n\(app.debugDescription)")
        let deadline = Date().addingTimeInterval(10)
        var last = CGRect.null
        while Date() < deadline {
            let frame = container.frame
            if abs(frame.width - size.width) <= 1, abs(frame.height - size.height) <= 1, frame == last { return frame }
            last = frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("container never settled at \(size): \(container.frame)")
        return last
    }

    @MainActor
    private func assertTarget(_ element: XCUIElement, in box: CGRect, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        assertAtLeastPoints(element.frame.height, 44, "\(name) \(element.frame)", file: file, line: line)
        XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(element.frame), "\(name) left the container", file: file, line: line)
    }

    @MainActor
    private func decision(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any)["appWide.decision"].label
    }

    @MainActor
    private func openLibraryTab(_ app: XCUIApplication) {
        let source = app.segmentedControls["addStation.playlistSource"]
        XCTAssertTrue(source.waitForExistence(timeout: 10), "playlist source missing\n\(app.debugDescription)")
        source.buttons["Your library"].tap()
    }

    private func libraryRow(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        let names = ["Road Trip", "Sunday Slow", "Focus Flow", "Late Night Drive"]
        return app.buttons["[TEST] \(names[index]), \(12 + index * 7) songs"]
    }

    // MARK: Duo inner display

    @MainActor
    func testDuoWideLibraryIsTwoReadableColumns() throws {
        let (app, box) = try launch("duoWideLibrary", size: Self.duo)
        XCTAssertEqual(decision(app), "wide 2 40")
        openLibraryTab(app)
        XCTAssertTrue(app.descendants(matching: .any)["addStation.results.grid"].waitForExistence(timeout: 10),
                      "library grid missing\n\(app.debugDescription)")
        let first = libraryRow(app, 0)
        let second = libraryRow(app, 1)
        let third = libraryRow(app, 2)
        XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(second.exists && third.exists, app.debugDescription)
        // Across, then down: VoiceOver reads the same order as the phone list.
        XCTAssertEqual(first.frame.midY, second.frame.midY, accuracy: 1, "rows 1 and 2 share a line")
        XCTAssertLessThan(first.frame.maxX, second.frame.minX, "row 2 is the second column")
        XCTAssertGreaterThan(third.frame.minY, first.frame.maxY, "row 3 starts the next line")
        for (name, row) in [("row 1", first), ("row 2", second), ("row 3", third)] {
            assertTarget(row, in: box, name)
        }
        // Readable width: 40 pt inset plus the 20 pt gutter on each side.
        XCTAssertGreaterThanOrEqual(first.frame.minX, box.minX + 59, "left edge \(first.frame)")
        XCTAssertLessThanOrEqual(second.frame.maxX, box.maxX - 59, "right edge \(second.frame)")
        let next = app.buttons["addStation.next"]
        XCTAssertTrue(next.exists)
        XCTAssertGreaterThanOrEqual(next.frame.minX, box.minX + 59, "the footer holds the same width")
        XCTAssertTrue(app.buttons["addStation.cancel"].exists, "Cancel stays in the bar")
        save(app, "duo-wide-library")
    }

    @MainActor
    func testDuoWideStationsIsAGridOfTheCarouselCards() throws {
        let (app, box) = try launch("duoWideStations", size: Self.duo)
        XCTAssertEqual(decision(app), "wide 3 0")
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any["stations.grid"].waitForExistence(timeout: 10), "grid missing\n\(app.debugDescription)")
        XCTAssertFalse(any["stations.carousel"].exists, "the grid replaces the carousel at Duo width")
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'stations.card.'"))
        XCTAssertGreaterThanOrEqual(cards.count, 2, app.debugDescription)
        let first = cards.element(boundBy: 0)
        let second = cards.element(boundBy: 1)
        XCTAssertEqual(first.frame.minY, second.frame.minY, accuracy: 1, "two stations on one row")
        XCTAssertLessThan(first.frame.maxX, second.frame.minX)
        assertTarget(first, in: box, "card 1")
        assertTarget(second, in: box, "card 2")
        XCTAssertGreaterThanOrEqual(first.frame.width, 160, "a card keeps room for its name")
        // Same VoiceOver text as the carousel card: name, then the vibe line, and a hint.
        XCTAssertFalse(first.label.isEmpty)
        save(app, "duo-wide-stations")
        first.tap()
        XCTAssertTrue(first.isSelected, "a tap uses the split's selection path")
    }

    /// #492: scrolling the inner-display grid writes `aerodj.stations.scrollAnchor`
    /// (via `scrollTargetLayout`), and folding back to the phone carousel keeps that card.
    /// Waits on the stored-focus readout, not a delay.
    @MainActor
    func testFoldingBackFromTheStationsGridRestoresTheScrolledCard() throws {
        let (app, _) = try launch("duoWideStationsFold", size: Self.duo)
        let any = app.descendants(matching: .any)
        let grid = any["stations.grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "grid missing\n\(app.debugDescription)")
        XCTAssertFalse(any["stations.carousel"].exists, "the grid is showing at Duo width")
        let anchor = any["stations.scrollAnchor"]
        XCTAssertTrue(anchor.waitForExistence(timeout: 5), "focus readout missing")
        let fold = app.buttons["stations.fold"]
        XCTAssertTrue(fold.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(fold.frame.height, 44 - 0.01)

        // Swipe the grid so `scrollPosition` writes the stored focus. The fixture
        // cards sit below the first row; a swipe that does not update the readout
        // means `scrollTargetLayout` is still missing.
        let before = anchor.label
        var after = before
        for _ in 0..<4 {
            grid.swipeUp()
            let moved = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label != %@ AND label != %@", before, "none"),
                object: anchor)
            if XCTWaiter().wait(for: [moved], timeout: 2) == .completed {
                after = anchor.label
                break
            }
        }
        XCTAssertFalse(after.isEmpty || after == "none" || after == before,
                       "scrolling the grid did not update stations.scrollAnchor (was \(before))\n\(app.debugDescription)")

        fold.tap()
        _ = try settledContainer(app, size: CGSize(width: 390, height: 844))
        XCTAssertTrue(any["stations.carousel"].waitForExistence(timeout: 10),
                      "the phone path is the carousel\n\(app.debugDescription)")
        XCTAssertFalse(any["stations.grid"].exists, "the grid must go away on the phone path")
        XCTAssertEqual(anchor.label, after, "folding back dropped the scrolled card")
        let focused = app.buttons["stations.card.\(after)"]
        XCTAssertTrue(focused.waitForExistence(timeout: 5), "the scrolled card is missing from the carousel")
    }

    @MainActor
    func testDuoWideSettingsIsOneReadableColumnWithDoneInTheBar() throws {
        let (app, box) = try launch("duoWideSettings", size: Self.duo)
        XCTAssertEqual(decision(app), "wide 1 40")
        let toggle = app.switches["settings.talkoverToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "talk-over row missing\n\(app.debugDescription)")
        let cell = app.cells.containing(.switch, identifier: "settings.talkoverToggle").firstMatch
        let row = cell.exists ? cell.frame : toggle.frame
        XCTAssertGreaterThanOrEqual(row.minX, box.minX + 59, "the row is inset to the readable width: \(row)")
        XCTAssertLessThanOrEqual(row.maxX, box.maxX - 59, "the row is inset to the readable width: \(row)")
        let done = app.buttons["settings.done"]
        XCTAssertTrue(done.exists)
        // System toolbar button; XCUITest reports the label frame, not the 44pt bar hit area.
        XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(done.frame), "Done left the container")
        XCTAssertGreaterThan(done.frame.midX, box.midX, "Done stays on the bar's trailing side")
        save(app, "duo-wide-settings")
    }

    /// Onboarding (`LocalAreaPrompt`): the 560 pt column at Duo width. Layout only; the
    /// copy is pinned by `LocalAreaPromptCopyTests` (Linux).
    @MainActor
    func testDuoWideLocalAreaPromptIsTheReadableColumn() throws {
        let (app, box) = try launch("duoWideLocalArea", size: Self.duo)
        XCTAssertEqual(decision(app), "wide 1 40")
        let approximate = app.buttons["localArea.approximate"]
        XCTAssertTrue(approximate.waitForExistence(timeout: 10), "prompt missing\n\(app.debugDescription)")
        XCTAssertEqual(approximate.label, "Use approximate location")
        XCTAssertEqual(app.buttons["localArea.manual"].label, "Enter a city or ZIP instead")
        XCTAssertEqual(app.buttons["localArea.notNow"].label, "Not now")
        XCTAssertTrue(app.staticTexts["Local weather and news?"].exists)
        // 40 pt inset plus the prompt's own 24 pt padding on each side.
        for id in ["localArea.approximate", "localArea.manual", "localArea.notNow"] {
            let button = app.buttons[id]
            XCTAssertGreaterThanOrEqual(button.frame.minX, box.minX + 63, "\(id) \(button.frame)")
            XCTAssertLessThanOrEqual(button.frame.maxX, box.maxX - 63, "\(id) \(button.frame)")
            XCTAssertTrue(box.contains(button.frame), "\(id) left the container")
            assertTarget(button, in: box, id) // #515 N1 (Fry): 44 pt minimum height
        }
        let title = app.staticTexts["Local weather and news?"]
        XCTAssertGreaterThanOrEqual(title.frame.minX, box.minX + 63, "title \(title.frame)")
        save(app, "duo-wide-localarea")
    }

    /// #461 PR 3 (-Nova): Open-Duo Landscape (`820 × 640 pt`) horizontal two-pane Library picker.
    @MainActor
    func testDuoLandscapeLibraryTwoPane() throws {
        let (app, box) = try launch("duoLandscapeLibrary", size: Self.duoLandscape, orientation: .landscapeLeft)
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any["library.twoPane"].waitForExistence(timeout: 10),
                      "two-pane library missing\n\(app.debugDescription)")
        let controls = any["library.pane.controls"]
        let results = any["library.pane.results"]
        let rail = any["library.rail"]
        XCTAssertTrue(controls.exists && results.exists && rail.exists,
                      "expected controls, results, and rail\n\(app.debugDescription)")

        openLibraryTab(app)
        let first = libraryRow(app, 0)
        let second = libraryRow(app, 1)
        XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(second.exists, app.debugDescription)
        XCTAssertFalse(any["addStation.results.grid"].exists,
                       "two-pane right column uses a single-column list, never a nested grid")

        // Fold gutter centered on box.midX (x = 410 pt on 820 × 640).
        XCTAssertLessThanOrEqual(controls.frame.maxX, box.midX - 15,
                                 "left controls pane crossed fold gutter: \(controls.frame) midX=\(box.midX)")
        XCTAssertGreaterThanOrEqual(results.frame.minX, box.midX + 15,
                                    "right results pane crossed fold gutter: \(results.frame) midX=\(box.midX)")
        XCTAssertGreaterThanOrEqual(rail.frame.minX, results.frame.maxX - 1,
                                    "rail must trail right pane: rail=\(rail.frame) results=\(results.frame)")

        // Single-column results in the right pane, ≥ 44 pt hit targets.
        XCTAssertGreaterThan(second.frame.minY, first.frame.maxY - 1, "one column in right pane")
        assertTarget(first, in: box, "row 1")
        assertTarget(second, in: box, "row 2")

        let cancel = app.buttons["addStation.cancel"]
        let next = app.buttons["addStation.next"]
        XCTAssertTrue(cancel.exists && next.exists, "rail buttons missing\n\(app.debugDescription)")
        assertTarget(cancel, in: box, "cancel")
        assertTarget(next, in: box, "next")
        XCTAssertGreaterThanOrEqual(cancel.frame.width, 43.5, "cancel target width \(cancel.frame)")
        XCTAssertGreaterThanOrEqual(next.frame.width, 43.5, "next target width \(next.frame)")
        XCTAssertGreaterThanOrEqual(cancel.frame.minX, rail.frame.minX - 1, "cancel lives in rail")
        XCTAssertGreaterThanOrEqual(next.frame.minX, rail.frame.minX - 1, "next lives in rail")

        save(app, "duo-landscape-library", container: any["capture.appWideContainer"])
    }

    /// #461 PR 4 (-Nova): Open-Duo Landscape (`820 × 640 pt`) horizontal two-pane Onboarding
    /// (`LocalAreaPrompt`), keeping `LocalAreaConsentCopy` labels and actions 100% verbatim.
    @MainActor
    func testDuoLandscapeLocalAreaTwoPane() throws {
        let (app, box) = try launch("duoLandscapeLocalArea", size: Self.duoLandscape, orientation: .landscapeLeft)
        let any = app.descendants(matching: .any)
        // The two-pane HStack fills the 820 x 640 container, so XCUI folds its identifier into
        // capture.appWideContainer (Studio job 138221795660). The actions pane only renders in
        // two-pane mode, so wait on it instead.
        XCTAssertTrue(any["onboarding.localArea.pane.actions"].waitForExistence(timeout: 10),
                      "two-pane onboarding missing\n\(app.debugDescription)")
        let copyPane = any["onboarding.localArea.pane.copy"]
        let actionsPane = any["onboarding.localArea.pane.actions"]
        XCTAssertTrue(copyPane.exists && actionsPane.exists,
                      "expected copy and actions panes\n\(app.debugDescription)")

        // Verbatim copy and labels (locked by LocalAreaPromptCopyTests).
        let title = app.staticTexts["Local weather and news?"]
        let approximate = app.buttons["localArea.approximate"]
        let manual = app.buttons["localArea.manual"]
        let notNow = app.buttons["localArea.notNow"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(approximate.exists && manual.exists && notNow.exists, app.debugDescription)
        XCTAssertEqual(approximate.label, "Use approximate location")
        XCTAssertEqual(manual.label, "Enter a city or ZIP instead")
        XCTAssertEqual(notNow.label, "Not now")

        // Fold gutter centered on box.midX (x = 410 pt on 820 × 640).
        XCTAssertLessThanOrEqual(copyPane.frame.maxX, box.midX - 15,
                                 "copy pane crossed fold gutter: \(copyPane.frame) midX=\(box.midX)")
        XCTAssertGreaterThanOrEqual(actionsPane.frame.minX, box.midX + 15,
                                    "actions pane crossed fold gutter: \(actionsPane.frame) midX=\(box.midX)")

        for (id, button) in [("localArea.approximate", approximate),
                             ("localArea.manual", manual),
                             ("localArea.notNow", notNow)] {
            assertTarget(button, in: box, id)
            XCTAssertGreaterThanOrEqual(button.frame.minX, box.midX + 15,
                                        "\(id) crossed into fold gutter: \(button.frame)")
        }

        save(app, "duo-landscape-localarea", container: any["capture.appWideContainer"])
    }

    // MARK: #615 owner shots: the whole 820 × 640 frame, upright

    /// #615 capture (-Nova): the landscape shots above launch in `.landscapeLeft`, and on the
    /// hosted iPad sim an element screenshot then comes back sideways (portrait-origin
    /// framebuffer; the 64de43a5 app screenshot also cut the actions pane off). The container's
    /// size, not the device's orientation, picks the two-pane layout, and the 820 × 640 frame
    /// fits the iPad's portrait window (820 pt wide), so these launch upright and save the
    /// container: the full frame, both panes, the right way up. Smaller windows (every iPhone)
    /// skip, so no iPhone PNG changes.
    @MainActor
    func testDuoLandscapeLocalAreaFullFrameShot() throws {
        let (app, box) = try launch("duoLandscapeLocalArea", size: Self.duoLandscape, orientation: .portrait)
        let any = app.descendants(matching: .any)
        let actionsPane = any["onboarding.localArea.pane.actions"]
        XCTAssertTrue(actionsPane.waitForExistence(timeout: 10),
                      "two-pane onboarding missing\n\(app.debugDescription)")
        let copyPane = any["onboarding.localArea.pane.copy"]
        XCTAssertTrue(copyPane.exists, "copy pane missing\n\(app.debugDescription)")
        for (name, pane) in [("copy pane", copyPane), ("actions pane", actionsPane)] {
            XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(pane.frame), "\(name) left the frame: \(pane.frame) in \(box)")
        }
        for id in ["localArea.approximate", "localArea.manual", "localArea.notNow"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.exists, "\(id) missing\n\(app.debugDescription)")
            assertTarget(button, in: box, id)
            XCTAssertGreaterThanOrEqual(button.frame.minX, box.midX + 15, "\(id) crossed into fold gutter: \(button.frame)")
        }
        save(app, "duo-landscape-localarea-full", container: any["capture.appWideContainer"])
    }

    /// #615 capture (-Nova): Cloud Voice Consent v3 as its two-pane sheet in the 820 × 640
    /// frame: disclosure left, the two answers right, the fold gutter between. Labels are the
    /// sheet's own `CloudVoiceConsentCopy` strings; nothing is tapped.
    @MainActor
    func testDuoLandscapeCloudConsentFullFrameShot() throws {
        let (app, box) = try launch("duoLandscapeCloudConsent", size: Self.duoLandscape, orientation: .portrait)
        let any = app.descendants(matching: .any)
        let actionsPane = any["onboarding.consent.pane.actions"]
        XCTAssertTrue(actionsPane.waitForExistence(timeout: 10),
                      "two-pane consent missing\n\(app.debugDescription)")
        let copyPane = any["onboarding.consent.pane.copy"]
        XCTAssertTrue(copyPane.exists, "copy pane missing\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Use a cloud voice?"].exists, app.debugDescription)
        XCTAssertLessThanOrEqual(copyPane.frame.maxX, box.midX - 15,
                                 "copy pane crossed fold gutter: \(copyPane.frame) midX=\(box.midX)")
        XCTAssertGreaterThanOrEqual(actionsPane.frame.minX, box.midX + 15,
                                    "actions pane crossed fold gutter: \(actionsPane.frame) midX=\(box.midX)")
        for (name, pane) in [("copy pane", copyPane), ("actions pane", actionsPane)] {
            XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(pane.frame), "\(name) left the frame: \(pane.frame) in \(box)")
        }
        let accept = app.buttons["cloudVoiceConsent.accept"]
        let decline = app.buttons["cloudVoiceConsent.decline"]
        XCTAssertTrue(accept.exists && decline.exists, "answers missing\n\(app.debugDescription)")
        XCTAssertEqual(accept.label, "Use cloud voice")
        XCTAssertEqual(decline.label, "Keep on-device voice")
        for (id, button) in [("accept", accept), ("decline", decline)] {
            assertTarget(button, in: box, id)
            XCTAssertGreaterThanOrEqual(button.frame.minX, box.midX + 15, "\(id) crossed into fold gutter: \(button.frame)")
        }
        save(app, "duo-landscape-cloud-consent", container: any["capture.appWideContainer"])
    }

    // MARK: Narrow Split View: the phone path, unchanged

    @MainActor
    func testNarrowSplitLibraryKeepsThePhoneList() throws {
        let (app, box) = try launch("splitNarrowLibrary", size: Self.narrow)
        XCTAssertEqual(decision(app), "phone 1 0")
        openLibraryTab(app)
        let first = libraryRow(app, 0)
        let second = libraryRow(app, 1)
        XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["addStation.results.grid"].exists, "no grid on the phone path")
        XCTAssertGreaterThan(second.frame.minY, first.frame.maxY - 1, "one column")
        XCTAssertEqual(first.frame.minX, box.minX + 20, accuracy: 1, "the phone's 20 pt gutter")
        assertTarget(first, in: box, "row 1")
        save(app, "split-narrow-library")
    }

    @MainActor
    func testNarrowSplitStationsKeepsTheCarousel() throws {
        let (app, _) = try launch("splitNarrowStations", size: Self.narrow)
        XCTAssertEqual(decision(app), "phone 1 0")
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any["stations.carousel"].waitForExistence(timeout: 10), "carousel missing\n\(app.debugDescription)")
        XCTAssertFalse(any["stations.grid"].exists, "no grid on the phone path")
        save(app, "split-narrow-stations")
    }

    @MainActor
    func testNarrowSplitSettingsKeepsTheSystemInset() throws {
        let (app, box) = try launch("splitNarrowSettings", size: Self.narrow)
        XCTAssertEqual(decision(app), "phone 1 0")
        let toggle = app.switches["settings.talkoverToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertLessThan(toggle.frame.minX, box.minX + 40, "no extra inset on the phone path")
        let done = app.buttons["settings.done"]
        XCTAssertTrue(done.exists)
        // System toolbar button; XCUITest reports the label frame, not the 44pt bar hit area.
        XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(done.frame), "Done left the container")
        save(app, "split-narrow-settings")
    }

    @MainActor
    /// A landscape app screenshot comes back sideways and cropped on the iPad lane, so the
    /// open-Duo landscape shot saves the container element instead (like StationsLayoutTests).
    /// Every other caller keeps the app screenshot, so those PNGs do not change.
    private func save(_ app: XCUIApplication, _ name: String, container: XCUIElement? = nil) {
        let shot = container.map { $0.screenshot() } ?? app.screenshot()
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
