import Foundation

/// Pure geometry for the Stations carousel (wireframe 01). A card's place on the arc is a
/// function of its scroll phase only: -1 is one card-width to the leading side, 0 is centred,
/// 1 is one card-width to the trailing side. The SwiftUI view feeds `ScrollTransitionPhase.value`
/// in and applies the result, so the shape of the arc is unit tested on Linux.
///
/// Presentation only: nothing here selects, opens or plays a station.
public struct StationCarouselArc: Equatable, Sendable {
    public var scale: Double
    public var rotationDegrees: Double
    /// Downward offset in points. The centred card sits highest, so the row reads as an arc.
    public var yOffset: Double
    public var opacity: Double

    public init(scale: Double, rotationDegrees: Double, yOffset: Double, opacity: Double) {
        self.scale = scale
        self.rotationDegrees = rotationDegrees
        self.yOffset = yOffset
        self.opacity = opacity
    }

    public static let centred = StationCarouselArc(scale: 1, rotationDegrees: 0, yOffset: 0, opacity: 1)

    /// Smallest scale, at one card-width from centre.
    public static let edgeScale: Double = 0.86
    /// Tilt at one card-width from centre. Leading cards tilt counter-clockwise, trailing clockwise.
    public static let edgeRotationDegrees: Double = 9
    /// Drop at one card-width from centre. Quadratic in the phase, so the row bends like an arc.
    public static let edgeDrop: Double = 26
    /// Opacity at one card-width from centre. Side cards stay legible.
    public static let edgeOpacity: Double = 0.55

    /// The card's transform at `phase`. Out-of-range or non-finite phases clamp to the edge.
    /// Reduce Motion lays the row flat: no scale, tilt or drop, only the opacity step.
    public static func at(phase: Double, reduceMotion: Bool) -> StationCarouselArc {
        let p = phase.isFinite ? min(1, max(-1, phase)) : 0
        let d = abs(p)
        let opacity = 1 - d * (1 - edgeOpacity)
        if reduceMotion {
            return StationCarouselArc(scale: 1, rotationDegrees: 0, yOffset: 0, opacity: opacity)
        }
        return StationCarouselArc(scale: 1 - d * (1 - edgeScale),
                                  rotationDegrees: p * edgeRotationDegrees,
                                  yOffset: d * d * edgeDrop,
                                  opacity: opacity)
    }
}

// MARK: Card width (continuity v2, -Nova)

extension StationCarouselArc {
    /// The phone rule: 70 % of the column, 200–300 pt.
    public static func widthOnlyCardWidth(containerWidth: Double) -> Double {
        min(300, max(200, containerWidth * 0.7))
    }

    /// A card is about this much taller than wide at the default text size: the 12 pt padding
    /// on each side of the square art, the 12 pt gap, and the name and host lines.
    public static let cardHeightBeyondWidth: Double = 62
    /// The vertical chrome around the arc row in `StationCarousel`: the outer 8 pt top padding,
    /// the row's 8 pt top, the edge drop plus 16 pt under it, and the outer 24 pt bottom.
    public static let rowVerticalChrome: Double = 8 + 8 + edgeDrop + 16 + 24
    /// Extra room so a tilted neighbour (and XCUI's unclipped card frame) stays inside the
    /// window. Without this, testCarouselOnTheClosedDuoSideways on iOS run 47051051027 saw a
    /// card 9 pt past the 466 pt box. Only applied on the trailing-inset path.
    public static let heightSafety: Double = 16
    /// The smallest card the height cap gives (the name stays legible, the art recognisable).
    public static let minHeightCappedCardWidth: Double = 160

    /// Owner b61 shot 5 (the closed Duo turned sideways): with a trailing-only system inset (the
    /// status column) the card is also capped so the card and its name fit the height under the
    /// title. No such inset (every iPhone, iPad and simulator window) or no height measured yet:
    /// exactly `widthOnlyCardWidth`, so those carousels are unchanged.
    public static func cardWidth(containerWidth: Double, containerHeight: Double,
                                 trailingSystemInset: Double) -> Double {
        let byWidth = widthOnlyCardWidth(containerWidth: containerWidth)
        guard trailingSystemInset > 0.5, containerHeight > 0 else { return byWidth }
        let byHeight = containerHeight - rowVerticalChrome - cardHeightBeyondWidth - heightSafety
        return min(byWidth, max(minHeightCappedCardWidth, byHeight))
    }
}
