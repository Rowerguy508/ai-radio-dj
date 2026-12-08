import XCTest
@testable import AeroDJCore

/// The J rail's arc length, the closed Duo's status clearance, the open book's
/// fold, the 44 pt targets and the size-class gate. UI-free. -Nova
final class JRailLayoutTests: XCTestCase {
    private let corner = JRailLayout.displayCornerRadius

    func testTheCurveUsesTheDocumentedDisplayCorner() {
        XCTAssertEqual(JRailLayout.displayCornerRadius, 55)
        XCTAssertGreaterThanOrEqual(JRailLayout.foldClearance, 16)
        XCTAssertEqual(JRailLayout.foldClearance, DuoStationsLayout.foldGutter)
        XCTAssertEqual(JRailLayout.statusClearance, DuoStationsLayout.statusColumnClearance)
        XCTAssertEqual(JRailLayout.controlSide, 44)
        XCTAssertEqual(JRailLayout.controlClearance, 8)
    }

    func testProgressZeroIsTheBottomStartAndOneIsTheTopEnd() {
        let placed = JRailLayout.place(phone)
        let path = placed.path
        let start = path.point(at: 0)
        let end = path.point(at: 1)
        XCTAssertEqual(start.x, path.startX, accuracy: 0.001)
        XCTAssertEqual(start.y, path.bottomY, accuracy: 0.001)
        XCTAssertEqual(end.x, path.rightX, accuracy: 0.001)
        XCTAssertEqual(end.y, path.topY, accuracy: 0.001)
        XCTAssertLessThan(end.y, start.y, "the top end is above the bottom start")
        XCTAssertGreaterThan(path.totalLength, path.horizontalLength + path.verticalLength)
    }

    func testArcLengthProgressIsMonotonic() {
        let path = JRailLayout.place(phone).path
        var previousX = -Double.greatestFiniteMagnitude
        var previousY = Double.greatestFiniteMagnitude
        var previousProgress = -1.0
        for step in 0...40 {
            let progress = Double(step) / 40
            let point = path.point(at: progress)
            XCTAssertGreaterThanOrEqual(point.x, previousX - 0.001, "x moves only rightward at \(progress)")
            XCTAssertLessThanOrEqual(point.y, previousY + 0.001, "y moves only upward at \(progress)")
            let recovered = path.progress(near: point)
            XCTAssertEqual(recovered, progress, accuracy: 0.02, "progress \(progress) came back as \(recovered)")
            XCTAssertGreaterThan(recovered, previousProgress)
            previousX = point.x
            previousY = point.y
            previousProgress = recovered
        }
        // Half the length is not required to be the middle of the curve.
        let halfway = path.point(at: 0.5)
        let curveStart = path.horizontalLength / path.totalLength
        let curveEnd = (path.horizontalLength + path.arcLength) / path.totalLength
        XCTAssertTrue(halfway.x.isFinite)
        XCTAssertTrue(curveStart < curveEnd)
    }

    func testTheClosedDuoRailEndsAtTheStatusClearance() {
        let placed = JRailLayout.place(closedDuo)
        XCTAssertEqual(placed.path.topY, DuoStationsLayout.statusColumnClearance, accuracy: 0.001)
        XCTAssertEqual(placed.path.point(at: 1).y, DuoStationsLayout.statusColumnClearance, accuracy: 0.001)
        XCTAssertGreaterThan(placed.path.rightX, 466 - 84, "the vertical run is in the trailing status column")
        XCTAssertLessThan(placed.path.rightX, 466)
        assertTargets(placed)
    }

    func testAReportedFoldPutsTheJOnTheRightSegment() {
        let hinge = FoldAwareness.HingeSample(status: .partiallyOpen, angleDegrees: 150)
        let fold = FoldAwareness.Division(minX: 396, minY: 0, width: 28, height: 640, isActive: true)
        XCTAssertTrue(JRailLayout.usesOpenBookRail(containerWidth: 820, containerHeight: 640,
                                                  hinge: hinge, divisions: [fold]))
        let reported = JRailLayout.bookFold(containerWidth: 820, containerHeight: 640,
                                            hinge: hinge, divisions: [fold])
        XCTAssertEqual(reported?.minX, 396)
        XCTAssertEqual(reported?.maxX, 424)
        let placed = JRailLayout.place(openBookWithStatusColumn)
        let limit = 424.0 + 16
        for step in 0...40 {
            let point = placed.path.point(at: Double(step) / 40)
            XCTAssertGreaterThanOrEqual(point.x, limit, "the path crosses the hinge at \(step)")
        }
        for rect in [placed.play, placed.skip, placed.title, placed.station,
                     placed.thumb(at: 0), placed.thumb(at: 0.5), placed.thumb(at: 1)] {
            XCTAssertGreaterThanOrEqual(rect.minX, limit)
        }
        XCTAssertEqual(placed.path.point(at: 1).y, DuoStationsLayout.statusColumnClearance, accuracy: 0.001)
        XCTAssertGreaterThan(placed.path.rightX, 820 - 73, "the vertical run is in the open trailing column")
        XCTAssertLessThan(placed.path.rightX, 820)
        assertTargets(placed)
    }

    func testRegularWidthWithoutAFoldKeepsTheCurrentPlayer() {
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .regular, vertical: .regular))
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .regular, vertical: .compact))
        XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: 820, containerHeight: 640,
                                                   hinge: nil, divisions: []))
        let flat = FoldAwareness.HingeSample(status: .fullyOpen, angleDegrees: 180)
        XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: 820, containerHeight: 640,
                                                   hinge: flat, divisions: []),
                       "a fully open hinge with no division is not a book fold")
        let phoneFold = FoldAwareness.Division(minX: 400, minY: 0, width: 28, height: 390, isActive: true)
        let phoneHinge = FoldAwareness.HingeSample(status: .partiallyOpen, angleDegrees: 120)
        XCTAssertFalse(JRailLayout.usesOpenBookRail(containerWidth: 844, containerHeight: 390,
                                                   hinge: phoneHinge, divisions: [phoneFold]),
                       "landscape iPhone is not the wide Duo placement")
    }

    func testOpenBookTargetsAreFortyFourAndDoNotOverlap() {
        assertTargets(JRailLayout.place(openBookWithStatusColumn))
        assertTargets(JRailLayout.place(openBook))
    }

    func testTheOpenBookStaysOffTheFold() {
        let placed = JRailLayout.place(openBook)
        let foldMax = 424.0
        let limit = foldMax + 16
        for step in 0...40 {
            let point = placed.path.point(at: Double(step) / 40)
            XCTAssertGreaterThanOrEqual(point.x, limit, "the path crosses the hinge at \(step)")
        }
        for rect in [placed.play, placed.skip, placed.title, placed.station,
                     placed.thumb(at: 0), placed.thumb(at: 0.5), placed.thumb(at: 1)] {
            XCTAssertGreaterThanOrEqual(rect.minX, limit, "a target crosses the hinge: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 820)
        }
        XCTAssertGreaterThanOrEqual(placed.path.startX, limit)
        assertTargets(placed)
    }

    func testTargetsAreFortyFourPointsAndDoNotOverlap() {
        for frame in [phone, closedDuo, openBook, compactPortrait] {
            assertTargets(JRailLayout.place(frame))
        }
    }

    func testRegularWidthAndCompactHeightKeepTheCurrentPlayer() {
        XCTAssertTrue(JRailLayout.usesRail(horizontal: .compact, vertical: .regular))
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .regular, vertical: .regular), "iPad and any regular window")
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .regular, vertical: .compact))
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .compact, vertical: .compact), "landscape iPhone")
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .unspecified, vertical: .regular))
        XCTAssertFalse(JRailLayout.usesRail(horizontal: .compact, vertical: .unspecified))
    }

    func testTitleLineLimitsFollowTheAccessibilityTier() {
        XCTAssertEqual(JRailLayout.titleLineLimit(.standard), 1)
        XCTAssertEqual(JRailLayout.titleLineLimit(.ax3), 2)
        XCTAssertNil(JRailLayout.titleLineLimit(.ax5))
        XCTAssertEqual(JRailLayout.stationLineLimit(.ax3), 2)
        XCTAssertNil(JRailLayout.stationLineLimit(.ax5))
    }

    func testTruncationBreaksOnWordBoundaries() {
        let measure: (String) -> Double = { Double($0.count) * 10 }
        XCTAssertEqual(JRailLayout.truncate("Morning Light", limit: 200, measure: measure), "Morning Light")
        XCTAssertEqual(JRailLayout.truncate("Morning Light", limit: 80, measure: measure), "Morning…")
        XCTAssertEqual(JRailLayout.truncate("The Calm Collective", limit: 100, measure: measure), "The Calm…")
        let tight = JRailLayout.truncate("Morning", limit: 20, measure: measure)
        XCTAssertFalse(tight.contains("…") && tight != "Morning" && !tight.hasSuffix("…"))
        XCTAssertEqual(tight, "Morning", "a word that does not fit is kept whole")
        XCTAssertEqual(JRailLayout.words(in: "  Late\tNight  "), ["Late", "Night"])
    }

    func testAnAX5ReserveGrowsTheTitleUpFromTheBottomRun() {
        let ax5 = JRailLayout.TextReserve(titleLineHeight: 40, stationLineHeight: 28, titleLines: nil, stationLines: nil)
        let placed = JRailLayout.place(phone, text: ax5)
        XCTAssertGreaterThan(placed.title.height, 44)
        XCTAssertLessThan(placed.title.minY, placed.play.minY)
        XCTAssertGreaterThanOrEqual(placed.play.height, 44)
        assertTargets(placed)
    }

    func testTheLayoutSourceNamesNoDevice() throws {
        let source = try String(contentsOf: layoutSource, encoding: .utf8)
        XCTAssertFalse(source.contains("UIDevice"))
        XCTAssertFalse(source.contains("utsname"))
        XCTAssertFalse(source.contains("hw.machine"))
        XCTAssertTrue(source.contains("displayCornerRadius"))
        XCTAssertTrue(source.contains("usesRail(horizontal:"))
    }

    private func assertTargets(_ placed: JRailLayout.Placement, file: StaticString = #filePath, line: UInt = #line) {
        for rect in [placed.play, placed.skip, placed.thumb(at: 0.25)] {
            XCTAssertGreaterThanOrEqual(rect.width, 44, "\(rect)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.height, 44, "\(rect)", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(placed.skip.separation(from: placed.play), 8, file: file, line: line)
        XCTAssertFalse(placed.play.intersects(placed.skip), file: file, line: line)
        XCTAssertFalse(placed.title.intersects(placed.play), "title overlaps Pause", file: file, line: line)
        XCTAssertFalse(placed.station.intersects(placed.play), "station overlaps Pause", file: file, line: line)
        XCTAssertFalse(placed.title.intersects(placed.station), file: file, line: line)
        XCTAssertLessThanOrEqual(placed.play.maxY, placed.frame.height - placed.frame.safeBottom,
                                 "Pause meets the home indicator", file: file, line: line)
        XCTAssertLessThanOrEqual(placed.skip.maxY, placed.frame.height - placed.frame.safeBottom,
                                 "Skip meets the home indicator", file: file, line: line)
    }

    /// iPhone portrait, home indicator in the bottom safe area, no fold, no status column.
    private var phone: JRailLayout.Frame {
        JRailLayout.Frame(width: 390, height: 844, safeTop: 0, safeBottom: 34,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }

    /// Closed Duo: 466 × 678 with an 84 pt trailing status column.
    private var closedDuo: JRailLayout.Frame {
        JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 21,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 84, cornerRadius: corner)
    }

    /// Open book with the trailing status column (`RailDCapture.openStatusColumn`, 73 pt).
    private var openBookWithStatusColumn: JRailLayout.Frame {
        JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 20,
                          safeLeading: 0, safeTrailing: 0, foldMinX: 396, foldMaxX: 424,
                          trailingStatusColumn: 73, cornerRadius: corner,
                          joinsStatusCluster: true)
    }

    /// Open Duo book: 820 × 640, fold x = 396…424.
    private var openBook: JRailLayout.Frame {
        JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 20,
                          safeLeading: 0, safeTrailing: 0, foldMinX: 396, foldMaxX: 424,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }

    private var compactPortrait: JRailLayout.Frame {
        JRailLayout.Frame(width: 320, height: 568, safeTop: 20, safeBottom: 0,
                          safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }

    private var layoutSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AeroDJCore/Studio/JRailLayout.swift")
    }
}
