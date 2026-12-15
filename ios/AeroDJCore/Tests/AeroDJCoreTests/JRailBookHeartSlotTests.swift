import XCTest
@testable import AeroDJCore

/// #784 follow-up 7 (-Nova): the open book with a song no longer keeps the heart's empty slot left of
/// ⋯. ⋯ stays where it was; with no song the placeholder heart keeps its slot. Folds from the frame only.
final class JRailBookHeartSlotTests: XCTestCase {
    private struct Fold { let width: Double; let height: Double; let minX: Double; let maxX: Double }
    private let folds = [Fold(width: 820, height: 640, minX: 396, maxX: 424),
                         Fold(width: 820, height: 640, minX: 352, maxX: 416),
                         Fold(width: 1000, height: 700, minX: 480, maxX: 500)]

    private func frame(_ f: Fold) -> JRailLayout.Frame {
        JRailLayout.Frame(width: f.width, height: f.height, safeTop: 0, safeBottom: 0, safeLeading: 0,
                          safeTrailing: 0, foldMinX: f.minX, foldMaxX: f.maxX, trailingStatusColumn: 0,
                          cornerRadius: JRailLayout.displayCornerRadius)
    }

    private let reserves: [(String, JRailLayout.TextReserve)] = [
        ("standard", JRailLayout.TextReserve(titleLineHeight: 22, stationLineHeight: 15, titleLines: 1,
                                             stationLines: 1, statusHeight: 32)),
        ("ax3", JRailLayout.TextReserve(titleLineHeight: 48, stationLineHeight: 36, titleLines: 2,
                                        stationLines: 2, statusHeight: 120, timeWidth: 70, timeHeight: 26)),
        ("ax5", JRailLayout.TextReserve(titleLineHeight: 64, stationLineHeight: 48, titleLines: nil,
                                        stationLines: nil, statusHeight: 200, timeWidth: 96, timeHeight: 34)),
    ]

    /// ⋯ is exactly where it was, and the slot it sat beside is gone.
    func testMoreStaysPutAndTheHeartSlotIsRemoved() {
        for fold in folds {
            for (name, text) in reserves {
                let kept = JRailLayout.place(frame(fold), text: text, contentTopInset: 56)
                let removed = JRailLayout.place(frame(fold), text: text, contentTopInset: 56, heartSlotRemoved: true)
                let tag = "\(name) \(fold)"
                XCTAssertEqual(removed.more, kept.more, "⋯ stays put: \(tag)")
                XCTAssertEqual(removed.heart.width, 0, tag)
                XCTAssertEqual(removed.heart.height, 0, tag)
                XCTAssertEqual(kept.heart.width, JRailLayout.controlSide, "the no-song slot is the 44 pt heart: \(tag)")
                XCTAssertEqual(kept.more.minX, kept.heart.minX + JRailLayout.controlSide + JRailLayout.controlClearance,
                               accuracy: 0.001, tag)
            }
        }
    }

    /// The text already spans the removed slot: it starts where the slot did and ends a gap before the
    /// column, so its width is the full content width and it loses nothing to the slot. It never runs
    /// into ⋯, and it keeps clear of the column and the time labels.
    func testTheTextSpansTheRemovedSlotAndClearsMore() {
        for fold in folds {
            for (name, text) in reserves {
                let kept = JRailLayout.place(frame(fold), text: text, contentTopInset: 56)
                let removed = JRailLayout.place(frame(fold), text: text, contentTopInset: 56, heartSlotRemoved: true)
                let tag = "\(name) \(fold)"
                for (new, old) in [(removed.title, kept.title), (removed.station, kept.station),
                                   (removed.status, kept.status)] {
                    XCTAssertEqual(new, old, "the text keeps its box: \(tag)")
                    XCTAssertEqual(new.minX, kept.heart.minX, accuracy: 0.001, "starts where the slot did: \(tag)")
                    XCTAssertGreaterThanOrEqual(new.maxX, kept.heart.maxX, "spans the slot: \(tag)")
                    XCTAssertGreaterThanOrEqual(new.width, kept.width_ + JRailLayout.controlSide - 0.001,
                                                "at least the slot wider than the room beside ⋯: \(tag)")
                    XCTAssertFalse(new.intersects(removed.more), "text meets ⋯: \(tag)")
                    XCTAssertLessThanOrEqual(new.maxY, removed.elapsed.minY, tag)
                }
                XCTAssertEqual(removed.elapsed, kept.elapsed, tag)
                XCTAssertEqual(removed.duration, kept.duration, tag)
                XCTAssertEqual(removed.path, kept.path, tag)
            }
        }
    }

    /// Without a fold the flag changes nothing: the closed J is untouched.
    func testNoFoldIgnoresTheFlag() {
        for frame in [JRailLayout.Frame(width: 390, height: 844, safeTop: 59, safeBottom: 34, safeLeading: 0,
                                        safeTrailing: 0, foldMinX: nil, foldMaxX: nil, trailingStatusColumn: 0,
                                        cornerRadius: JRailLayout.displayCornerRadius),
                      JRailLayout.Frame(width: 466, height: 678, safeTop: 0, safeBottom: 20, safeLeading: 0,
                                        safeTrailing: 0, foldMinX: nil, foldMaxX: nil, trailingStatusColumn: 64,
                                        cornerRadius: JRailLayout.displayCornerRadius)] {
            for (name, text) in reserves {
                XCTAssertEqual(JRailLayout.place(frame, text: text, contentTopInset: 64, heartSlotRemoved: true),
                               JRailLayout.place(frame, text: text, contentTopInset: 64), "\(name) \(frame.width)")
            }
        }
    }

    /// The open book removes the slot only when there is a song; with none the placeholder keeps it.
    func testTheOpenBookRemovesTheSlotOnlyWithASong() throws {
        let source = try String(contentsOf: Self.appFile("FoldedPlayer.swift"), encoding: .utf8)
        let open = try XCTUnwrap(Self.body(of: "private func openBookJRail", in: source))
        XCTAssertTrue(open.contains("heartSlotRemoved: heroTrack != nil"),
                      "the slot goes only when the heart is beside the art")
        XCTAssertTrue(open.contains("if heroTrack == nil") && open.contains("jRailHeart(at: placement.heart)"),
                      "with no song the placeholder heart keeps its slot")
        let compact = try XCTUnwrap(Self.body(of: "private func jRailBody", in: source))
        XCTAssertFalse(compact.contains("heartSlotRemoved"), "the closed J does not pass the flag")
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

private extension JRailLayout.Placement {
    /// The room beside ⋯ in the heart's row: the content width less the slot and its gap.
    var width_: Double { title.width - JRailLayout.controlSide - JRailLayout.controlClearance }
}
