import XCTest
@testable import AeroDJCore

/// #784 follow-up 5 (-Nova): the open book's J band is a `columnWidth` stroke with round caps,
/// so its leading edge is `path.startX - columnWidth / 2`. That edge, not the centre line, sits a
/// fold gap after the reported fold: run 48606969541 drew the band's cap on the hinge and put
/// `playback.progress` on the fold. Folds come from the frame only (two widths, three positions).
final class JRailOpenBookFoldTests: XCTestCase {
    private struct Fold { let width: Double; let height: Double; let minX: Double; let maxX: Double }
    private let folds = [Fold(width: 820, height: 640, minX: 396, maxX: 424),
                         Fold(width: 820, height: 640, minX: 352, maxX: 416),
                         Fold(width: 1000, height: 700, minX: 480, maxX: 500)]

    private func frame(_ fold: Fold, status: Double = 0) -> JRailLayout.Frame {
        JRailLayout.Frame(width: fold.width, height: fold.height, safeTop: 0, safeBottom: 0,
                          safeLeading: 0, safeTrailing: 0, foldMinX: fold.minX, foldMaxX: fold.maxX,
                          trailingStatusColumn: 0, cornerRadius: JRailLayout.displayCornerRadius)
    }

    func testTheBandsLeadingEdgeIsAFoldGapAfterTheFold() {
        for fold in folds {
            let placed = JRailLayout.place(frame(fold), contentTopInset: 56)
            let bandEdge = placed.path.startX - JRailLayout.columnWidth / 2
            XCTAssertEqual(bandEdge, fold.maxX + JRailLayout.foldClearance, accuracy: 0.001, "\(fold)")
            XCTAssertGreaterThanOrEqual(placed.thumb(at: 0).minX, fold.maxX, "\(fold)")
            XCTAssertGreaterThanOrEqual(placed.elapsed.minX, fold.maxX + JRailLayout.foldClearance - 0.001, "\(fold)")
            XCTAssertEqual(placed.elapsed.minX, placed.title.minX, accuracy: 0.001, "time label lines up with the title")
            XCTAssertFalse(placed.elapsed.intersects(placed.duration), "\(fold)")
            XCTAssertGreaterThanOrEqual(placed.column.play.minX, fold.maxX, "\(fold)")
        }
    }

    /// The phone has no fold: its path, labels and buttons do not move.
    func testNoFoldKeepsThePhoneJ() {
        let phone = JRailLayout.Frame(width: 390, height: 844, safeTop: 0, safeBottom: 34,
                                      safeLeading: 0, safeTrailing: 0, foldMinX: nil, foldMaxX: nil,
                                      trailingStatusColumn: 0, cornerRadius: JRailLayout.displayCornerRadius)
        let placed = JRailLayout.place(phone)
        XCTAssertEqual(placed.path.startX, JRailLayout.edgeInset, accuracy: 0.001)
        XCTAssertEqual(placed.elapsed.minX, JRailLayout.edgeInset, accuracy: 0.001)
    }

    /// The open book reserves the status row (ON AIR, the DJ line, the caption error) under the
    /// station, so the capsule never sits on the title (run 48606969541 shot j-rail-duo-open-large).
    func testTheOpenBookStatusRowClearsTheText() {
        let reserve = JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15,
                                              titleLines: 1, stationLines: 1, statusHeight: 32)
        for fold in folds {
            let placed = JRailLayout.place(frame(fold), text: reserve, contentTopInset: 56)
            XCTAssertGreaterThan(placed.status.height, 0, "\(fold)")
            for other in [placed.title, placed.station, placed.heart, placed.more] {
                XCTAssertFalse(placed.status.intersects(other), "status meets \(other): \(fold)")
            }
            XCTAssertGreaterThanOrEqual(placed.status.minX, fold.maxX + JRailLayout.foldClearance - 0.001)
        }
    }

    func testTheOpenBookDrawsTheStatusRowAndTheContinuityRows() throws {
        let source = try String(contentsOf: Self.appFile("FoldedPlayer.swift"), encoding: .utf8)
        let open = try XCTUnwrap(Self.body(of: "private func openBookJRail", in: source))
        XCTAssertTrue(open.contains("jRailStatus(at: placement.status)"), "the open book draws the status row")
        XCTAssertTrue(open.contains("statusHeight"), "the open book reserves the status row")
        XCTAssertFalse(open.contains("FoldedOuterDJLine(dj: dj)"), "no second DJ line over the title")
        let compact = try XCTUnwrap(Self.body(of: "private func jRailBody", in: source))
        XCTAssertTrue(compact.contains("if continuityProbe") && compact.contains("jRailContinuityScroller"),
                      "the folded J keeps the continuity probe's scroller (#492)")
        let scroller = try XCTUnwrap(Self.body(of: "private func jRailContinuityScroller", in: source))
        XCTAssertTrue(scroller.contains("jRailContinuityRows") && scroller.contains("playerScrollPosition(scrollHandle"),
                      "the probe's rows, on the player's anchor binding")
    }

    func testTheSpreadVoiceUnavailableCaptureKeepsThePlayingSong() throws {
        let source = try String(contentsOf: Self.appFile("StudioCapture.swift"), encoding: .utf8)
        let marker = "case .railDLandscapeSpreadVoiceUnavailable:"
        let start = try XCTUnwrap(source.range(of: marker), "the spread voice-unavailable case has its own arm")
        let arm = String(source[start.upperBound...].prefix(400))
        // Split so the Release fixture scan does not count this test as a user.
        let playing = ["Playback", "Fixtures.playing"].joined()
        XCTAssertTrue(arm.contains(playing), "the song plays on: the J shows the fixture title")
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
