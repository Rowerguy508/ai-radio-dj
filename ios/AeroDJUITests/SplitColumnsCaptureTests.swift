import XCTest
import UIKit

/// #499 (-Nova), draft capture only: the real station split with a station selected at window
/// widths 340, 540, 639, 640, 680, 900 and 1024 (`SplitColumnsCaptureScenario`), at an iPad's
/// height, regular width class wherever the width can be regular (340 is compact).
///
/// This records what the split does today; it asserts nothing about it. The only failures are
/// "the window is too small for the container" and "the container never settled". What to read
/// off each shot (and its `.txt` beside it, also attached): the sidebar's and the player's
/// widths, and whether the player at 420-639 pt is squeezed to 100-299 pt.
///
/// iPad only: a phone window (iPhone, Duo) skips, so no iPhone shot or run changes. The shots
/// are element captures of the container, which never include the status bar, so the clock is
/// not in them. 900 and 1024 need the iPad landscape window; the PNG is normalised upright as
/// in `RailDLayoutTests`. Names are `split-columns-<W>_<device>.png`. Each test and helper is
/// @MainActor, as in RailDLayoutTests (Swift 6). -Nova
final class SplitColumnsCaptureTests: XCTestCase {
    private static let height: CGFloat = 760
    /// `StationsLayoutFixtures.id(1)`, stored as the restore id so the split opens that station.
    private static let restoreID = "5A7E1A70-0000-4000-8000-000000000001"
    private static let playerIdentifiers = ["layout.compact", "layout.studio", "layout.studioStacked"]

    override func setUp() {
        continueAfterFailure = false
    }

    /// 900 and 1024 launch sideways; leave the simulator upright.
    override func tearDown() async throws {
        await MainActor.run { XCUIDevice.shared.orientation = .portrait }
        try await super.tearDown()
    }

    @MainActor func testSplitColumns340() throws { try capture(width: 340) }
    @MainActor func testSplitColumns540() throws { try capture(width: 540) }
    @MainActor func testSplitColumns639() throws { try capture(width: 639) }
    @MainActor func testSplitColumns640() throws { try capture(width: 640) }
    @MainActor func testSplitColumns680() throws { try capture(width: 680) }
    @MainActor func testSplitColumns900() throws { try capture(width: 900) }
    @MainActor func testSplitColumns1024() throws { try capture(width: 1024) }

    @MainActor
    private func capture(width: CGFloat) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Split widths need an iPad window")
        let size = CGSize(width: width, height: Self.height)
        let name = "split-columns-\(Int(width))"
        let app = XCUIApplication()
        app.launchArguments = ["-AeroDJTestStation", "YES", "-AeroDJStudioCapture", "YES",
                               "-AeroDJStudioCaptureScenario", "splitColumns\(Int(width))",
                               "-AeroDJRestoreStationID", Self.restoreID]
        // 820 pt is the widest iPad Air 11" portrait window; wider containers need landscape.
        XCUIDevice.shared.orientation = width > 820 ? .landscapeLeft : .portrait
        app.launchUntilAccessible(readyIdentifier: "capture.splitColumnsContainer", in: self)
        defer { app.terminateAtTeardown() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), "no window\n\(app.debugDescription)")
        guard window.frame.width >= size.width, window.frame.height >= size.height else {
            XCTFail("window \(window.frame.size) is smaller than the \(size) container")
            return
        }
        let container = app.descendants(matching: .any)["capture.splitColumnsContainer"]
        let box = try settledFrame(of: container, size: size)
        let any = app.descendants(matching: .any)
        let player = Self.playerIdentifiers.map { any[$0] }.first { $0.waitForExistence(timeout: 5) }
        if let player { _ = try? settledFrame(of: player, size: nil) }
        let report = measurement(name: name, box: box, sidebar: any["split.sidebar"], player: player)
        save(app, name, container: container, report: report)
    }

    /// The element's frame once it has stopped moving, polled, never a fixed sleep. With a
    /// `size`, also once it has that size.
    @MainActor
    private func settledFrame(of element: XCUIElement, size: CGSize?) throws -> CGRect {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "element missing \(element.identifier)")
        let deadline = Date().addingTimeInterval(10)
        var last = CGRect.null
        while Date() < deadline {
            let frame = element.frame
            let sized = size.map { abs(frame.width - $0.width) <= 1 && abs(frame.height - $0.height) <= 1 } ?? true
            if sized, frame == last { return frame }
            last = frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        if let size { XCTFail("\(element.identifier) never settled at \(size): \(element.frame)") }
        return last
    }

    /// Frames relative to the container's origin, in points. Read from the accessibility tree:
    /// a collapsed sidebar is reported as not existing, never guessed.
    @MainActor
    private func measurement(name: String, box: CGRect, sidebar: XCUIElement, player: XCUIElement?) -> String {
        func rect(_ r: CGRect) -> String {
            String(format: "x %.1f y %.1f w %.1f h %.1f", r.minX - box.minX, r.minY - box.minY, r.width, r.height)
        }
        var lines = ["\(name)", String(format: "container w %.1f h %.1f", box.width, box.height)]
        if sidebar.exists {
            lines.append("sidebar (split.sidebar): exists, hittable \(sidebar.isHittable), \(rect(sidebar.frame))")
        } else {
            lines.append("sidebar (split.sidebar): not in the accessibility tree")
        }
        if let player {
            let frame = player.frame
            lines.append("player (\(player.identifier)): \(rect(frame))")
            lines.append(String(format: "detail width %.1f pt; under 320: %@; under 300: %@", frame.width,
                                frame.width < 320 ? "yes" : "no", frame.width < 300 ? "yes" : "no"))
        } else {
            lines.append("player: none of \(Self.playerIdentifiers.joined(separator: ", ")) in the tree")
        }
        return lines.joined(separator: "\n")
    }

    /// The shot is the container element, never the screen around it, so the status bar (and
    /// its clock) is not in it. Landscape: normalised upright, as in `RailDLayoutTests.save`.
    @MainActor
    private func save(_ app: XCUIApplication, _ name: String, container: XCUIElement, report: String) {
        let shot = container.screenshot()
        let png: Data
        let attachment: XCTAttachment
        if XCUIDevice.shared.orientation.isLandscape {
            let image = uprightLandscapeImage(shot.image)
            png = image.pngData() ?? shot.pngRepresentation
            attachment = XCTAttachment(image: image)
        } else {
            png = shot.pngRepresentation
            attachment = XCTAttachment(screenshot: shot)
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let text = XCTAttachment(string: report)
        text.name = "\(name)-measure"
        text.lifetime = .keepAlways
        add(text)
        print("SPLIT-COLUMNS \(report.replacingOccurrences(of: "\n", with: " | "))")
        if let dir = ProcessInfo.processInfo.environment["STUDIO_SCREENSHOT_DIR"], !dir.isEmpty {
            let device = UIDevice.current.name.replacingOccurrences(of: " ", with: "-")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)_\(device).png"))
            try? report.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)_\(device).txt"),
                              atomically: true, encoding: .utf8)
        }
    }

    private func uprightLandscapeImage(_ image: UIImage) -> UIImage {
        let baked = image.imageOrientation == .up ? image : drawnUpright(image)
        guard baked.size.height > baked.size.width else { return baked }
        return rotated90Counterclockwise(baked)
    }

    private func drawnUpright(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let size = image.size
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private func rotated90Counterclockwise(_ image: UIImage) -> UIImage {
        let size = CGSize(width: image.size.height, height: image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.rotate(by: -.pi / 2)
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }
}
