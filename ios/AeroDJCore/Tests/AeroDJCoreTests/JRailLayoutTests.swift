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

    func testProgressZeroIsTheLeftCapAndOneIsTheEndOfTheArc() {
        let placed = JRailLayout.place(phone)
        let path = placed.path
        let start = path.point(at: 0)
        let end = path.point(at: 1)
        XCTAssertEqual(start.x, path.startX, accuracy: 0.001)
        XCTAssertEqual(start.y, path.bottomY, accuracy: 0.001)
        XCTAssertEqual(end.x, path.rightX, accuracy: 0.001)
        XCTAssertEqual(end.y, path.junctionY, accuracy: 0.001)
        XCTAssertGreaterThan(end.y, path.topY, "progress 1 stays at the arc, not up the column")
        XCTAssertEqual(path.totalLength, path.horizontalLength + path.arcLength, accuracy: 0.001)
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
        XCTAssertGreaterThan(placed.path.point(at: 1).y, DuoStationsLayout.statusColumnClearance)
        XCTAssertGreaterThan(placed.path.rightX, 466 - 84, "the column is in the trailing status column")
        XCTAssertLessThan(placed.path.rightX, 466)
        for rect in placed.column.ordered {
            XCTAssertGreaterThanOrEqual(rect.minY, DuoStationsLayout.statusColumnClearance)
        }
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
        for rect in placed.column.ordered + [placed.title, placed.station,
                                              placed.thumb(at: 0), placed.thumb(at: 0.5), placed.thumb(at: 1)] {
            XCTAssertGreaterThanOrEqual(rect.minX, limit)
        }
        XCTAssertGreaterThan(placed.path.point(at: 1).y, DuoStationsLayout.statusColumnClearance)
        XCTAssertGreaterThan(placed.path.rightX, 820 - 73, "the column is in the open trailing column")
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
        for rect in placed.column.ordered + [placed.title, placed.station,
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

    func testAnAX5TitleStaysOffTheRailAndTheTimeLabels() {
        let ax5 = JRailLayout.TextReserve(titleLineHeight: 53, stationLineHeight: 38, titleLines: nil, stationLines: nil)
        let placed = JRailLayout.place(phone, text: ax5)
        let rail = JRailLayout.Rect(x: placed.path.rightX - JRailLayout.columnWidth / 2,
                                    y: placed.path.topY, width: JRailLayout.columnWidth,
                                    height: placed.path.bottomY - placed.path.topY)
        XCTAssertFalse(placed.title.intersects(rail), "title overlaps the column")
        XCTAssertFalse(placed.station.intersects(rail), "station overlaps the column")
        XCTAssertFalse(placed.title.intersects(placed.elapsed), "title overlaps the elapsed time")
        XCTAssertFalse(placed.station.intersects(placed.duration), "station overlaps the duration")
        XCTAssertFalse(placed.title.intersects(placed.play))
        XCTAssertGreaterThan(placed.art.height, 0)
        let tight = JRailLayout.place(closedDuo, text: ax5)
        XCTAssertLessThan(tight.art.height, JRailLayout.place(closedDuo).art.height,
                          "AX5 shrinks the art so the text still fits")
        assertTargets(placed)
    }

    /// AX5 does not lift the track, grow the thumb, or reorder the column.
    /// A drag that starts up the column still maps onto the bottom run and the arc.
    func testAX5KeepsTheThumbOnTheArcAndTheColumnOrderOnEveryDevice() {
        let ax5 = JRailLayout.TextReserve(titleLineHeight: 53, stationLineHeight: 38,
                                         titleLines: nil, stationLines: nil)
        let ax3 = JRailLayout.TextReserve(titleLineHeight: 34, stationLineHeight: 26,
                                         titleLines: 2, stationLines: 2)
        let devices: [(String, JRailLayout.Frame)] = [
            ("iPhone", JRailLayout.Frame(width: 402, height: 874, safeTop: 62, safeBottom: 34,
                                        safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                        trailingStatusColumn: 0, cornerRadius: corner)),
            ("closed Duo", JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 21,
                                            safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                            trailingStatusColumn: 84, cornerRadius: corner)),
            ("open Duo", JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 0,
                                          safeLeading: 0, safeTrailing: 0, foldMinX: 396, foldMaxX: 424,
                                          trailingStatusColumn: 0, cornerRadius: corner)),
        ]
        for (name, frame) in devices {
            let standard = JRailLayout.place(frame)
            let placed = JRailLayout.place(frame, text: ax5, contentTopInset: 64)
            let atAX3 = JRailLayout.place(frame, text: ax3, contentTopInset: 64)
            XCTAssertEqual(placed.path, standard.path, "\(name): AX5 moved the scrubber")
            XCTAssertEqual(placed.column, standard.column, "\(name): AX5 moved the column")
            XCTAssertEqual(atAX3.path, standard.path, "\(name): AX3 moved the scrubber")
            XCTAssertEqual(atAX3.column, standard.column, "\(name): AX3 moved the column")

            let path = placed.path
            let end = placed.thumb(at: 1)
            XCTAssertEqual(end.midY, path.junctionY, accuracy: 0.001, "\(name): thumb centre left the arc end")
            XCTAssertGreaterThanOrEqual(end.midY, path.junctionY - 0.001, "\(name)")
            for progress in [0.0, 0.5, 1.0, -0.25, 1.5] {
                let centre = path.point(at: progress)
                XCTAssertGreaterThanOrEqual(centre.y, path.junctionY - 0.001,
                                            "\(name): progress \(progress) is above the arc")
                XCTAssertGreaterThanOrEqual(placed.thumb(at: progress).midY, path.junctionY - 0.001, name)
            }

            let dragged = JRailLayout.Point(x: path.rightX, y: path.topY + 30)
            let mapped = path.progress(near: dragged)
            let onPath = path.point(at: mapped)
            XCTAssertGreaterThanOrEqual(onPath.y, path.junctionY - 0.001,
                                        "\(name): a drag up the column left the arc")
            XCTAssertGreaterThanOrEqual(placed.thumb(at: mapped).midY, path.junctionY - 0.001, name)
            XCTAssertLessThanOrEqual(onPath.y, path.bottomY + 0.001, name)

            assertColumnOrder(placed)
            let slots = [placed.column.shuffle, placed.column.repeatMode, placed.column.next,
                         placed.column.play, placed.column.previous]
            XCTAssertEqual(JRailLayout.columnOrder.map { placed.column.rect(for: $0).midY },
                           slots.map(\.midY), name)

            let rail = JRailLayout.Rect(x: path.rightX - JRailLayout.columnWidth / 2, y: path.topY,
                                       width: JRailLayout.columnWidth,
                                       height: max(0, path.junctionY - path.topY))
            for (label, rect) in [("title", placed.title), ("station", placed.station),
                                  ("art", placed.art), ("heart", placed.heart), ("more", placed.more),
                                  ("elapsed", placed.elapsed), ("duration", placed.duration)] {
                XCTAssertFalse(rect.intersects(rail), "\(name): \(label) spills into the column")
            }
            let hits = slots + [placed.heart, placed.more, placed.thumb(at: 0),
                                placed.thumb(at: 0.5), placed.thumb(at: 1)]
            for rect in hits {
                XCTAssertGreaterThanOrEqual(rect.width, 44, "\(name) \(rect)")
                XCTAssertGreaterThanOrEqual(rect.height, 44, "\(name) \(rect)")
            }
            for left in 0..<hits.count {
                for right in (left + 1)..<hits.count where hits[left].intersects(hits[right]) {
                    XCTFail("\(name): \(hits[left]) overlaps \(hits[right])")
                }
            }
            XCTAssertLessThanOrEqual(JRailLayout.glyphPointSize(scaled: 80, play: false),
                                    JRailLayout.controlSide - 16, name)
            XCTAssertLessThanOrEqual(JRailLayout.glyphPointSize(scaled: 80, play: true),
                                    JRailLayout.playDisc - 16, name)
        }
    }

    func testTheApprovedGeometryFallsOutOfTheColumnRule() {
        let iphone = JRailLayout.Frame(width: 402, height: 874, safeTop: 62, safeBottom: 0,
                                      safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                      trailingStatusColumn: 0, cornerRadius: corner)
        let placed = JRailLayout.place(iphone)
        XCTAssertEqual(placed.path.topY, 62, accuracy: 0.001)
        XCTAssertEqual(placed.path.bottomY, 874 - 32, accuracy: 0.001)
        XCTAssertEqual(placed.path.rightX, 370, accuracy: 0.001)
        XCTAssertEqual(placed.column.play.midX, 370, accuracy: 0.001)
        assertColumnOrder(placed)

        let duo = JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 0,
                                   safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                   trailingStatusColumn: 84, cornerRadius: corner)
        let closed = JRailLayout.place(duo)
        XCTAssertEqual(closed.path.topY, 124, accuracy: 0.001)
        XCTAssertEqual(closed.path.rightX, 434, accuracy: 0.001)
        XCTAssertEqual(closed.path.bottomY, 678 - 32, accuracy: 0.001)
        let centres = closed.column.ordered.map(\.midY)
        XCTAssertEqual(centres[0], 240, accuracy: 0.6)
        XCTAssertEqual(centres[1], 296, accuracy: 0.6)
        XCTAssertEqual(centres[2], 352, accuracy: 0.6)
        XCTAssertEqual(centres[3], 414, accuracy: 0.6)
        XCTAssertEqual(centres[4], 476, accuracy: 0.6)

        let book = JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 0,
                                    safeLeading: 0, safeTrailing: 0, foldMinX: 396, foldMaxX: 424,
                                    trailingStatusColumn: 0, cornerRadius: corner)
        let open = JRailLayout.place(book)
        // The band's leading edge (its centre line less half its stroke) is the Duo's 440 (-Nova).
        XCTAssertEqual(open.path.startX - JRailLayout.bandHalfWidth, 440, accuracy: 0.001)
        XCTAssertEqual(open.path.rightX, 788, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(open.path.startX, 424)
        XCTAssertGreaterThanOrEqual(open.column.play.minX, 424)
    }

    func testScrubberProgressStaysOnTheBottomRunAndTheArc() {
        let placed = JRailLayout.place(phone)
        let path = placed.path
        for progress in [0.0, 0.5, 1.0, -0.4, 1.8] {
            let point = path.point(at: progress)
            XCTAssertGreaterThanOrEqual(point.y, path.junctionY - 0.001, "progress \(progress) climbed the column")
            let thumb = placed.thumb(at: progress)
            XCTAssertGreaterThanOrEqual(thumb.midY, path.junctionY - 0.001)
        }
        XCTAssertEqual(path.point(at: 0).x, path.startX, accuracy: 0.001)
        XCTAssertEqual(path.point(at: 1).y, path.junctionY, accuracy: 0.001)
        XCTAssertEqual(path.progress(near: JRailLayout.Point(x: path.rightX, y: path.topY)), 1, accuracy: 0.02,
                       "a point up the column is the end of the arc, not a climb")
    }

    func testTheScrubberStepsFifteenSeconds() {
        XCTAssertEqual(JRailLayout.scrubStep, 15)
        XCTAssertEqual(JRailLayout.position(afterAdjusting: 30, duration: 200, direction: 1), 45)
        XCTAssertEqual(JRailLayout.position(afterAdjusting: 10, duration: 200, direction: -1), 0)
        XCTAssertEqual(JRailLayout.position(afterAdjusting: 190, duration: 200, direction: 1), 200)
        XCTAssertEqual(JRailLayout.glyphPointSize(scaled: 80, play: false), 28)
        XCTAssertEqual(JRailLayout.glyphPointSize(scaled: 12, play: true), 12)
    }

    func testShuffleRepeatAndPreviousAreUnavailable() throws {
        XCTAssertFalse(JRailLayout.isEnabled(JRailLayout.Control.shuffle))
        XCTAssertFalse(JRailLayout.isEnabled(JRailLayout.Control.repeatMode))
        // Previous is not gated. It is off only when the queue decision is a blocked seek.
        XCTAssertTrue(JRailLayout.isEnabled(JRailLayout.Control.previous))
        XCTAssertTrue(JRailLayout.isEnabled(.previous, previous: .restartCurrent))
        XCTAssertTrue(JRailLayout.isEnabled(.previous, previous: .play(index: 0)))
        XCTAssertFalse(JRailLayout.isEnabled(.previous, previous: .blocked))
        XCTAssertFalse(JRailLayout.ColumnSlot.shuffle.control.isEnabled)
        XCTAssertFalse(JRailLayout.ColumnSlot.repeatMode.control.isEnabled)
        XCTAssertTrue(JRailLayout.ColumnSlot.previous.control.isEnabled)
        for control in [JRailLayout.Control.next, .play, .heart, .more, .scrubber] {
            XCTAssertTrue(control.isEnabled, "\(control) stays enabled")
        }
        XCTAssertEqual(JRailLayout.Control.unavailableValue, "Unavailable")
        let placed = JRailLayout.place(closedDuo)
        let again = JRailLayout.place(closedDuo)
        XCTAssertEqual(placed.column, again.column, "availability does not move the column")
        for rect in [placed.column.shuffle, placed.column.repeatMode, placed.column.previous] {
            XCTAssertEqual(rect.width, 44, accuracy: 0.001)
            XCTAssertEqual(rect.height, 44, accuracy: 0.001)
        }
        let source = try String(contentsOf: viewSource, encoding: .utf8)
        XCTAssertFalse(source.contains("shuffleOn"))
        XCTAssertFalse(source.contains("repeatMode ="))
        XCTAssertTrue(source.contains(".disabled(true)"))
        XCTAssertTrue(source.contains("unavailableValue"))
    }

    /// HIG (-Nova): a rail control with nothing behind it is dimmed and reads Unavailable, or is not drawn.
    func testHeartFallbackIsUnavailableAndMoreFallbackIsNotDrawn() throws {
        let source = try String(contentsOf: foldedSource, encoding: .utf8)
        let heart = try XCTUnwrap(source.range(of: "private func jRailHeart"))
        let more = try XCTUnwrap(source.range(of: "private func jRailMore"))
        let heartBody = String(source[heart.lowerBound..<more.lowerBound])
        XCTAssertTrue(heartBody.contains(".disabled(true)"), "the fallback heart is not tappable")
        XCTAssertTrue(heartBody.contains("unavailableValue"), "the fallback heart reads Unavailable")
        let after = source[more.upperBound...]
        let end = after.range(of: "private var jRailTitle") ?? after.range(of: "private")!
        let moreBody = String(after[after.startIndex..<end.lowerBound])
        XCTAssertFalse(moreBody.contains("\"ellipsis\""), "no dead More glyph when there is no menu")
    }

    func testTheColumnOrderIsShuffleRepeatNextPlayPrevious() {
        let placed = JRailLayout.place(closedDuo)
        XCTAssertEqual(JRailLayout.columnOrder, [.shuffle, .repeatMode, .next, .play, .previous])
        assertColumnOrder(placed)
        XCTAssertEqual(placed.play.width, JRailLayout.playDisc, accuracy: 0.001)
        XCTAssertEqual(placed.column.shuffle.width, 44, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(placed.heart.width, 44)
        XCTAssertGreaterThanOrEqual(placed.more.width, 44)
        let durationEnd = placed.duration.maxX
        XCTAssertLessThanOrEqual(durationEnd, placed.path.cornerCenterX - JRailLayout.durationLead + 0.001)
    }

    func testTheLayoutSourceNamesNoDevice() throws {
        let source = try String(contentsOf: layoutSource, encoding: .utf8)
        XCTAssertFalse(source.contains("UIDevice"))
        XCTAssertFalse(source.contains("utsname"))
        XCTAssertFalse(source.contains("hw.machine"))
        XCTAssertTrue(source.contains("displayCornerRadius"))
        XCTAssertTrue(source.contains("usesRail(horizontal:"))
    }

    private func assertColumnOrder(_ placed: JRailLayout.Placement, file: StaticString = #filePath, line: UInt = #line) {
        let centres = placed.column.ordered.map(\.midY)
        for index in 1..<centres.count {
            XCTAssertGreaterThan(centres[index], centres[index - 1], "column order \(index)", file: file, line: line)
        }
        XCTAssertLessThan(placed.column.next.midY, placed.column.previous.midY, file: file, line: line)
    }

    private func assertTargets(_ placed: JRailLayout.Placement, file: StaticString = #filePath, line: UInt = #line) {
        for rect in placed.column.ordered + [placed.heart, placed.more, placed.thumb(at: 0.25)] {
            XCTAssertGreaterThanOrEqual(rect.width, 44, "\(rect)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.height, 44, "\(rect)", file: file, line: line)
        }
        let ordered = placed.column.ordered
        for index in 1..<ordered.count {
            XCTAssertFalse(ordered[index].intersects(ordered[index - 1]), file: file, line: line)
            XCTAssertGreaterThanOrEqual(ordered[index].separation(from: ordered[index - 1]), 8,
                                        file: file, line: line)
        }
        XCTAssertFalse(placed.title.intersects(placed.play), "title overlaps Pause", file: file, line: line)
        XCTAssertFalse(placed.station.intersects(placed.play), "station overlaps Pause", file: file, line: line)
        XCTAssertLessThanOrEqual(placed.play.maxY, placed.frame.height - placed.frame.safeBottom,
                                 "Pause meets the home indicator", file: file, line: line)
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

    private var foldedSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/FoldedPlayer.swift")
    }

    private var viewSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/JRailView.swift")
    }
}
