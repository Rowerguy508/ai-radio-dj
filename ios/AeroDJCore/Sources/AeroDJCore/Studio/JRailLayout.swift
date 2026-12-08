import Foundation

/// The J-shaped Now Playing rail (owner-approved).
///
/// The rail runs along the bottom edge, curves around the bottom-right display
/// corner, and climbs the right edge to the status cluster. Progress is the
/// fraction of that path's arc length: 0 is the bottom start, 1 is the top end.
/// The scrubber's halfway point is half the length; it is not required to sit
/// on the curve's midpoint.
///
/// Layout inputs are a container size, safe-area insets, an optional vertical
/// fold, and the horizontal and vertical size classes. There is no device or
/// model check. Pure and UI-free so Linux can test the numbers. -Nova
public enum JRailLayout {
    /// One plate. Play, Skip and the scrubber thumb are this size in both directions.
    public static let controlSide: Double = 44
    /// Skip stays at least this far from Pause, and the title stops this far short of Pause.
    public static let controlClearance: Double = 8
    /// Inset from a screen edge when the safe area does not already provide it.
    public static let edgeInset: Double = 8
    /// Extra gap between a target and the home indicator, on top of the bottom safe area.
    public static let homeClearance: Double = 8

    /// How far the rail stays to the right of a vertical fold. The open book's
    /// page gutter (`DuoStationsLayout.foldGutter`, 16 pt).
    public static var foldClearance: Double { DuoStationsLayout.foldGutter }

    /// Where the vertical run ends when a trailing status column is present.
    /// The same clearance the closed Duo already uses for the status cluster.
    public static var statusClearance: Double { DuoStationsLayout.statusColumnClearance }

    /// Corner radius of the J's curve.
    ///
    /// UIKit has no public API for the display's corner radius. `UIScreen` does
    /// not expose one; the only system value is the private `_displayCornerRadius`
    /// key, which this app does not read. There is no existing helper in the
    /// repo. This single constant is the curve on every compact-portrait window.
    /// 55 pt is the corner of the current iPhone display class. The radius is
    /// clamped only when a window cannot hold that curve and still keep the
    /// 44 pt targets. No device model is consulted.
    public static let displayCornerRadius: Double = 55

    /// Compact width and regular height only. Regular width with no reported fold,
    /// and compact height (landscape iPhone), keep the current player. A reported
    /// book fold uses `usesOpenBookRail`, not this size-class gate.
    public enum SizeClass: String, Equatable, Sendable {
        case compact
        case regular
        case unspecified
    }

    public static func usesRail(horizontal: SizeClass, vertical: SizeClass) -> Bool {
        horizontal == .compact && vertical == .regular
    }

    /// The compact-portrait body in `FoldedPlayer`: the size-class gate, and only
    /// the phone-bottom container. A wider window is the current wide player unless
    /// `usesOpenBookRail` reports a fold. Insets are not an input. No device check.
    public static func showsCompactPortraitRail(horizontal: SizeClass, vertical: SizeClass,
                                               containerWidth: Double, containerHeight: Double,
                                               safeLeading: Double = 0, safeTrailing: Double = 0) -> Bool {
        // A Dynamic Island inset on either side does not choose the player.
        _ = (safeLeading, safeTrailing)
        guard usesRail(horizontal: horizontal, vertical: vertical) else { return false }
        return FoldedColumnLayout.controlPlacement(containerWidth: containerWidth,
                                                   containerHeight: containerHeight) == .phoneBottom
    }

    /// The open Duo book: true only when `FoldAwareness` reports a book fold
    /// (a hinge that is not flat or closed, and an active vertical division).
    /// Regular width with no fold, a fully open hinge, and a landscape phone
    /// (not the wide Duo placement) stay false. No device or model check.
    public static func usesOpenBookRail(containerWidth: Double, containerHeight: Double,
                                        hinge: FoldAwareness.HingeSample?,
                                        divisions: [FoldAwareness.Division]) -> Bool {
        bookFold(containerWidth: containerWidth, containerHeight: containerHeight,
                 hinge: hinge, divisions: divisions) != nil
    }

    /// The reported book fold, when the J belongs on the right segment.
    public static func bookFold(containerWidth: Double, containerHeight: Double,
                                hinge: FoldAwareness.HingeSample?,
                                divisions: [FoldAwareness.Division]) -> FoldAwareness.Division? {
        FoldAwareness.bookPoseFold(containerWidth: containerWidth, containerHeight: containerHeight,
                                   hinge: hinge, divisions: divisions)
    }

    /// How the title and the station wrap. Standard type is one line. AX sizes
    /// through AX3 (`.accessibility3`) wrap the title to two lines. AX4 and AX5
    /// have no line limit, so the words use the height the rail actually has.
    public enum TypeTier: String, Equatable, Sendable {
        case standard
        case ax3
        case ax5
    }

    public static func titleLineLimit(_ tier: TypeTier) -> Int? {
        switch tier {
        case .standard: 1
        case .ax3: 2
        case .ax5: nil
        }
    }

    public static func stationLineLimit(_ tier: TypeTier) -> Int? {
        titleLineLimit(tier)
    }

    public struct Frame: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var safeTop: Double
        public var safeBottom: Double
        public var safeLeading: Double
        public var safeTrailing: Double
        /// An active vertical fold, in the same coordinates as `width`. Nil when
        /// the window has no hinge band.
        public var foldMinX: Double?
        public var foldMaxX: Double?
        /// Trailing status column. Above half a point, the vertical run ends at
        /// `statusClearance` so it meets the cluster.
        public var trailingStatusColumn: Double
        public var cornerRadius: Double
        /// The open book's vertical run ends at the status clearance, under the
        /// trailing status icons, even when the window has not reported a column width.
        public var joinsStatusCluster: Bool

        public init(width: Double, height: Double, safeTop: Double, safeBottom: Double,
                    safeLeading: Double, safeTrailing: Double, foldMinX: Double?, foldMaxX: Double?,
                    trailingStatusColumn: Double, cornerRadius: Double,
                    joinsStatusCluster: Bool = false) {
            self.width = width
            self.height = height
            self.safeTop = safeTop
            self.safeBottom = safeBottom
            self.safeLeading = safeLeading
            self.safeTrailing = safeTrailing
            self.foldMinX = foldMinX
            self.foldMaxX = foldMaxX
            self.trailingStatusColumn = trailingStatusColumn
            self.cornerRadius = cornerRadius
            self.joinsStatusCluster = joinsStatusCluster
        }
    }

    /// Line box the title and the station may occupy. A nil line count means the
    /// text may use the height above the bottom run (AX5).
    public struct TextReserve: Equatable, Sendable {
        public var titleLineHeight: Double
        public var stationLineHeight: Double
        public var titleLines: Int?
        public var stationLines: Int?

        public init(titleLineHeight: Double, stationLineHeight: Double,
                    titleLines: Int?, stationLines: Int?) {
            self.titleLineHeight = titleLineHeight
            self.stationLineHeight = stationLineHeight
            self.titleLines = titleLines
            self.stationLines = stationLines
        }

        public static let standard = TextReserve(titleLineHeight: 22, stationLineHeight: 15,
                                                 titleLines: 1, stationLines: 1)
    }

    public struct Point: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var minX: Double { x }
        public var minY: Double { y }
        public var maxX: Double { x + width }
        public var maxY: Double { y + height }
        public var midX: Double { x + width / 2 }
        public var midY: Double { y + height / 2 }

        public func intersects(_ other: Rect) -> Bool {
            minX < other.maxX && maxX > other.minX && minY < other.maxY && maxY > other.minY
        }

        /// Gap between the two rectangles. Zero when they overlap. A diagonal
        /// separation is the straight-line gap, so "8 pt clear" is this value.
        public func separation(from other: Rect) -> Double {
            let gapX = max(minX - other.maxX, other.minX - maxX)
            let gapY = max(minY - other.maxY, other.minY - maxY)
            if gapX > 0, gapY > 0 { return (gapX * gapX + gapY * gapY).squareRoot() }
            if gapX > 0 { return gapX }
            if gapY > 0 { return gapY }
            return 0
        }
    }

    /// The centreline. `point(at:)` walks it by arc length.
    public struct Path: Equatable, Sendable {
        public var startX: Double
        public var bottomY: Double
        public var cornerCenterX: Double
        public var cornerCenterY: Double
        public var radius: Double
        public var rightX: Double
        public var topY: Double

        public var horizontalLength: Double { max(0, cornerCenterX - startX) }
        public var arcLength: Double { radius > 0 ? Double.pi * radius / 2 : 0 }
        public var verticalLength: Double { max(0, cornerCenterY - topY) }
        public var totalLength: Double { horizontalLength + arcLength + verticalLength }

        /// Progress 0 is the bottom start. Progress 1 is the top end. The
        /// parameter is arc length, so it increases monotonically.
        public func point(at progress: Double) -> Point {
            let span = totalLength
            guard span > 0, progress.isFinite else { return Point(x: startX, y: bottomY) }
            let distance = min(max(0, progress), 1) * span
            if distance <= horizontalLength {
                return Point(x: startX + distance, y: bottomY)
            }
            let alongArc = distance - horizontalLength
            if alongArc <= arcLength, radius > 0 {
                let u = alongArc / arcLength
                let theta = Double.pi / 2 * (1 - u)
                return Point(x: cornerCenterX + radius * cos(theta),
                             y: cornerCenterY + radius * sin(theta))
            }
            let climbed = min(verticalLength, distance - horizontalLength - arcLength)
            return Point(x: rightX, y: cornerCenterY - climbed)
        }

        /// Arc-length fraction of the point on the path closest to `point`.
        public func progress(near point: Point) -> Double {
            let span = totalLength
            guard span > 0, point.x.isFinite, point.y.isFinite else { return 0 }
            let hx = min(max(point.x, startX), cornerCenterX)
            let hDistance = JRailLayout.distance(point.x - hx, point.y - bottomY)
            let hAlong = hx - startX

            var bestDistance = hDistance
            var bestAlong = hAlong
            if radius > 0 {
                var theta = atan2(point.y - cornerCenterY, point.x - cornerCenterX)
                if theta < 0 { theta = 0 }
                if theta > Double.pi / 2 { theta = Double.pi / 2 }
                let ax = cornerCenterX + radius * cos(theta)
                let ay = cornerCenterY + radius * sin(theta)
                let aDistance = JRailLayout.distance(point.x - ax, point.y - ay)
                let aAlong = horizontalLength + (1 - theta / (Double.pi / 2)) * arcLength
                if aDistance < bestDistance {
                    bestDistance = aDistance
                    bestAlong = aAlong
                }
            }
            let vy = min(max(point.y, topY), cornerCenterY)
            let vDistance = JRailLayout.distance(point.x - rightX, point.y - vy)
            if vDistance < bestDistance {
                bestAlong = horizontalLength + arcLength + (cornerCenterY - vy)
            }
            return min(1, max(0, bestAlong / span))
        }
    }

    public struct Placement: Equatable, Sendable {
        public var path: Path
        public var play: Rect
        public var skip: Rect
        public var title: Rect
        public var station: Rect
        public var frame: Frame

        /// The thumb's 44 pt hit target, centred on the path and kept on screen
        /// and off the fold.
        public func thumb(at progress: Double) -> Rect {
            let centre = path.point(at: progress)
            var originX = centre.x - controlSide / 2
            var originY = centre.y - controlSide / 2
            let floorX = frame.foldMaxX.map { $0 + foldClearance } ?? 0
            // The path ends on the clearance line. The 44 pt thumb must not
            // extend above it, under the status icons, or above the top safe area.
            let floorY: Double
            if frame.trailingStatusColumn > 0.5 || frame.joinsStatusCluster {
                floorY = statusClearance
            } else {
                floorY = max(0, frame.safeTop)
            }
            let ceilingY = max(floorY, frame.height - controlSide)
            originX = min(max(floorX, originX), max(floorX, frame.width - controlSide))
            originY = min(max(floorY, originY), ceilingY)
            return Rect(x: originX, y: originY, width: controlSide, height: controlSide)
        }
    }

    public static func place(_ frame: Frame, text: TextReserve = .standard) -> Placement {
        let width = finite(frame.width)
        let height = finite(frame.height)
        let safeTop = finite(frame.safeTop)
        let safeBottom = finite(frame.safeBottom)
        let safeLeading = finite(frame.safeLeading)
        let column = finite(frame.trailingStatusColumn)
        let foldMax = frame.foldMaxX.flatMap { $0.isFinite ? $0 : nil }

        let rightX = max(controlSide, width - edgeInset - controlSide / 2)
        let bottomY = max(controlSide, height - max(0, safeBottom) - homeClearance - controlSide / 2)
        let topY: Double
        if column > 0.5 || frame.joinsStatusCluster {
            topY = min(statusClearance, bottomY - controlSide)
        } else {
            topY = min(max(0, safeTop), bottomY - controlSide)
        }
        let overhang = controlSide / 2
        let foldFloor = (foldMax ?? -.greatestFiniteMagnitude) + foldClearance + overhang
        let startX = min(rightX - controlSide, max(edgeInset + overhang, safeLeading + overhang, foldFloor))

        var radius = max(0, finite(frame.cornerRadius))
        let roomX = rightX - startX - controlSide - controlClearance
        let roomY = bottomY - topY - controlSide
        radius = min(radius, max(0, roomX), max(0, roomY))
        let cornerX = rightX - radius
        let cornerY = bottomY - radius

        let path = Path(startX: startX, bottomY: bottomY, cornerCenterX: cornerX, cornerCenterY: cornerY,
                        radius: radius, rightX: rightX, topY: min(topY, cornerY))

        var play = plate(centerX: cornerX - controlClearance - controlSide / 2, centerY: bottomY)
        play.x = max(startX, play.x)
        var skip = plate(centerX: rightX, centerY: cornerY - controlSide / 2)
        skip.x = min(skip.x, width - controlSide)
        var guardSteps = 0
        while play.separation(from: skip) < controlClearance, skip.minY > path.topY, guardSteps < 40 {
            skip.y -= 4
            guardSteps += 1
        }

        let textMaxX = play.minX - controlClearance
        let textMinX = max(edgeInset, foldMax.map { $0 + foldClearance } ?? 0, safeLeading)
        let available = max(0, textMaxX - textMinX)
        let stationWidth = min(max(0, available * 0.38), available)
        let titleWidth = max(0, available - stationWidth - (stationWidth > 0 ? controlClearance : 0))
        let above = max(text.titleLineHeight, bottomY - safeTop - controlSide)
        let titleHeight = reservedHeight(lines: text.titleLines, lineHeight: text.titleLineHeight, available: above)
        let stationHeight = reservedHeight(lines: text.stationLines, lineHeight: text.stationLineHeight, available: above)
        let title = Rect(x: textMinX, y: bottomY - titleHeight / 2, width: titleWidth, height: titleHeight)
        let stationX = title.maxX + (stationWidth > 0 ? controlClearance : 0)
        let station = Rect(x: stationX, y: bottomY - stationHeight / 2, width: stationWidth, height: stationHeight)

        let fitted = Frame(width: width, height: height, safeTop: safeTop, safeBottom: safeBottom,
                           safeLeading: safeLeading, safeTrailing: finite(frame.safeTrailing),
                           foldMinX: frame.foldMinX, foldMaxX: foldMax,
                           trailingStatusColumn: column, cornerRadius: radius,
                           joinsStatusCluster: frame.joinsStatusCluster)
        return Placement(path: path, play: play, skip: skip, title: title, station: station, frame: fitted)
    }

    /// Whitespace-separated words. A truncation never ends inside one of these.
    public static func words(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Drops whole words from the end until `measure` says the string fits.
    /// The result is the original text, or a shorter run of whole words plus
    /// an ellipsis. It never ends in the middle of a word. When even the first
    /// word does not fit, that word is returned whole.
    public static func truncate(_ text: String, limit: Double, measure: (String) -> Double) -> String {
        let parts = words(in: text)
        guard !parts.isEmpty, limit.isFinite else { return parts.isEmpty ? "" : parts[0] }
        let full = parts.joined(separator: " ")
        if measure(full) <= limit { return full }
        var kept: [String] = []
        for word in parts {
            let candidate = (kept + [word]).joined(separator: " ") + "…"
            if measure(candidate) <= limit {
                kept.append(word)
            } else {
                break
            }
        }
        if kept.isEmpty { return parts[0] }
        if kept.count == parts.count { return full }
        return kept.joined(separator: " ") + "…"
    }

    private static func plate(centerX: Double, centerY: Double) -> Rect {
        Rect(x: centerX - controlSide / 2, y: centerY - controlSide / 2,
             width: controlSide, height: controlSide)
    }

    private static func reservedHeight(lines: Int?, lineHeight: Double, available: Double) -> Double {
        let line = max(1, finite(lineHeight))
        if let lines { return max(line, Double(max(1, lines)) * line) }
        return max(line, finite(available))
    }

    private static func distance(_ dx: Double, _ dy: Double) -> Double {
        (dx * dx + dy * dy).squareRoot()
    }

    private static func finite(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }
}
