import XCTest
@testable import AeroDJCore

/// #784 follow-up 3 (-Nova): the DJ capsule's wrapped height at AX sizes, the heart's
/// "Favourite" label (#537 leaves "Rate song" to the ⋯ row), and the combined
/// "title, artist" element on the art. UI-free.
final class JRailStatusRowAndLabelsTests: XCTestCase {
    private let corner = JRailLayout.displayCornerRadius
    private let gap = JRailLayout.controlClearance

    func testTheStatusRowHeightFollowsTheWrappedLines() {
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 1, lineHeight: 20, minHeight: 32), 32)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 2, lineHeight: 20, minHeight: 32), 40)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 3, lineHeight: 41, minHeight: 32), 123)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 3, lineHeight: 41, minHeight: 32, pillHeight: 28), 123 + 8 + 28)
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 0, lineHeight: 41, minHeight: 32), 0, "no headline, no capsule")
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 0, lineHeight: 41, minHeight: 32, pillHeight: 28), 28,
                       "the pill alone has no gap above it")
        XCTAssertEqual(JRailLayout.statusRowHeight(lines: 2, lineHeight: .nan, minHeight: .infinity), 0)
    }

    /// A tall wrapped capsule keeps its whole reserve, and the heart row and More start a gap below it
    /// (the heart sits beside the art while there is art; AX5 drops the art and the heart leads the row).
    /// The title takes the two lines it wraps to and the station the one line it needs, as the view measures.
    func testATallStatusRowIsNotClippedAndTheHeartRowStaysBelowIt() {
        for frame in [phone, closedDuo] {
            for lines in [1, 2, 3] {
                let height = JRailLayout.statusRowHeight(lines: lines, lineHeight: 41, minHeight: 32)
                let reserve = JRailLayout.TextReserve(titleLineHeight: 64, stationLineHeight: 41,
                                                      titleLines: 2, stationLines: 1, statusHeight: height,
                                                      timeWidth: 84, timeHeight: 40)
                let placed = JRailLayout.place(frame, text: reserve, contentTopInset: 64)
                let tag = "\(frame.width) x \(lines)"
                XCTAssertEqual(placed.status.height, height, accuracy: 0.001, "the capsule is not clipped: \(tag)")
                XCTAssertGreaterThanOrEqual(placed.more.minY, placed.status.maxY + gap - 0.001, "More touches it: \(tag)")
                if placed.art.width >= 44 {
                    XCTAssertLessThanOrEqual(placed.heart.maxY, placed.art.maxY + 0.001, tag)
                } else {
                    XCTAssertGreaterThanOrEqual(placed.heart.minY, placed.status.maxY + gap - 0.001, "heart touches it: \(tag)")
                }
                XCTAssertFalse(placed.heart.intersects(placed.status), tag)
                XCTAssertFalse(placed.status.intersects(placed.elapsed), tag)
                XCTAssertFalse(placed.status.intersects(placed.duration), tag)
                XCTAssertFalse(placed.heart.intersects(placed.elapsed), tag)
                XCTAssertFalse(placed.more.intersects(placed.duration), tag)
                XCTAssertLessThanOrEqual(placed.status.maxX, placed.column.shuffle.minX, tag)
                XCTAssertGreaterThanOrEqual(placed.status.minY, placed.station.maxY, tag)
            }
        }
    }

    /// Reserving the station's real line count (not a fixed two) is what makes the Duo's room for a 3-line capsule.
    func testAOneLineStationLeavesTheRoomForAThreeLineCapsule() {
        func status(_ stationLines: Int) -> Double {
            let reserve = JRailLayout.TextReserve(titleLineHeight: 64, stationLineHeight: 41,
                                                  titleLines: 2, stationLines: stationLines, statusHeight: 123,
                                                  timeWidth: 84, timeHeight: 40)
            return JRailLayout.place(closedDuo, text: reserve, contentTopInset: 64).status.height
        }
        XCTAssertEqual(status(1), 123, accuracy: 0.001)
        XCTAssertLessThan(status(2), 123, "a two-line station reserve squeezes the capsule on the closed Duo")
    }

    /// The same at AX3 with the art beside the heart: the art gives up height, not the capsule.
    func testAX3KeepsTheCapsuleWholeAndShrinksTheArt() {
        let one = JRailLayout.TextReserve(titleLineHeight: 41, stationLineHeight: 28, titleLines: 2, stationLines: 2,
                                          statusHeight: 32)
        let wrapped = JRailLayout.TextReserve(titleLineHeight: 41, stationLineHeight: 28, titleLines: 2, stationLines: 2,
                                              statusHeight: JRailLayout.statusRowHeight(lines: 2, lineHeight: 27, minHeight: 32))
        for frame in [phone, closedDuo] {
            let small = JRailLayout.place(frame, text: one, contentTopInset: 64)
            let tall = JRailLayout.place(frame, text: wrapped, contentTopInset: 64)
            XCTAssertEqual(tall.status.height, 54, accuracy: 0.001)
            XCTAssertLessThanOrEqual(tall.art.height, small.art.height, "the art gives way")
            XCTAssertGreaterThanOrEqual(tall.more.minY, tall.status.maxY + gap - 0.001)
            XCTAssertFalse(tall.status.intersects(tall.elapsed))
        }
    }

    /// Standard sizes place exactly what they placed before (a 32 pt row, 52 × 16 labels).
    func testStandardSizesAreUnchanged() {
        let placed = JRailLayout.place(phone, text: JRailLayout.TextReserve(
            titleLineHeight: 22, stationLineHeight: 15, titleLines: 1, stationLines: 1, statusHeight: 32),
            contentTopInset: 64)
        XCTAssertEqual(placed.status.height, 32, accuracy: 0.001)
        XCTAssertEqual(placed.elapsed, JRailLayout.Rect(x: 8, y: 746, width: 52, height: 16))
        XCTAssertEqual(placed.duration, JRailLayout.Rect(x: 241, y: 746, width: 52, height: 16))
    }

    func testTheHeartReadsAsFavouriteAndTheMoreRowKeepsRateSong() {
        for rating in [nil, SongRating.like, .never] as [SongRating?] {
            let heart = SongRatingPresentation.favouriteAccessibilityLabel(rating)
            XCTAssertTrue(heart.hasPrefix("Favourite"), heart)
            XCTAssertFalse(heart.hasPrefix("Rate song"), "the ⋯ row owns \"Rate song\": \(heart)")
            XCTAssertTrue(SongRatingPresentation.accessibilityLabel(rating).hasPrefix("Rate song"))
        }
        XCTAssertEqual(SongRatingPresentation.favouriteAccessibilityLabel(nil), "Favourite, current: not rated")
        XCTAssertEqual(SongRatingPresentation.favouriteAccessibilityLabel(.like), "Favourite, current: Like it")
    }

    func testTheJBodySourceWiresTheLabelsTheArtElementAndTheMeasuredRow() throws {
        let source = try String(contentsOf: foldedSource, encoding: .utf8)
        let heartStart = try XCTUnwrap(source.range(of: "private func jRailHeart"))
        let moreStart = try XCTUnwrap(source.range(of: "private func jRailMore"))
        let heart = String(source[heartStart.lowerBound..<moreStart.lowerBound])
        XCTAssertTrue(heart.contains("readsAsFavourite: true"), "the live heart reads Favourite")
        XCTAssertTrue(heart.contains(".accessibilityLabel(\"Favourite\")"), "the fallback heart reads Favourite")
        XCTAssertFalse(heart.contains("Rate song"))

        let bodyStart = try XCTUnwrap(source.range(of: "private func jRailBody"))
        let body = String(source[bodyStart.lowerBound..<heartStart.lowerBound])
        XCTAssertTrue(body.contains("\"jrail.nowPlaying\""), "one combined element on the art")
        XCTAssertTrue(body.contains(".accessibilityLabel(\"\\(track.title), \\(track.artistName)\")"))
        XCTAssertTrue(body.contains("allowsHitTesting(false)"), "it adds no hit area")
        XCTAssertTrue(body.contains("jRailStatusRowHeight(width:"), "AX sizes reserve the wrapped capsule")
        XCTAssertTrue(body.contains("typeSize.isAccessibilitySize"), "standard sizes keep the scaled row")
        let viewSource = try String(contentsOf: jRailViewSource, encoding: .utf8)
        XCTAssertTrue(viewSource.contains("identifier: \"jrail.title\""), "jrail.title stays on the title alone")
        XCTAssertFalse(viewSource.contains("artistName"), "the title element does not carry the artist")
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

    private var jRailViewSource: URL {
        foldedSource.deletingLastPathComponent().appendingPathComponent("JRailView.swift")
    }
}
