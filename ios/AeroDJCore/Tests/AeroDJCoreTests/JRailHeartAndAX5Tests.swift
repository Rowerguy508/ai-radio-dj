import XCTest
@testable import AeroDJCore

/// #784 follow-up 2 (-Nova): the heart beside the art (out of the title row, #537),
/// and the closed AX5 shot's overlaps: TEST STATION over the header, the title over
/// the station, and the time labels cut to "…". UI-free.
final class JRailHeartAndAX5Tests: XCTestCase {
    private let corner = JRailLayout.displayCornerRadius
    private let gap = JRailLayout.controlClearance

    func testTheHeartSitsBesideTheArtOutOfTheTitleRow() {
        for frame in [phone, closedDuo] {
            for reserve in [JRailLayout.TextReserve.standard, status, ax5] {
                let placed = JRailLayout.place(frame, text: reserve, contentTopInset: 64)
                let heart = placed.heart
                let art = placed.art
                let where_ = "\(frame.width) \(reserve.titleLineHeight)"
                XCTAssertGreaterThanOrEqual(heart.width, 44, where_)
                XCTAssertGreaterThanOrEqual(heart.height, 44, where_)
                guard art.width >= 44 else {
                    // AX5 on the closed Duo leaves no art to sit beside: the heart leads the
                    // row under the status, More after it, still clear of the time labels.
                    XCTAssertGreaterThanOrEqual(heart.minY, placed.status.maxY, where_)
                    XCTAssertGreaterThanOrEqual(placed.more.minX, heart.maxX, where_)
                    XCTAssertFalse(heart.intersects(placed.elapsed), where_)
                    XCTAssertFalse(placed.more.intersects(placed.duration), where_)
                    continue
                }
                XCTAssertGreaterThanOrEqual(heart.minX, art.maxX + gap - 0.001, "heart beside the art: \(where_)")
                XCTAssertGreaterThanOrEqual(heart.minY, art.minY - 0.001, "heart level with the art: \(where_)")
                XCTAssertLessThanOrEqual(heart.maxY, art.maxY + 0.001, "heart level with the art: \(where_)")
                XCTAssertLessThanOrEqual(heart.maxY, placed.title.minY, "heart above the title: \(where_)")
                XCTAssertLessThanOrEqual(heart.maxX, placed.title.maxX + 0.001, "heart leading of the column: \(where_)")
                XCTAssertLessThanOrEqual(heart.maxX, placed.play.minX, where_)
                for other in [placed.title, placed.station, placed.status, placed.more] {
                    XCTAssertFalse(heart.intersects(other), "heart meets \(other): \(where_)")
                }
                XCTAssertEqual(placed.more.minX, placed.title.minX, accuracy: 0.001, "More leads its row: \(where_)")
                XCTAssertGreaterThanOrEqual(placed.more.minY, placed.status.maxY, where_)
            }
        }
    }

    /// The open book's leading page holds the art, so its J keeps the heart in the row.
    func testTheOpenBookKeepsItsHeartRow() {
        let placed = JRailLayout.place(openBook, text: .standard, contentTopInset: 64)
        XCTAssertEqual(placed.heart, JRailLayout.Rect(x: 440, y: 117, width: 44, height: 44))
        XCTAssertEqual(placed.more, JRailLayout.Rect(x: 492, y: 117, width: 44, height: 44))
    }

    /// AX5 titles wrap onto two lines with the flow's 2 pt line spacing. The station
    /// starts below the second line, and the status below the station.
    func testAnAX5TitleDoesNotRunIntoTheStation() {
        for frame in [phone, closedDuo] {
            let placed = JRailLayout.place(frame, text: ax5, contentTopInset: 64)
            XCTAssertGreaterThanOrEqual(placed.title.height, 2 * 64 + JRailLayout.textLineSpacing - 0.001)
            XCTAssertGreaterThanOrEqual(placed.station.minY, placed.title.maxY)
            XCTAssertGreaterThanOrEqual(placed.station.height, 2 * 41 + JRailLayout.textLineSpacing - 0.001)
            XCTAssertGreaterThanOrEqual(placed.status.minY, placed.station.maxY)
            XCTAssertFalse(placed.title.intersects(placed.station))
        }
        // One line has no line spacing, so the standard reserve is unchanged.
        XCTAssertEqual(JRailLayout.place(phone, text: .standard).title.height, 22, accuracy: 0.001)
    }

    /// AX5 time labels get the width and height their text needs, so "1:12" is not "…".
    func testAX5TimeLabelsFitTheirText() {
        for frame in [phone, closedDuo] {
            let placed = JRailLayout.place(frame, text: ax5, contentTopInset: 64)
            for label in [placed.elapsed, placed.duration] {
                XCTAssertEqual(label.width, 84, accuracy: 0.001)
                XCTAssertEqual(label.height, 40, accuracy: 0.001)
                XCTAssertLessThanOrEqual(label.maxY, placed.path.bottomY - JRailLayout.controlSide / 2,
                                         "labels stay above the scrubber's thumb")
                for other in [placed.title, placed.station, placed.status, placed.heart, placed.more, placed.play] {
                    XCTAssertFalse(label.intersects(other), "time label meets \(other)")
                }
            }
            XCTAssertFalse(placed.elapsed.intersects(placed.duration))
            XCTAssertLessThanOrEqual(placed.duration.maxX,
                                     placed.path.cornerCenterX - JRailLayout.durationLead + 0.001)
        }
        let standard = JRailLayout.place(phone)
        XCTAssertEqual(standard.elapsed, JRailLayout.Rect(x: 8, y: 746, width: 52, height: 16), "standard is unchanged")
        XCTAssertEqual(standard.duration, JRailLayout.Rect(x: 241, y: 746, width: 52, height: 16))
    }

    /// The TEST STATION tag sits under the header's text, which grows at AX sizes.
    func testTheTestStationTagClearsTheHeader() {
        XCTAssertEqual(JRailLayout.testStationTagTop(headerTextHeight: 36.7), 52, "standard sizes keep 52")
        XCTAssertEqual(JRailLayout.testStationTagTop(headerTextHeight: 0), 52)
        let tall = 98.0
        XCTAssertGreaterThanOrEqual(JRailLayout.testStationTagTop(headerTextHeight: tall), 8 + tall + 4,
                                    "AX5 puts the tag under the station name")
        XCTAssertEqual(JRailLayout.testStationTagTop(headerTextHeight: .nan), 52)
    }

    /// #537 keeps `nowPlaying.rating` for the closed ⋯ row: the J heart has its own id,
    /// so the rating is not on screen twice, and the J places the tag under the header.
    func testTheJHeartDoesNotClaimTheMoreRatingID() throws {
        let source = try String(contentsOf: foldedSource, encoding: .utf8)
        let heart = try XCTUnwrap(source.range(of: "private func jRailHeart"))
        let more = try XCTUnwrap(source.range(of: "private func jRailMore"))
        let heartBody = String(source[heart.lowerBound..<more.lowerBound])
        XCTAssertTrue(heartBody.contains("identifier: \"jrail.heart\""), "the live heart's id")
        XCTAssertTrue(heartBody.contains(".accessibilityIdentifier(\"jrail.heart\")"), "the fallback heart's id")
        XCTAssertTrue(heartBody.contains("showsFirstTimeLabel: false"), "the 44 pt lane has no Rate text")
        XCTAssertFalse(heartBody.contains("nowPlaying.rating"))
        let body = try XCTUnwrap(source.range(of: "private func jRailBody"))
        let bodyText = String(source[body.lowerBound..<heart.lowerBound])
        XCTAssertTrue(bodyText.contains("testStationTagTop(headerTextHeight:"))
        XCTAssertFalse(bodyText.contains(".padding(.top, 52)"))
    }

    private var foldedSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AeroDJ/FoldedPlayer.swift")
    }

    private var status: JRailLayout.TextReserve {
        JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15,
                                titleLines: 1, stationLines: 1, statusHeight: 32)
    }

    private var ax5: JRailLayout.TextReserve {
        JRailLayout.TextReserve(titleLineHeight: 64, stationLineHeight: 41,
                                titleLines: nil, stationLines: nil, statusHeight: 76,
                                timeWidth: 84, timeHeight: 40)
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

    private var openBook: JRailLayout.Frame {
        JRailLayout.Frame(width: 820, height: 640, safeTop: 0, safeBottom: 20,
                          safeLeading: 0, safeTrailing: 0, foldMinX: 396, foldMaxX: 424,
                          trailingStatusColumn: 0, cornerRadius: corner)
    }
}
