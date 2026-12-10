import XCTest
@testable import AeroDJCore

/// #784 follow-up (-Nova): the J's DJ status row, and the closed states the J body
/// must keep (empty, starting, on air, errors, the capture's tag switch). UI-free.
final class JRailStatusAndStatesTests: XCTestCase {
    private let corner = JRailLayout.displayCornerRadius

    /// The DJ line and ON AIR sit in their own row under the station: leading of the
    /// column, above the heart row and the time labels.
    func testTheStatusRowSitsUnderTheStationAndLeadingOfTheColumn() {
        for frame in [phone, closedDuo] {
            for reserve in [status(32), statusAX5] {
                let placed = JRailLayout.place(frame, text: reserve)
                let row = placed.status
                XCTAssertEqual(row.height, reserve.statusHeight, accuracy: 0.001, "\(frame.width)")
                XCTAssertGreaterThanOrEqual(row.minY, placed.station.maxY, "status under the station")
                XCTAssertGreaterThanOrEqual(placed.heart.minY, row.maxY, "heart row under the status")
                XCTAssertGreaterThanOrEqual(placed.more.minY, row.maxY, "More under the status")
                XCTAssertEqual(row.minX, placed.title.minX, accuracy: 0.001, "status is leading-aligned")
                XCTAssertLessThanOrEqual(row.maxX, placed.play.minX, "status stays leading of the column")
                XCTAssertLessThanOrEqual(row.maxX, placed.column.shuffle.minX)
                XCTAssertFalse(row.intersects(placed.elapsed), "status meets the elapsed time")
                XCTAssertFalse(row.intersects(placed.duration), "status meets the duration")
                XCTAssertFalse(placed.heart.intersects(placed.elapsed), "heart meets the elapsed time")
                XCTAssertGreaterThan(placed.art.height, 0, "the art keeps a side")
            }
        }
    }

    /// No status reserve (the open book, which draws its DJ line on the right page)
    /// places exactly what it placed before.
    func testNoStatusReserveKeepsThePlacement() {
        let plain = JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15,
                                            titleLines: 1, stationLines: 1)
        XCTAssertEqual(plain.statusHeight, 0)
        XCTAssertEqual(plain, .standard)
        let placed = JRailLayout.place(phone)
        XCTAssertEqual(placed.status.height, 0)
        XCTAssertEqual(placed.heart.minY, placed.station.maxY + JRailLayout.controlClearance, accuracy: 0.001)
    }

    /// The compact J body keeps the closed player's states and status (`foldedOuterBody`).
    func testTheJBodyKeepsTheClosedStatesAndStatus() throws {
        let body = try jRailBodySource()
        XCTAssertTrue(body.contains("captureHidesTestStationTag"), "the AX captures hide the TEST STATION tag")
        XCTAssertTrue(body.contains("NowPlayingPlaceholder"), "empty shows Nothing playing")
        XCTAssertTrue(body.contains("FoldedStartCard"), "Starting <name>… keeps its card")
        XCTAssertTrue(body.contains("SearchAppleMusicButton"), "empty keeps the explicit search button")
        XCTAssertTrue(body.contains("FoldedOuterStatusPill"), "on air draws the ON AIR pill")
        XCTAssertTrue(body.contains("PlaybackErrorBanner"), "errors keep their caption or banner")
        XCTAssertTrue(body.contains("placement.status"), "the DJ line sits in the status row")
        XCTAssertFalse(body.contains("placement.title.maxX - 70"), "the DJ line is not centred over the header")
    }

    private func status(_ height: Double) -> JRailLayout.TextReserve {
        JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15,
                                titleLines: 1, stationLines: 1, statusHeight: height)
    }

    private var statusAX5: JRailLayout.TextReserve {
        JRailLayout.TextReserve(titleLineHeight: 53, stationLineHeight: 38,
                                titleLines: nil, stationLines: nil, statusHeight: 76)
    }

    private func jRailBodySource() throws -> String {
        let source = try String(contentsOf: foldedSource, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func jRailBody"))
        let end = try XCTUnwrap(source.range(of: "private func jRailHeart"))
        return String(source[start.lowerBound..<end.lowerBound])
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

    private var foldedSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/FoldedPlayer.swift")
    }
}
