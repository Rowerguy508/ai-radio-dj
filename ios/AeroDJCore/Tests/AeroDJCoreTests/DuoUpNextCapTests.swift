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
}
