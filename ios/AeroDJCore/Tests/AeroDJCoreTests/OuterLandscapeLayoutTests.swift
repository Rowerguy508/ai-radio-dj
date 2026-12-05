import XCTest
@testable import AeroDJCore

/// Continuity v2 (-Nova, owner b61 shot 2): the closed Duo sideways gets the closed reskin only
/// with a trailing-only system inset. iPhone can never reach it.
final class OuterLandscapeLayoutTests: XCTestCase {
    private func gate(_ placement: FoldedColumnLayout.ControlPlacement, leading: Double, trailing: Double,
                      showsTrack: Bool = true) -> Bool {
        FoldedOuterLayout.usesOuterLandscape(
            placement: placement,
            trailingSystemInset: DuoStationsLayout.trailingSystemInset(leading: leading, trailing: trailing),
            showsTrack: showsTrack)
    }

    func testClosedDuoSidewaysWithStatusColumnUsesIt() {
        let placement = FoldedColumnLayout.controlPlacement(containerWidth: 678 - 84, containerHeight: 466)
        XCTAssertEqual(placement, .centredColumn)
        XCTAssertTrue(gate(placement, leading: 0, trailing: 84))
    }

    func testIPhoneLandscapeNeverUsesIt() {
        // Insets on both sides: not a status column.
        for (w, h, inset) in [(852.0, 393.0, 59.0), (932, 430, 59), (667, 375, 0), (844, 390, 47)] {
            let placement = FoldedColumnLayout.controlPlacement(containerWidth: w - inset * 2, containerHeight: h)
            XCTAssertFalse(gate(placement, leading: inset, trailing: inset), "\(w)x\(h)")
        }
    }

    func testIPhonePortraitNeverUsesIt() {
        for (w, h) in [(393.0, 852.0), (430, 932), (375, 667), (320, 568)] {
            let placement = FoldedColumnLayout.controlPlacement(containerWidth: w, containerHeight: h)
            XCTAssertEqual(placement, .phoneBottom)
            XCTAssertFalse(gate(placement, leading: 0, trailing: 0))
            // Even a trailing inset cannot turn portrait into the landscape body.
            XCTAssertFalse(gate(placement, leading: 0, trailing: 73))
        }
    }

    func testOtherPlacementsAndNoTrackNeverUseIt() {
        XCTAssertFalse(gate(.duoHorizontal, leading: 0, trailing: 73))
        XCTAssertFalse(gate(.centredColumn, leading: 0, trailing: 84, showsTrack: false))
        XCTAssertFalse(gate(.centredColumn, leading: 0, trailing: 0))
        XCTAssertFalse(gate(.centredColumn, leading: 73, trailing: 0))
        XCTAssertFalse(FoldedOuterLayout.usesOuterLandscape(placement: .centredColumn,
                                                            trailingSystemInset: .infinity, showsTrack: true))
    }

    func testColumnFitsTheHeightAndLeavesThePage() {
        let railBlock = 14.5 + FoldedOuterLayout.closedRailWidth + FoldedOuterLayout.landscapeRailGutter
        let column = FoldedOuterLayout.landscapeColumnWidth(containerWidth: 678, containerHeight: 466,
                                                            railBlock: railBlock, minSide: 140, maxSide: 420)
        let art = FoldedOuterLayout.columnArtSide(columnWidth: column, containerHeight: 466, minSide: 140, maxSide: 420)
        XCTAssertEqual(art, 466 - RailDLayout.closedArtReserveBelow, accuracy: 0.001)
        XCTAssertEqual(column, art + FoldedOuterLayout.artInsetBesideRail * 2, accuracy: 0.001)
        let page = 678 - railBlock - column
        XCTAssertGreaterThanOrEqual(page, (678 - railBlock) * FoldedOuterLayout.landscapeMinPageShare - 0.001)
        XCTAssertGreaterThan(page, 200)
    }

    func testNarrowContainerCapsTheColumn() {
        let column = FoldedOuterLayout.landscapeColumnWidth(containerWidth: 500, containerHeight: 900,
                                                            railBlock: 80, minSide: 140, maxSide: 420)
        XCTAssertEqual(column, 420 * (1 - FoldedOuterLayout.landscapeMinPageShare), accuracy: 0.001)
    }

    func testArtSideRespectsMinimum() {
        XCTAssertEqual(FoldedOuterLayout.columnArtSide(columnWidth: 100, containerHeight: 200, minSide: 140, maxSide: 420), 140)
    }
}
