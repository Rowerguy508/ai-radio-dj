import AeroDJCore
import XCTest
@testable import AeroDJ

/// Queue VoiceOver strings (#810/#811, -Nova). The folded ⋯ menu's Queue row
/// (`FoldedPlayer.closedRows`) is not drawn in any current layout: `closedMoreItems` passes
/// `queueOnRail: true`, so `closedMoreItems(...)` leaves Queue out. This covers the strings the
/// row reads, `DuoVerticalRail.queueLabel` and `queueValue`, not the row itself. Hosted in this
/// existing app-hosted bundle, which already runs in CI on the simulator.
final class QueueLabelStringsTests: XCTestCase {
    private let next = TrackInfo(id: "2", title: "Slow Burn", artistName: "Neon Harbor")

    func testQueueLabelIsQueue() {
        XCTAssertEqual(DuoVerticalRail.queueLabel([next]), "Queue")
        XCTAssertEqual(DuoVerticalRail.queueLabel([]), "Queue")
    }

    func testQueueValueNamesTheNextSongOrNothingQueued() {
        XCTAssertEqual(DuoVerticalRail.queueValue([next]), "Up next: Slow Burn by Neon Harbor")
        XCTAssertEqual(DuoVerticalRail.queueValue([]), "Up next: nothing queued")
    }
}
