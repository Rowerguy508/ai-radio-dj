import XCTest
@testable import AeroDJCore

/// Continuity v2 (-Nova, owner build 61 shot 3): the Up next card draws at most three upcoming
/// songs. Presentation only: the queue itself is never trimmed.
final class DuoUpNextCapTests: XCTestCase {
    private func songs(_ count: Int) -> [DuoUpNextTimeline.Song] {
        (0..<count).map { .init(title: "Song \($0)", artist: "Artist \($0)") }
    }

    func testLimitIsThree() {
        XCTAssertEqual(DuoUpNextTimeline.visibleRowLimit, 3)
    }

    func testRealStationQueueIsCappedToThreeInOrder() {
        let lines = DuoUpNextTimeline.visibleUpcomingLines(queued: songs(40))
        XCTAssertEqual(lines.map(\.title), ["Song 0", "Song 1", "Song 2"])
        XCTAssertEqual(lines.map(\.detail), ["Artist 0", "Artist 1", "Artist 2"])
        XCTAssertTrue(lines.allSatisfy { $0.role == .queued })
    }

    func testShortQueuesAreUnchanged() {
        // The capture fixtures queue two songs: those cards draw exactly what they drew before.
        for count in 0...3 {
            XCTAssertEqual(DuoUpNextTimeline.visibleUpcomingLines(queued: songs(count)),
                           DuoUpNextTimeline.upcomingLines(queued: songs(count)))
        }
    }

    func testFourthSongIsDropped() {
        let lines = DuoUpNextTimeline.visibleUpcomingLines(queued: songs(4))
        XCTAssertEqual(lines.count, 3)
        XCTAssertFalse(lines.contains { $0.title == "Song 3" })
    }

    func testCustomAndNegativeLimits() {
        XCTAssertEqual(DuoUpNextTimeline.visibleUpcomingLines(queued: songs(5), limit: 1).map(\.title), ["Song 0"])
        XCTAssertTrue(DuoUpNextTimeline.visibleUpcomingLines(queued: songs(5), limit: 0).isEmpty)
        XCTAssertTrue(DuoUpNextTimeline.visibleUpcomingLines(queued: songs(5), limit: -2).isEmpty)
    }

    func testUncappedListIsStillTheWholeQueue() {
        // The full list (Queue sheet, rail label) keeps every song.
        XCTAssertEqual(DuoUpNextTimeline.upcomingLines(queued: songs(40)).count, 40)
    }

    func testHiddenCountForZeroThreeFourAndForty() {
        XCTAssertEqual(DuoUpNextTimeline.hiddenCount(queued: songs(0)), 0)
        XCTAssertEqual(DuoUpNextTimeline.hiddenCount(queued: songs(3)), 0)
        XCTAssertEqual(DuoUpNextTimeline.hiddenCount(queued: songs(4)), 1)
        XCTAssertEqual(DuoUpNextTimeline.hiddenCount(queued: songs(40)), 37)
    }

    func testAccessibilityLabelAppendsAndNMoreOnlyPastTheCap() {
        XCTAssertEqual(DuoUpNextTimeline.accessibilityLabel(queued: songs(0)), "Up next")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityLabel(queued: songs(2)),
                       "Song 0, Artist 0. Song 1, Artist 1")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityLabel(queued: songs(3)),
                       "Song 0, Artist 0. Song 1, Artist 1. Song 2, Artist 2")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityLabel(queued: songs(4)),
                       "Song 0, Artist 0. Song 1, Artist 1. Song 2, Artist 2, and 1 more")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityLabel(queued: songs(40)),
                       "Song 0, Artist 0. Song 1, Artist 1. Song 2, Artist 2, and 37 more")
        // A title containing ". " must stay one song in the label (UI tests use this fixture).
        let brightside = DuoUpNextTimeline.Song(title: "Mr. Brightside", artist: "The Killers")
        let queued = [brightside] + songs(4)
        let label = DuoUpNextTimeline.accessibilityLabel(queued: queued)
        XCTAssertTrue(label.hasPrefix("Mr. Brightside, The Killers. "))
        XCTAssertTrue(label.hasSuffix(", and 2 more"))
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: queued), "3")
        XCTAssertFalse(label.contains("+2 more"))
    }

    func testAccessibilityValueIsTheVisibleRowCount() {
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: songs(0)), "0")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: songs(2)), "2")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: songs(3)), "3")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: songs(4)), "3")
        XCTAssertEqual(DuoUpNextTimeline.accessibilityValue(queued: songs(40)), "3")
    }
}
