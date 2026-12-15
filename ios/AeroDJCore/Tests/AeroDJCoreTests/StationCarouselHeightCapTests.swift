import XCTest
@testable import AeroDJCore

/// Continuity v2 (-Nova, owner b61 shot 5): Stations on the closed Duo sideways keeps the phone
/// carousel, capped to the height under the title only with a trailing-only system inset.
final class StationCarouselHeightCapTests: XCTestCase {
    func testNoTrailingInsetIsThePhoneRule() {
        for width in [320.0, 390.0, 430.0, 594.0, 844.0, 1180.0] {
            for height in [0.0, 300.0, 466.0, 844.0] {
                XCTAssertEqual(StationCarouselArc.cardWidth(containerWidth: width, containerHeight: height,
                                                            trailingSystemInset: 0),
                               min(300, max(200, width * 0.7)), "width \(width) height \(height)")
            }
        }
    }

    func testNoHeightYetIsThePhoneRule() {
        XCTAssertEqual(StationCarouselArc.cardWidth(containerWidth: 594, containerHeight: 0, trailingSystemInset: 84),
                       StationCarouselArc.widthOnlyCardWidth(containerWidth: 594))
    }

    func testClosedDuoSidewaysIsCappedByHeight() {
        // 466 pt window less the large title (about 96 pt): about 370 pt under it.
        let width = StationCarouselArc.cardWidth(containerWidth: 594, containerHeight: 370, trailingSystemInset: 84)
        XCTAssertEqual(width, 370 - StationCarouselArc.rowVerticalChrome - StationCarouselArc.cardHeightBeyondWidth
                       - StationCarouselArc.heightSafety)
        XCTAssertLessThan(width, StationCarouselArc.widthOnlyCardWidth(containerWidth: 594))
        XCTAssertLessThanOrEqual(width + StationCarouselArc.cardHeightBeyondWidth
                                 + StationCarouselArc.rowVerticalChrome
                                 + StationCarouselArc.heightSafety, 370)
    }

    func testHeightCapHasAFloor() {
        XCTAssertEqual(StationCarouselArc.cardWidth(containerWidth: 594, containerHeight: 200, trailingSystemInset: 84),
                       StationCarouselArc.minHeightCappedCardWidth)
    }

    func testTallWindowWithTheInsetKeepsTheWidthRule() {
        XCTAssertEqual(StationCarouselArc.cardWidth(containerWidth: 390, containerHeight: 800, trailingSystemInset: 73),
                       StationCarouselArc.widthOnlyCardWidth(containerWidth: 390))
    }
}
