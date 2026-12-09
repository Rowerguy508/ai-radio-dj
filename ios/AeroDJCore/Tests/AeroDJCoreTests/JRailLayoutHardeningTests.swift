import XCTest
@testable import AeroDJCore

/// Hardening for the J rail: AX5 text, compact iPad windows, landscape insets,
/// an asymmetric book fold, and the progress clamps. The path the snapshots
/// draw is not moved; only the thumb is kept out from under the status icons. -Nova
final class JRailLayoutHardeningTests: XCTestCase {
    private let corner = JRailLayout.displayCornerRadius
    /// Title2 / subheadline at AX5, large enough that the reserve is the tall box.
    private let ax5 = JRailLayout.TextReserve(titleLineHeight: 53, stationLineHeight: 38,
                                             titleLines: nil, stationLines: nil)

    // MARK: AX5

    func testAX5OnTheIPhoneKeepsTargetsInsideTheSafeArea() {
        let frame = JRailLayout.Frame(width: 390, height: 844, safeTop: 59, safeBottom: 34,
                                      safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                      trailingStatusColumn: 0, cornerRadius: corner)
        let placed = JRailLayout.place(frame, text: ax5)
        XCTAssertGreaterThanOrEqual(placed.path.topY, frame.safeTop,
                                    "the column starts under the status bar, not through it")
        XCTAssertGreaterThan(placed.path.point(at: 1).y, placed.path.topY,
                             "progress 1 is the end of the arc, not the top of the column")
        assertTargetsInside(placed, floorY: frame.safeTop)
        assertPlayAndSkipUnmovedByTheTextBox(placed)
    }

    func testAX5OnTheClosedDuoStaysAtOrBelowTheStatusClearance() {
        let frame = JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 21,
                                      safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                      trailingStatusColumn: 84, cornerRadius: corner)
        let placed = JRailLayout.place(frame, text: ax5)
        let clearance = DuoStationsLayout.statusColumnClearance
        XCTAssertGreaterThanOrEqual(placed.path.topY, clearance)
        XCTAssertEqual(placed.path.topY, clearance, accuracy: 0.001, "the path still meets the clearance")
        XCTAssertGreaterThanOrEqual(placed.path.point(at: 1).y, clearance)
        for step in 0...40 {
            XCTAssertGreaterThanOrEqual(placed.path.point(at: Double(step) / 40).y, clearance,
                                        "a path point sits under the status icons")
        }
        assertTargetsInside(placed, floorY: clearance)
        XCTAssertGreaterThan(placed.path.rightX, 466 - 84)
        assertPlayAndSkipUnmovedByTheTextBox(placed)
    }

    /// The fixture scrubber (72 of 225) sits on the bottom run. Keeping the end
    /// thumb under the icons must not move that thumb, or the shots would change.
    func testTheFixtureThumbStaysOnThePath() {
        let fraction = 72.0 / 225.0
        for frame in [phone, closedDuo] {
            let placed = JRailLayout.place(frame)
            let onPath = placed.path.point(at: fraction)
            let thumb = placed.thumb(at: fraction)
            XCTAssertEqual(thumb.midX, onPath.x, accuracy: 0.001)
            XCTAssertEqual(thumb.midY, onPath.y, accuracy: 0.001)
        }
    }

    // MARK: Compact iPad windows

    func testCompactIPadWindowsFollowTheSizeClassGateAndDoNotClip() {
        let source = layoutSource
        XCTAssertFalse(source.contains("UIDevice"))
        XCTAssertFalse(source.contains("hw.machine"))
        // Regular width is the current player. Compact width plus regular height is
        // the same size class as iPhone portrait, so the size-class gate is true;
        // the phone-bottom container is what actually draws the J.
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .regular, vertical: .regular))
        XCTAssertTrue(JRailLayout.usesRail(horizontal: .compact, vertical: .regular))
        let heights = [1024.0, 1180.0, 1366.0]
        for width in [320.0, 375.0] {
            for height in heights {
                let shows = JRailLayout.showsCompactPortraitRail(
                    horizontal: .compact, vertical: .regular,
                    containerWidth: width, containerHeight: height)
                XCTAssertTrue(shows, "\(width)x\(height) is phone-bottom and compact")
                XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: width, containerHeight: height,
                                                           hinge: nil, divisions: []))
                let placed = JRailLayout.place(ipadSlice(width: width, height: height), text: ax5)
                assertTargetsInside(placed, floorY: 24)
            }
        }
        // 507 pt is wide enough for the Duo placement, so the compact J is not drawn.
        // Without a reported fold the open-book J is not drawn either.
        for height in heights {
            XCTAssertNotEqual(FoldedColumnLayout.controlPlacement(containerWidth: 507, containerHeight: height),
                              .phoneBottom)
            XCTAssertFalse(JRailLayout.showsCompactPortraitRail(
                horizontal: .compact, vertical: .regular, containerWidth: 507, containerHeight: height))
            XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: 507, containerHeight: height,
                                                       hinge: nil, divisions: []))
            let placed = JRailLayout.place(ipadSlice(width: 507, height: height), text: ax5)
            assertTargetsInside(placed, floorY: 24)
        }
    }

    // MARK: Landscape iPhone

    func testLandscapeIPhoneKeepsTheCurrentPlayerOnEitherDynamicIslandSide() {
        let widths = [390.0, 844.0, 932.0]
        let height = 390.0
        for width in widths {
            for (leading, trailing) in [(59.0, 0.0), (0.0, 59.0)] {
                XCTAssertFalse(JRailLayout.showsCompactPortraitRail(
                    horizontal: .compact, vertical: .compact,
                    containerWidth: width, containerHeight: height,
                    safeLeading: leading, safeTrailing: trailing),
                               "\(width) leading \(leading) trailing \(trailing)")
                XCTAssertFalse(JRailLayout.usesRail(horizontal: .compact, vertical: .compact))
            }
        }
        let hinge = FoldAwareness.HingeSample(status: .partiallyOpen, angleDegrees: 90)
        let fold = FoldAwareness.Division(minX: 400, minY: 0, width: 28, height: height, isActive: true)
        XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: 844, containerHeight: height,
                                                   hinge: hinge, divisions: [fold]))
    }

    // MARK: Open book

    func testOpenBookAndAnAsymmetricFoldStayRightOfTheHinge() {
        let hinge = FoldAwareness.HingeSample(status: .partiallyOpen, angleDegrees: 140)
        let centred = FoldAwareness.Division(minX: 396, minY: 0, width: 28, height: 640, isActive: true)
        let asymmetric = FoldAwareness.Division(minX: 360, minY: 0, width: 48, height: 640, isActive: true)
        for fold in [centred, asymmetric] {
            XCTAssertTrue(JRailLayout.usesOpenBookRail(containerWidth: 820, containerHeight: 640,
                                                      hinge: hinge, divisions: [fold]))
            let limit = fold.maxX + 16
            let placed = JRailLayout.place(book(fold: fold))
            for step in 0...48 {
                let point = placed.path.point(at: Double(step) / 48)
                XCTAssertGreaterThanOrEqual(point.x, limit, "path at \(step) on fold \(fold.maxX)")
                XCTAssertGreaterThanOrEqual(point.y, DuoStationsLayout.statusColumnClearance)
            }
            for rect in targets(placed) {
                XCTAssertGreaterThanOrEqual(rect.minX, limit, "target \(rect) crosses fold \(fold.maxX)")
                XCTAssertGreaterThanOrEqual(rect.minY, DuoStationsLayout.statusColumnClearance)
            }
        }
    }

    // MARK: Edges

    func testAZeroOrTinySafeAreaKeepsTargetsOnScreen() {
        for bottom in [0.0, 1.0] {
            let frame = JRailLayout.Frame(width: 390, height: 844, safeTop: bottom, safeBottom: bottom,
                                          safeLeading: bottom, safeTrailing: bottom,
                                          foldMinX: nil, foldMaxX: nil, trailingStatusColumn: 0,
                                          cornerRadius: corner)
            let placed = JRailLayout.place(frame)
            assertTargetsInside(placed, floorY: bottom)
            XCTAssertLessThanOrEqual(placed.play.maxY, frame.height - bottom)
        }
    }

    func testProgressIsClampedAndTheRoundTripHolds() {
        let path = JRailLayout.place(phone).path
        XCTAssertEqual(path.point(at: -1).x, path.point(at: 0).x, accuracy: 0.001)
        XCTAssertEqual(path.point(at: -1).y, path.point(at: 0).y, accuracy: 0.001)
        XCTAssertEqual(path.point(at: 2).x, path.point(at: 1).x, accuracy: 0.001)
        XCTAssertEqual(path.point(at: 2).y, path.point(at: 1).y, accuracy: 0.001)
        XCTAssertEqual(path.point(at: .nan).x, path.startX, accuracy: 0.001)
        XCTAssertEqual(path.point(at: .infinity).y, path.bottomY, accuracy: 0.001)
        XCTAssertEqual(path.progress(near: path.point(at: 0)), 0, accuracy: 0.001)
        XCTAssertEqual(path.progress(near: path.point(at: 1)), 1, accuracy: 0.001)
        let joints = [
            path.horizontalLength / path.totalLength,
            (path.horizontalLength + path.arcLength) / path.totalLength,
        ]
        for progress in joints + stride(from: 0.0, through: 1.0, by: 0.05) {
            let recovered = path.progress(near: path.point(at: progress))
            XCTAssertEqual(recovered, progress, accuracy: 0.02, "round trip \(progress) → \(recovered)")
        }
    }

    // MARK: Helpers

    private func assertTargetsInside(_ placed: JRailLayout.Placement, floorY: Double,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let frame = placed.frame
        let ceiling = frame.height - max(0, frame.safeBottom)
        for rect in targets(placed) {
            XCTAssertGreaterThanOrEqual(rect.width, 44, "\(rect)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.height, 44, "\(rect)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "\(rect)", file: file, line: line)
            XCTAssertLessThanOrEqual(rect.maxX, frame.width, "\(rect)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.minY, floorY - 0.001, "\(rect) under the status icons",
                                        file: file, line: line)
            XCTAssertLessThanOrEqual(rect.maxY, ceiling + 0.001, "\(rect) in the home indicator",
                                     file: file, line: line)
        }
        let ordered = placed.column.ordered
        for index in 1..<ordered.count {
            XCTAssertFalse(ordered[index].intersects(ordered[index - 1]), file: file, line: line)
            XCTAssertGreaterThanOrEqual(ordered[index].separation(from: ordered[index - 1]), 8,
                                        file: file, line: line)
        }
        XCTAssertFalse(placed.title.intersects(placed.elapsed), "title overlaps elapsed", file: file, line: line)
        XCTAssertFalse(placed.station.intersects(placed.duration), "station overlaps duration", file: file, line: line)
    }

    /// The tall AX5 box must not shove the column. Those frames are what the shots draw.
    private func assertPlayAndSkipUnmovedByTheTextBox(_ placed: JRailLayout.Placement,
                                                      file: StaticString = #filePath, line: UInt = #line) {
        let plain = JRailLayout.place(placed.frame)
        XCTAssertEqual(placed.play, plain.play, file: file, line: line)
        XCTAssertEqual(placed.column, plain.column, file: file, line: line)
        XCTAssertEqual(placed.path, plain.path, file: file, line: line)
    }

    private func targets(_ placed: JRailLayout.Placement) -> [JRailLayout.Rect] {
        placed.column.ordered + [placed.thumb(at: 0), placed.thumb(at: 0.5), placed.thumb(at: 1)]
    }

    private func ipadSlice(width: Double, height: Double) -> JRailLayout.Frame {
        JRailLayout.Frame(width: width, height: height, safeTop: 24, safeBottom: 20,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }

    private func book(fold: FoldAwareness.Division) -> JRailLayout.Frame {
        JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 20,
                          safeLeading: 0, safeTrailing: 0, foldMinX: fold.minX, foldMaxX: fold.maxX,
                          trailingStatusColumn: 73, cornerRadius: corner, joinsStatusCluster: true)
    }

    private var phone: JRailLayout.Frame {
        JRailLayout.Frame(width: 390, height: 844, safeTop: 0, safeBottom: 34,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }

    private var closedDuo: JRailLayout.Frame {
        JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 21,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 84, cornerRadius: corner)
    }

    private var layoutSource: String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AeroDJCore/Studio/JRailLayout.swift")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}
