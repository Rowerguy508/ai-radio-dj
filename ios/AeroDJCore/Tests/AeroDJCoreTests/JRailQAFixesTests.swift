import XCTest
@testable import AeroDJCore

/// #784 follow-up 6 (-Nova): the ecc3cd82 QA findings, as numbers. The open book's time labels get
/// their measured box (AX3 "1:12" was cut to "1:…" in 52 x 16), the AX status capsule grows to its text,
/// and the open book's heart has a lane beside the art. Folds and sizes come from the frame only.
final class JRailQAFixesTests: XCTestCase {
    private func book(_ minX: Double = 396, _ maxX: Double = 424, width: Double = 820,
                      height: Double = 640) -> JRailLayout.Frame {
        JRailLayout.Frame(width: width, height: height, safeTop: 0, safeBottom: 0, safeLeading: 0,
                          safeTrailing: 0, foldMinX: minX, foldMaxX: maxX, trailingStatusColumn: 0,
                          cornerRadius: JRailLayout.displayCornerRadius)
    }

    // MARK: time labels

    /// A measured label box is honoured and the rows above it clear it, at every AX size's metrics.
    func testTheOpenBooksTimeLabelsKeepTheirMeasuredBox() {
        // (width, height) of "88:88" in the caption font at AX1 ... AX5, rounded up as the app does.
        let metrics: [(Double, Double)] = [(52, 16), (58, 21), (64, 23), (72, 26), (84, 30), (96, 34)]
        for (width, height) in metrics {
            let reserve = JRailLayout.TextReserve(titleLineHeight: 30, stationLineHeight: 22, titleLines: 2,
                                                  stationLines: 2, statusHeight: 90,
                                                  timeWidth: width, timeHeight: height)
            for fold in [(396.0, 424.0), (352.0, 416.0)] {
                let placed = JRailLayout.place(book(fold.0, fold.1), text: reserve, contentTopInset: 56)
                let tag = "\(width)x\(height) fold \(fold)"
                XCTAssertEqual(placed.elapsed.height, height, accuracy: 0.001, tag)
                XCTAssertEqual(placed.duration.height, height, accuracy: 0.001, tag)
                XCTAssertEqual(placed.elapsed.width, width, accuracy: 0.001, "elapsed is the measured width: \(tag)")
                XCTAssertGreaterThanOrEqual(placed.duration.width, width - 0.001, "duration keeps it too: \(tag)")
                XCTAssertFalse(placed.elapsed.intersects(placed.duration), tag)
                XCTAssertGreaterThanOrEqual(placed.elapsed.minX, fold.1 + JRailLayout.foldClearance - 0.001, tag)
                for row in [placed.title, placed.station, placed.status, placed.more] {
                    XCTAssertLessThanOrEqual(row.maxY, placed.elapsed.minY - JRailLayout.controlClearance + 0.001,
                                             "\(row) meets the time labels: \(tag)")
                }
            }
        }
    }

    /// The label box ends no lower than the band's centre line less the thumb's top: the same
    /// relation the closed J has, so the digits' height is the box's, not a fixed 16.
    func testTheTimeLabelsSitAboveTheScrubberAtEveryMeasuredHeight() {
        for height in [16.0, 23.0, 34.0] {
            let reserve = JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15, titleLines: 1,
                                                  stationLines: 1, timeWidth: 60, timeHeight: height)
            let placed = JRailLayout.place(book(), text: reserve, contentTopInset: 56)
            XCTAssertLessThanOrEqual(placed.elapsed.maxY, placed.path.bottomY - JRailLayout.controlSide / 2,
                                     "the label ends above the thumb row at \(height)")
        }
    }

    func testTheOpenBookUsesTheClosedJsMeasuredReserve() throws {
        let source = try String(contentsOf: Self.appFile("FoldedPlayer.swift"), encoding: .utf8)
        let open = try XCTUnwrap(Self.body(of: "private func openBookJRail", in: source))
        XCTAssertTrue(open.contains("jRailTextReserve(tier: tier)"),
                      "the open book reserves measured title, station and time boxes, as the closed J does")
        XCTAssertFalse(open.contains("JRailLayout.TextReserve("), "no hand-built reserve with default 52 x 16 times")
    }

    // MARK: status capsule

    func testTheStatusRowGrowsWithItsLinesAndPadding() {
        // Unchanged without padding (standard sizes).
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 1, lineHeight: 20, minHeight: 32), 32)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 3, lineHeight: 40, minHeight: 32, pillHeight: 28), 120 + 8 + 28)
        // With the AX capsule's padding every line is kept and the padding comes on top.
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 3, lineHeight: 40, minHeight: 32, pillHeight: 28,
                                                   verticalPadding: 12), 120 + 12 + 8 + 28)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 1, lineHeight: 34, minHeight: 32,
                                                   verticalPadding: 12), 46)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 0, lineHeight: 34, minHeight: 32, verticalPadding: 12), 0)
    }

    /// The line limit the view draws is exactly what the row was sized for, so text that fits the
    /// reserve is never cut, and text that does not is shortened with an ellipsis in the same box.
    func testTheLineLimitRoundTripsTheReservedRow() {
        let pad = JRailLayout.statusCapsulePadding * 2
        for lineHeight in [28.0, 34.0, 41.0, 48.0] {
            for lines in 1...6 {
                for pill in [0.0, 28.0] {
                    let row = JRailLayout.statusRowHeight(lines: lines, lineHeight: lineHeight, minHeight: 32,
                                                          pillHeight: pill, verticalPadding: pad)
                    let limit = JRailLayout.statusLineLimit(rowHeight: row, lineHeight: lineHeight,
                                                            verticalPadding: pad, pillHeight: pill)
                    XCTAssertEqual(limit, lines, "lh \(lineHeight) lines \(lines) pill \(pill)")
                    XCTAssertLessThanOrEqual(Double(limit) * lineHeight + pad + (pill > 0 ? pill + 8 : 0),
                                             row + 0.001, "the capsule never outgrows its row")
                }
            }
        }
        XCTAssertEqual(JRailLayout.statusLineLimit(rowHeight: 10, lineHeight: 40, verticalPadding: 12), 1,
                       "a row with no room still draws one legible line")
        XCTAssertEqual(JRailLayout.statusLineLimit(rowHeight: .nan, lineHeight: 40, verticalPadding: 12), 1)
    }

    /// The capsule's 32 pt floor still holds, and its AX corner radius is the 32 pt capsule's own.
    func testTheAXCapsuleKeepsTheFloorAndTheRadius() {
        XCTAssertEqual(JRailLayout.statusCapsuleRadius * 2, 32)
        XCTAssertGreaterThanOrEqual(JRailLayout.controlSide, 44)
        let reserve = JRailLayout.TextReserve(titleLineHeight: 30, stationLineHeight: 22, titleLines: 1,
                                              stationLines: 1, statusHeight: 140, timeWidth: 64, timeHeight: 23)
        let closed = JRailLayout.Frame(width: 390, height: 844, safeTop: 59, safeBottom: 34, safeLeading: 0,
                                       safeTrailing: 0, foldMinX: nil, foldMaxX: nil, trailingStatusColumn: 64,
                                       cornerRadius: JRailLayout.displayCornerRadius)
        let placed = JRailLayout.place(closed, text: reserve, contentTopInset: 64)
        XCTAssertEqual(placed.status.height, 140, accuracy: 0.001, "the full multi-line row is reserved")
        for other in [placed.title, placed.station, placed.heart, placed.more, placed.elapsed, placed.duration] {
            XCTAssertFalse(placed.status.intersects(other), "status meets \(other)")
        }
    }

    // MARK: heart beside the art

    func testTheBookArtLeavesALaneForTheHeart() {
        let lane = JRailLayout.bookHeartLane
        XCTAssertEqual(lane, JRailLayout.controlSide + JRailLayout.controlClearance)
        XCTAssertGreaterThanOrEqual(JRailLayout.controlSide, 44)
        // 820 x 640 with the page 396 wide: the art gives up the lane (364 -> 312).
        let art = JRailLayout.bookArtSide(leftWidth: 396, containerHeight: 640, minSide: 140, maxSide: 420)
        XCTAssertEqual(art, 396 - 32 - lane)
        XCTAssertEqual(RailDLayout.spreadArtSide(leftWidth: 396, containerHeight: 640, minSide: 140, maxSide: 420), 364)
        for page in [352.0, 396.0, 480.0, 640.0] {
            for height in [480.0, 640.0, 820.0] {
                let side = JRailLayout.bookArtSide(leftWidth: page, containerHeight: height,
                                                   minSide: 140, maxSide: 420)
                let tag = "page \(page) height \(height)"
                XCTAssertLessThanOrEqual(side, RailDLayout.spreadArtSide(leftWidth: page, containerHeight: height,
                                                                         minSide: 140, maxSide: 420), tag)
                // Art, gap and the 44 pt heart fit the page inside its 16 pt gutters.
                XCTAssertLessThanOrEqual(side + lane + RailDLayout.spreadArtHorizontalInset * 2, page + 0.001, tag)
                XCTAssertLessThanOrEqual(side, 420, tag)
            }
        }
        // Where the page is too narrow for the minimum, the lane still wins: the heart never overlaps.
        let narrow = JRailLayout.bookArtSide(leftWidth: 200, containerHeight: 640, minSide: 140, maxSide: 420)
        XCTAssertLessThanOrEqual(narrow + lane + 32, 200 + 0.001)
        XCTAssertGreaterThanOrEqual(JRailLayout.bookArtSide(leftWidth: .nan, containerHeight: .nan,
                                                            minSide: 140, maxSide: 420), 0)
    }

    /// The right page keeps the heart's row slot, so ⋯ stays where it was (Orion, Dec 10 2026).
    func testMoreStaysWhereItWasOnTheRightPage() {
        let reserve = JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15, titleLines: 1,
                                              stationLines: 1, statusHeight: 32)
        let placed = JRailLayout.place(book(), text: reserve, contentTopInset: 56)
        XCTAssertEqual(placed.more.minX, placed.heart.minX + JRailLayout.controlSide + JRailLayout.controlClearance,
                       accuracy: 0.001)
        XCTAssertEqual(placed.more.minY, placed.heart.minY, accuracy: 0.001)
        XCTAssertEqual(placed.more.width, 44)
    }

    func testTheOpenBookDrawsTheHeartBesideTheArtAndKeepsItsIdentity() throws {
        let source = try String(contentsOf: Self.appFile("FoldedPlayer.swift"), encoding: .utf8)
        let open = try XCTUnwrap(Self.body(of: "private func openBookJRail", in: source))
        XCTAssertTrue(open.contains("heartBesideArt: true"), "the leading page's art has the heart beside it")
        XCTAssertTrue(open.contains("if heroTrack == nil"), "the right page's heart is only the no-song placeholder")
        let art = try XCTUnwrap(Self.body(of: "private func spreadArtColumn", in: source))
        XCTAssertTrue(art.contains("HStack(alignment: .bottom") && art.contains("jRailHeartControl()"),
                      "bottom-aligned with the art, in a lane beside it")
        let heart = try XCTUnwrap(Self.body(of: "private func jRailHeartControl", in: source))
        XCTAssertTrue(heart.contains("jrail.heart") && heart.contains("readsAsFavourite: true"),
                      "the id and the \"Favourite, current: …\" label are kept")
        XCTAssertEqual(source.components(separatedBy: "\"jrail.heart\"").count - 1, 2,
                       "one id for the rated heart, one for the placeholder; no third copy")
    }

    // MARK: probe scroller

    /// jrail-19 (-Nova): the iPad run 48693934921 attempt 2 showed `Text` rows with clear ink report a
    /// zero frame ({0, 0, 0, 0}), so `continuity.row.4` was never hittable. The rows are now clear boxes that
    /// are accessibility elements (a real frame, nothing drawn). This replaces the earlier clear-ink check.
    func testTheProbeScrollerDrawsNothingAndKeepsItsRows() throws {
        let source = try String(contentsOf: Self.appFile("FoldedPlayer.swift"), encoding: .utf8)
        let scroller = try XCTUnwrap(Self.body(of: "private func jRailContinuityScroller", in: source))
        XCTAssertTrue(scroller.contains("jRailContinuityRows") && scroller.contains("ContinuityScrollerID(enabled: true)"),
                      "the rows and the scroller id stay, so continuity.row.4 is found and swiped")
        XCTAssertFalse(scroller.contains(".hidden()") || scroller.contains("accessibilityHidden")
                       || scroller.contains(".opacity(0)") || scroller.contains("allowsHitTesting(false)"),
                       "hidden or untouchable rows would hide row 4 from the test")
        XCTAssertFalse(scroller.contains("foregroundStyle"), "clear ink gave the rows a zero frame")
        let start = try XCTUnwrap(source.range(of: "private var jRailContinuityRows"))
        let end = try XCTUnwrap(source.range(of: "private var continuityRows"))
        let jRows = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(jRows.contains("Color.clear") && jRows.contains("minHeight: 160"),
                      "an undrawn box of the same 160 pt height")
        XCTAssertTrue(jRows.contains("accessibilityElement(children: .ignore)")
                      && jRows.contains("accessibilityLabel(\"Continuity row \\(index)\")")
                      && jRows.contains("playerScrollAnchor(DisplayContinuity.rowAnchor(index))")
                      && jRows.contains("accessibilityIdentifier(DisplayContinuity.rowAnchor(index))"),
                      "the same label, scroll anchor and identifier as the shared rows, as a real element")
        XCTAssertTrue(jRows.contains("contentShape(Rectangle())"), "a hit area for the row")
        let rows = try XCTUnwrap(Self.body(of: "private var continuityRows", in: source))
        XCTAssertFalse(rows.contains("foregroundStyle"), "every other layout's rows draw as before")
    }

    private static func appFile(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/\(name)")
    }

    private static func body(of signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature) else { return nil }
        let rest = source[start.lowerBound...]
        guard let next = rest.dropFirst(signature.count).range(of: "\n    private func ") else { return String(rest) }
        return String(rest[..<next.lowerBound])
    }
}
