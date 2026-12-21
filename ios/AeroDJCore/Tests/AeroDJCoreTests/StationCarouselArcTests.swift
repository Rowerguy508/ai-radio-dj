import XCTest
@testable import AeroDJCore

final class StationCarouselArcTests: XCTestCase {
    func testCentredCardIsUntransformed() {
        XCTAssertEqual(StationCarouselArc.at(phase: 0, reduceMotion: false), .centred)
        XCTAssertEqual(StationCarouselArc.at(phase: 0, reduceMotion: true), .centred)
    }

    func testSideCardsSitLowerSmallerAndDimmer() {
        let edge = StationCarouselArc.at(phase: 1, reduceMotion: false)
        XCTAssertEqual(edge.scale, StationCarouselArc.edgeScale, accuracy: 1e-9)
        XCTAssertEqual(edge.rotationDegrees, StationCarouselArc.edgeRotationDegrees, accuracy: 1e-9)
        XCTAssertEqual(edge.yOffset, StationCarouselArc.edgeDrop, accuracy: 1e-9)
        XCTAssertEqual(edge.opacity, StationCarouselArc.edgeOpacity, accuracy: 1e-9)
    }

    func testArcIsSymmetricAndTiltsOutward() {
        let leading = StationCarouselArc.at(phase: -0.5, reduceMotion: false)
        let trailing = StationCarouselArc.at(phase: 0.5, reduceMotion: false)
        XCTAssertEqual(leading.scale, trailing.scale, accuracy: 1e-9)
        XCTAssertEqual(leading.yOffset, trailing.yOffset, accuracy: 1e-9)
        XCTAssertEqual(leading.opacity, trailing.opacity, accuracy: 1e-9)
        XCTAssertEqual(leading.rotationDegrees, -trailing.rotationDegrees, accuracy: 1e-9)
        XCTAssertLessThan(leading.rotationDegrees, 0, "Leading cards tilt counter-clockwise")
    }

    func testDropIsQuadraticSoTheRowBends() {
        let half = StationCarouselArc.at(phase: 0.5, reduceMotion: false).yOffset
        let full = StationCarouselArc.at(phase: 1, reduceMotion: false).yOffset
        XCTAssertEqual(half, full / 4, accuracy: 1e-9)
    }

    func testReduceMotionIsFlat() {
        for phase in stride(from: -1.0, through: 1.0, by: 0.25) {
            let arc = StationCarouselArc.at(phase: phase, reduceMotion: true)
            XCTAssertEqual(arc.scale, 1)
            XCTAssertEqual(arc.rotationDegrees, 0)
            XCTAssertEqual(arc.yOffset, 0)
            XCTAssertEqual(arc.opacity, StationCarouselArc.at(phase: phase, reduceMotion: false).opacity,
                           accuracy: 1e-9, "Only the opacity step stays")
        }
    }

    func testOutOfRangeAndNonFinitePhasesClamp() {
        XCTAssertEqual(StationCarouselArc.at(phase: 3, reduceMotion: false),
                       StationCarouselArc.at(phase: 1, reduceMotion: false))
        XCTAssertEqual(StationCarouselArc.at(phase: -7, reduceMotion: false),
                       StationCarouselArc.at(phase: -1, reduceMotion: false))
        XCTAssertEqual(StationCarouselArc.at(phase: .nan, reduceMotion: false), .centred)
        XCTAssertEqual(StationCarouselArc.at(phase: .infinity, reduceMotion: false), .centred)
    }

    // MARK: Open Duo (build 51: cards under the trailing toolbar, diagonal line on the centred card)

    func testOpenDuoIsBothOrientationsAndNeverAnIPhone() {
        let openDuo: [(Double, Double)] = [(640, 820), (820, 640), (951, 669), (669, 951)]
        for (w, h) in openDuo {
            XCTAssertTrue(StationCarouselLayout.isOpenDuo(containerWidth: w, containerHeight: h), "\(w) x \(h)")
            XCTAssertTrue(StationCarouselLayout.clipsRow(containerWidth: w, containerHeight: h), "\(w) x \(h)")
            XCTAssertEqual(StationCarouselLayout.isOpenDuo(containerWidth: w, containerHeight: h),
                           FoldedColumnLayout.isOpenDuoWindow(containerWidth: w, containerHeight: h),
                           "\(w) x \(h)")
        }
        // 820 × 640 minus a 44 pt nav bar falls under landscapeDuoMinHeight (600). The
        // column alone is not the open Duo; the window-or-column gate is tested below.
        XCTAssertFalse(StationCarouselLayout.isOpenDuo(containerWidth: 820, containerHeight: 640 - 44))
        let phones: [(Double, Double)] = [(320, 568), (375, 667), (390, 844), (393, 852), (402, 874),
                                          (430, 932), (440, 956), (568, 320), (667, 375), (844, 390),
                                          (932, 430), (956, 440), (340, 760), (0, 0), (.nan, 820)]
        for (w, h) in phones {
            XCTAssertFalse(StationCarouselLayout.isOpenDuo(containerWidth: w, containerHeight: h), "\(w) x \(h)")
            XCTAssertFalse(StationCarouselLayout.clipsRow(containerWidth: w, containerHeight: h), "\(w) x \(h)")
        }
    }

    /// Echo (e744a32f): without `openDuoMaxSide`, iPad full-screen and Split View were true
    /// and leaked the 44 pt / `.plain` toolbar and the row clip. Same sizes as
    /// `FoldedColumnLayout.isOpenDuoWindow`.
    func testOpenDuoIsFalseOnIPadFullScreenAndSplitView() {
        let iPads: [(Double, Double)] = [
            (820, 1180), (1180, 820), (1024, 1366), (1366, 1024),
            (678, 1024), (1024, 678), (507, 1024), (1024, 507),
        ]
        for (w, h) in iPads {
            XCTAssertFalse(StationCarouselLayout.isOpenDuo(containerWidth: w, containerHeight: h), "\(w) x \(h)")
            XCTAssertFalse(StationCarouselLayout.clipsRow(containerWidth: w, containerHeight: h), "\(w) x \(h)")
            XCTAssertEqual(StationCarouselLayout.isOpenDuo(containerWidth: w, containerHeight: h),
                           FoldedColumnLayout.isOpenDuoWindow(containerWidth: w, containerHeight: h),
                           "\(w) x \(h)")
        }
    }

    /// Fry: a column that excludes the 44 pt nav bar is 820 × 596, under
    /// `landscapeDuoMinHeight`. Feeding the 820 × 640 window keeps clip, snap and the
    /// toolbar gate on. An iPad window stays false even if the column is shorter.
    func testOpenDuoUsesWindowWhenColumnExcludesTheNavBar() {
        let columnH = 640.0 - 44
        XCTAssertFalse(StationCarouselLayout.isOpenDuo(containerWidth: 820, containerHeight: columnH))
        XCTAssertFalse(StationCarouselLayout.clipsRow(containerWidth: 820, containerHeight: columnH))
        XCTAssertTrue(StationCarouselLayout.isOpenDuo(columnWidth: 820, columnHeight: columnH,
                                                      windowWidth: 820, windowHeight: 640))
        XCTAssertTrue(StationCarouselLayout.clipsRow(columnWidth: 820, columnHeight: columnH,
                                                     windowWidth: 820, windowHeight: 640))
        // Portrait: a column under duoMinHeight (716) still matches the 640 × 820 window.
        XCTAssertFalse(StationCarouselLayout.isOpenDuo(containerWidth: 640, containerHeight: 700))
        XCTAssertTrue(StationCarouselLayout.isOpenDuo(columnWidth: 640, columnHeight: 700,
                                                      windowWidth: 640, windowHeight: 820))
        XCTAssertFalse(StationCarouselLayout.isOpenDuo(columnWidth: 820, columnHeight: 1180 - 44,
                                                       windowWidth: 820, windowHeight: 1180))
        XCTAssertFalse(StationCarouselLayout.clipsRow(columnWidth: 820, columnHeight: 1180 - 44,
                                                      windowWidth: 820, windowHeight: 1180))
    }

    func testIPhoneCurveIsUnchanged() {
        for phase in stride(from: -1.0, through: 1.0, by: 0.005) {
            XCTAssertEqual(StationCarouselArc.at(phase: phase, reduceMotion: false),
                           StationCarouselArc.at(phase: phase, reduceMotion: false, snapsCentre: false))
        }
        // A hair off centre is still a (tiny) transform without the snap.
        XCTAssertNotEqual(StationCarouselArc.at(phase: 0.004, reduceMotion: false), .centred)
    }

    func testOpenDuoCentredCardIsExactlyUntransformed() {
        for phase in [0.0, 0.0001, -0.0001, 0.004, -0.01, 0.0199, -0.0199] {
            XCTAssertEqual(StationCarouselArc.at(phase: phase, reduceMotion: false, snapsCentre: true), .centred,
                           "\(phase)")
        }
        for phase in [0.02, -0.02, 0.5, -1, 1] {
            XCTAssertEqual(StationCarouselArc.at(phase: phase, reduceMotion: false, snapsCentre: true),
                           StationCarouselArc.at(phase: phase, reduceMotion: false), "\(phase)")
        }
    }

    /// Clipping the row on the Duo must never cut a card's top or bottom: every phase stays
    /// inside the row's vertical padding, for every card size the carousel can draw.
    func testClippedRowNeverCutsACardVertically() {
        for cardWidth in stride(from: 200.0, through: 300.0, by: 20) {
            for extra in stride(from: 40.0, through: 180.0, by: 35) {
                let cardHeight = cardWidth + extra
                for phase in stride(from: -1.0, through: 1.0, by: 0.01) {
                    let y = StationCarouselLayout.cardVerticalExtent(cardWidth: cardWidth, cardHeight: cardHeight,
                                                                     phase: phase, snapsCentre: true)
                    XCTAssertGreaterThanOrEqual(y.minY, -StationCarouselLayout.rowTopPadding,
                                                "\(cardWidth) \(cardHeight) \(phase)")
                    XCTAssertLessThanOrEqual(y.maxY, cardHeight + StationCarouselLayout.rowBottomPadding,
                                             "\(cardWidth) \(cardHeight) \(phase)")
                }
            }
        }
        XCTAssertEqual(StationCarouselLayout.rowTopPadding, 8)
        XCTAssertEqual(StationCarouselLayout.rowBottomPadding, StationCarouselArc.edgeDrop + 16)
    }
}
