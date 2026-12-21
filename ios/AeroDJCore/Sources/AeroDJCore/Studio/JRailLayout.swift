import Foundation

/// The integrated J-shaped Now Playing rail (owner-approved).
///
/// One glass column on the trailing edge holds Shuffle, Repeat, Next, Play/Pause
/// and Previous, top to bottom. It turns the display corner into a bottom
/// scrubber. Progress is the bottom run plus that corner arc only: 0 is the
/// left cap, 1 is the end of the arc, where the vertical run begins. The thumb
/// never travels up the column.
///
/// Layout inputs are a container size, safe-area insets, an optional vertical
/// fold, and the horizontal and vertical size classes. There is no device or
/// model check. Pure and UI-free so Linux can test the numbers. -Nova
public enum JRailLayout {
    /// The trailing glass column. Its centreline is this far in from the trailing
    /// edge and, when the bottom safe area allows, from the bottom edge.
    public static let columnWidth: Double = 64
    /// Play/Pause. The other column buttons and the thumb hit target are `controlSide`.
    public static let playDisc: Double = 56
    /// Shuffle, Repeat, Next, Previous, the heart, More, and the scrubber thumb.
    public static let controlSide: Double = 44
    /// Gap between column centres, on top of the two half-heights, and the gap
    /// the title keeps from the column.
    public static let controlClearance: Double = 8
    /// Extra gap between the packed column buttons, so the centres land 56 and 62 pt apart.
    public static let columnGap: Double = 12
    /// The duration label ends this far before the arc begins.
    public static let durationLead: Double = 10
    /// VoiceOver increment and decrement on the scrubber. Fifteen seconds, clamped
    /// to the song. The same step `ScrubberState.accessibilityStep` already uses.
    public static let scrubStep: Double = 15
    /// Inset from a screen edge when the safe area does not already provide it.
    public static let edgeInset: Double = 8
    /// The word flow's spacing between wrapped lines (`JRailWordFlow.lineSpacing`).
    public static let textLineSpacing: Double = 2
    /// The status row's height: the DJ capsule's wrapped lines (at least `minHeight`, the
    /// 32 pt capsule floor), plus the ON AIR pill and its 8 pt gap when one is drawn above it.
    /// Dynamic Type grows `lineHeight` and the line count, so the row is never clipped.
    ///
    /// `verticalPadding` is the capsule's own padding above and below its text (AX sizes, where
    /// the capsule grows to its text, -Nova). Zero keeps the old standard-size numbers.
    public static func statusRowHeight(lines: Int, lineHeight: Double, minHeight: Double,
                                       pillHeight: Double = 0, verticalPadding: Double = 0) -> Double {
        let line = lineHeight.isFinite ? max(0, lineHeight) : 0
        let floor = minHeight.isFinite ? max(0, minHeight) : 0
        let padding = verticalPadding.isFinite ? max(0, verticalPadding) : 0
        let text = lines > 0 ? max(floor, Double(lines) * line + padding) : 0
        let pill = pillHeight.isFinite ? max(0, pillHeight) : 0
        return text + (pill > 0 ? (text > 0 ? 8 : 0) + pill : 0)
    }

    /// The AX status capsule's padding above and below its text, and its corner radius. A tall,
    /// wrapped capsule uses a rounded rectangle of this radius (a 32 pt capsule's own radius).
    public static let statusCapsulePadding: Double = 6
    public static let statusCapsuleRadius: Double = 16

    /// How many text lines a status capsule of `height` can hold once `pillHeight` (plus its 8 pt
    /// gap) and its vertical padding are taken off. At least one, so the text is shortened with an
    /// ellipsis rather than drawn past the capsule when the row had less room than it wanted.
    public static func statusLineLimit(rowHeight: Double, lineHeight: Double, verticalPadding: Double,
                                       pillHeight: Double = 0) -> Int {
        guard rowHeight.isFinite, lineHeight.isFinite, lineHeight > 0 else { return 1 }
        let pill = pillHeight.isFinite && pillHeight > 0 ? pillHeight + 8 : 0
        let padding = verticalPadding.isFinite ? max(0, verticalPadding) : 0
        let room = rowHeight - pill - padding
        return max(1, Int((room / lineHeight).rounded(.down)))
    }

    /// The width beside the art that holds the open book's heart: the 44 pt target and its gap.
    public static var bookHeartLane: Double { controlSide + controlClearance }

    /// The open book's art on the leading page, with the heart beside it (as on the closed J). The
    /// same clamp as `RailDLayout.spreadArtSide`, less the heart's lane, and never so wide that
    /// the lane would not fit the page (-Nova). Inputs are the page width and the window height.
    public static func bookArtSide(leftWidth: Double, containerHeight: Double,
                                   minSide: Double, maxSide: Double) -> Double {
        let lane = bookHeartLane
        let byWidth = max(0, finite(leftWidth) - RailDLayout.spreadArtHorizontalInset * 2 - lane)
        let side = RailDLayout.spreadArtSide(leftWidth: finite(leftWidth) - lane,
                                             containerHeight: finite(containerHeight),
                                             minSide: finite(minSide), maxSide: finite(maxSide))
        return min(side, byWidth)
    }

    /// The TEST STATION tag's top under the header: 52 pt (8 pt padding plus the 44 pt
    /// Back row) until the header's station text is taller than that row, as at AX sizes.
    public static func testStationTagTop(headerTextHeight: Double) -> Double {
        let text = headerTextHeight.isFinite ? max(0, headerTextHeight) : 0
        let row = controlSide
        return text > row ? 8 + text + 4 : 8 + row
    }
    /// Extra gap between a target and the home indicator, on top of the bottom safe area.
    public static let homeClearance: Double = 8

    /// How far the rail stays to the right of a vertical fold. The open book's
    /// page gutter (`DuoStationsLayout.foldGutter`, 16 pt).
    public static var foldClearance: Double { DuoStationsLayout.foldGutter }
    /// Half the band's stroke: the band reaches this far either side of its path.
    public static var bandHalfWidth: Double { columnWidth / 2 }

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
        /// The DJ line / ON AIR row under the station (-Nova). 0 reserves nothing.
        public var statusHeight: Double
        /// Each time label's box. Dynamic Type grows them at AX sizes so "1:12" fits.
        public var timeWidth: Double
        public var timeHeight: Double

        public init(titleLineHeight: Double, stationLineHeight: Double,
                    titleLines: Int?, stationLines: Int?, statusHeight: Double = 0,
                    timeWidth: Double = 52, timeHeight: Double = 16) {
            self.titleLineHeight = titleLineHeight
            self.stationLineHeight = stationLineHeight
            self.titleLines = titleLines
            self.stationLines = stationLines
            self.statusHeight = statusHeight
            self.timeWidth = timeWidth
            self.timeHeight = timeHeight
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

    /// Column order, top to bottom. Next is above Previous.
    public enum ColumnSlot: String, Equatable, Sendable, CaseIterable {
        case shuffle
        case repeatMode
        case next
        case play
        case previous

        public var control: Control {
            switch self {
            case .shuffle: .shuffle
            case .repeatMode: .repeatMode
            case .next: .next
            case .play: .play
            case .previous: .previous
            }
        }
    }

    public static let columnOrder: [ColumnSlot] = [.shuffle, .repeatMode, .next, .play, .previous]

    /// What the column and the row under the title can do. Shuffle and Repeat
    /// stay unavailable. Previous follows the queue decision: it is off only when
    /// that decision is a seek the song cannot take. Next, Play/Pause, heart,
    /// More and the scrubber stay active.
    public enum Control: String, Equatable, Sendable, CaseIterable {
        case shuffle
        case repeatMode
        case next
        case play
        case previous
        case heart
        case more
        case scrubber

        /// Shuffle and Repeat are gated. Previous is not: pass the decision to
        /// `isEnabled(_:previous:)`.
        public var isEnabled: Bool {
            switch self {
            case .shuffle, .repeatMode:
                return false
            case .next, .play, .previous, .heart, .more, .scrubber:
                return true
            }
        }

        /// VoiceOver value for a control that is shown and not active.
        public static let unavailableValue = "Unavailable"
    }

    public static func isEnabled(_ control: Control) -> Bool {
        control.isEnabled
    }

    /// Previous reads `decision`. Every other control ignores it. Shuffle and
    /// Repeat stay gated.
    public static func isEnabled(_ control: Control, previous decision: QueueTransport.PreviousDecision) -> Bool {
        switch control {
        case .previous:
            return decision.isEnabled
        case .shuffle, .repeatMode, .next, .play, .heart, .more, .scrubber:
            return control.isEnabled
        }
    }

    public static func isEnabled(_ slot: ColumnSlot) -> Bool {
        isEnabled(slot.control)
    }

    /// The scrubber centreline. `point(at:)` walks the bottom run and the corner
    /// arc only. `topY` is where the column starts, under the status icons. It is
    /// not part of the progress path.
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
        /// The straight column, from the status clamp down to where the arc ends.
        /// Progress does not travel it.
        public var verticalLength: Double { max(0, cornerCenterY - topY) }
        /// Bottom run plus the corner arc. Progress 1 is the end of the arc.
        public var totalLength: Double { horizontalLength + arcLength }
        /// Where the vertical run begins. The thumb's centre never goes above this.
        public var junctionY: Double { cornerCenterY }

        /// Progress 0 is the left cap. Progress 1 is the end of the corner arc.
        public func point(at progress: Double) -> Point {
            let span = totalLength
            guard span > 0, progress.isFinite else { return Point(x: startX, y: bottomY) }
            let distance = min(max(0, progress), 1) * span
            if distance <= horizontalLength || radius <= 0 {
                return Point(x: startX + min(distance, horizontalLength), y: bottomY)
            }
            let alongArc = distance - horizontalLength
            let u = min(1, alongArc / arcLength)
            let theta = Double.pi / 2 * (1 - u)
            return Point(x: cornerCenterX + radius * cos(theta),
                         y: cornerCenterY + radius * sin(theta))
        }

        /// Arc-length fraction of the closest point on the bottom run or the arc.
        /// A point up the column maps to the end of the arc, not up the column.
        public func progress(near point: Point) -> Double {
            let span = totalLength
            guard span > 0, point.x.isFinite, point.y.isFinite else { return 0 }
            let hx = min(max(point.x, startX), max(startX, cornerCenterX))
            let hDistance = JRailLayout.distance(point.x - hx, point.y - bottomY)
            var bestDistance = hDistance
            var bestAlong = hx - startX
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
            return min(1, max(0, bestAlong / span))
        }
    }

    /// Shuffle, Repeat, Next, Play, Previous. Centres increase downward.
    public struct Column: Equatable, Sendable {
        public var shuffle: Rect
        public var repeatMode: Rect
        public var next: Rect
        public var play: Rect
        public var previous: Rect

        public var ordered: [Rect] { [shuffle, repeatMode, next, play, previous] }

        public func rect(for slot: ColumnSlot) -> Rect {
            switch slot {
            case .shuffle: shuffle
            case .repeatMode: repeatMode
            case .next: next
            case .play: play
            case .previous: previous
            }
        }
    }

    public struct Placement: Equatable, Sendable {
        public var path: Path
        public var column: Column
        public var play: Rect
        public var title: Rect
        public var station: Rect
        /// The DJ line / ON AIR row, between the station and the heart row.
        public var status: Rect
        public var art: Rect
        public var heart: Rect
        public var more: Rect
        public var elapsed: Rect
        public var duration: Rect
        public var frame: Frame

        /// The thumb's 44 pt hit target, centred on the scrubber. Its centre
        /// stays on the bottom run or the arc, never up the column.
        public func thumb(at progress: Double) -> Rect {
            let centre = path.point(at: progress)
            var originX = centre.x - controlSide / 2
            var originY = centre.y - controlSide / 2
            let floorX = frame.foldMaxX.map { $0 + foldClearance } ?? 0
            let floorY = path.junctionY - controlSide / 2
            let ceilingY = max(floorY, frame.height - controlSide)
            originX = min(max(floorX, originX), max(floorX, frame.width - controlSide))
            originY = min(max(floorY, originY), ceilingY)
            return Rect(x: originX, y: originY, width: controlSide, height: controlSide)
        }
    }

    /// Fifteen seconds forward or back, clamped to the song.
    public static func position(afterAdjusting position: Double, duration: Double, direction: Int) -> Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
        let next = position + Double(direction) * scrubStep
        return min(duration, max(0, next))
    }

    /// A Dynamic Type glyph, capped so it fits the button inside the 64 pt column.
    public static func glyphPointSize(scaled: Double, play: Bool) -> Double {
        let cap = (play ? playDisc : controlSide) - 16
        guard scaled.isFinite else { return cap }
        return min(max(1, scaled), cap)
    }

    /// `heartSlotRemoved`: the open book with a song, whose heart sits beside the art on the leading
    /// page. Its empty slot in the right page's row is gone: the title, the station and the status row
    /// may run down into that row, and ⋯ keeps its place. False keeps the row for the heart (the
    /// no-song placeholder, and every other layout) (-Nova).
    public static func place(_ frame: Frame, text: TextReserve = .standard,
                             contentTopInset: Double = 0, heartSlotRemoved: Bool = false) -> Placement {
        let width = finite(frame.width)
        let height = finite(frame.height)
        let safeTop = finite(frame.safeTop)
        let safeBottom = finite(frame.safeBottom)
        let safeLeading = finite(frame.safeLeading)
        let columnWidthHere = finite(frame.trailingStatusColumn)
        let foldMax = frame.foldMaxX.flatMap { $0.isFinite ? $0 : nil }

        let rightX = max(columnWidth / 2, width - columnWidth / 2)
        // Half the column up from the bottom, lifted when that would put the
        // 44 pt thumb through the home indicator.
        let preferredBottom = height - columnWidth / 2
        let safeLimit = height - max(0, safeBottom) - controlSide / 2
        let bottomY = min(preferredBottom, max(controlSide, safeLimit))
        let topY: Double
        if columnWidthHere > 0.5 || frame.joinsStatusCluster {
            topY = min(statusClearance, bottomY - playDisc)
        } else {
            topY = min(max(0, safeTop), bottomY - playDisc)
        }
        // The band is a `columnWidth` stroke with round caps centred on the path, so its leading
        // edge is half a column before `startX`. That edge sits the fold gap after the reported
        // fold (from the frame only, -Nova); without a fold the edge inset stays the start.
        let foldFloor = (foldMax ?? -.greatestFiniteMagnitude) + foldClearance + bandHalfWidth
        let startX = min(rightX - columnWidth, max(edgeInset, safeLeading, foldFloor))

        var radius = max(0, finite(frame.cornerRadius))
        let roomX = rightX - startX - playDisc
        let roomY = bottomY - topY - playDisc
        radius = min(radius, max(0, roomX), max(0, roomY))
        let cornerX = rightX - radius
        let cornerY = bottomY - radius
        let path = Path(startX: startX, bottomY: bottomY, cornerCenterX: cornerX, cornerCenterY: cornerY,
                        radius: radius, rightX: rightX, topY: min(topY, cornerY))

        let buttons = columnButtons(centerX: rightX, topY: path.topY, junctionY: cornerY, width: width)
        let rail = Rect(x: rightX - columnWidth / 2, y: path.topY,
                        width: columnWidth, height: max(0, bottomY - path.topY))

        let contentMinX = max(edgeInset, safeLeading, foldMax.map { $0 + foldClearance } ?? 0)
        let contentMaxX = max(contentMinX, rail.minX - controlClearance)
        let contentWidth = max(0, contentMaxX - contentMinX)
        let timeHeight = max(1, finite(text.timeHeight))
        let timeWidth = max(1, finite(text.timeWidth))
        let timeY = bottomY - controlSide / 2 - 4 - timeHeight
        // The elapsed label leads the content column (on the phone that is `startX` itself).
        let elapsed = Rect(x: min(max(contentMinX, startX - bandHalfWidth), startX), y: timeY, width: min(timeWidth, max(0, contentWidth)), height: timeHeight)
        var duration = Rect(x: 0, y: timeY, width: min(timeWidth, max(0, contentWidth)), height: timeHeight)
        duration.x = max(contentMinX, cornerX - durationLead - duration.width)
        if duration.minX < elapsed.maxX + 4 {
            duration.x = elapsed.maxX + 4
            duration.width = max(0, cornerX - durationLead - duration.x)
        }

        let contentTop = max(path.topY, safeTop) + max(0, finite(contentTopInset))
        let contentBottom = min(elapsed.minY, duration.minY) - controlClearance
        let textBlock = contentBlock(minX: contentMinX, maxX: contentMaxX, top: contentTop,
                                     bottom: max(contentTop, contentBottom), text: text, fold: foldMax != nil,
                                     heartSlotRemoved: heartSlotRemoved && foldMax != nil)

        let fitted = Frame(width: width, height: height, safeTop: safeTop, safeBottom: safeBottom,
                           safeLeading: safeLeading, safeTrailing: finite(frame.safeTrailing),
                           foldMinX: frame.foldMinX, foldMaxX: foldMax,
                           trailingStatusColumn: columnWidthHere, cornerRadius: radius,
                           joinsStatusCluster: frame.joinsStatusCluster)
        return Placement(path: path, column: buttons, play: buttons.play, title: textBlock.title,
                         station: textBlock.station, status: textBlock.status, art: textBlock.art, heart: textBlock.heart,
                         more: textBlock.more, elapsed: elapsed, duration: duration, frame: fitted)
    }

    /// Packed column, centred in the straight run from the status clamp to the arc.
    private static func columnButtons(centerX: Double, topY: Double, junctionY: Double,
                                      width: Double) -> Column {
        let stepRepeat = (controlSide + controlSide) / 2 + columnGap
        let stepNext = stepRepeat
        let stepPlay = (controlSide + playDisc) / 2 + columnGap
        let stepPrevious = (playDisc + controlSide) / 2 + columnGap
        let half = (stepRepeat + stepNext + stepPlay + stepPrevious) / 2
        let mid = (topY + junctionY) / 2
        var shuffleY = mid - half
        let lowest = shuffleY + stepRepeat + stepNext + stepPlay + stepPrevious
        let lowestBottom = lowest + controlSide / 2
        if lowestBottom > junctionY {
            shuffleY -= lowestBottom - junctionY
        }
        let highestTop = shuffleY - controlSide / 2
        if highestTop < topY {
            shuffleY += topY - highestTop
        }
        func plate(_ side: Double, _ y: Double) -> Rect {
            var rect = Rect(x: centerX - side / 2, y: y - side / 2, width: side, height: side)
            rect.x = min(max(0, rect.x), max(0, width - side))
            return rect
        }
        let shuffle = plate(controlSide, shuffleY)
        let repeatMode = plate(controlSide, shuffleY + stepRepeat)
        let next = plate(controlSide, shuffleY + stepRepeat + stepNext)
        let play = plate(playDisc, shuffleY + stepRepeat + stepNext + stepPlay)
        let previous = plate(controlSide, shuffleY + stepRepeat + stepNext + stepPlay + stepPrevious)
        return Column(shuffle: shuffle, repeatMode: repeatMode, next: next, play: play, previous: previous)
    }

    private struct ContentBlock {
        var art: Rect
        var title: Rect
        var station: Rect
        var status: Rect
        var heart: Rect
        var more: Rect
    }

    /// Art on top, then the title, the station and the heart/more row. The art
    /// shrinks (to nothing, on a fold, where the leading page holds it) so the
    /// text stays above the time labels and clear of the column.
    private static func contentBlock(minX: Double, maxX: Double, top: Double, bottom: Double,
                                     text: TextReserve, fold: Bool, heartSlotRemoved: Bool = false) -> ContentBlock {
        let width = max(0, maxX - minX)
        let gap = controlClearance
        let titleHeight = cappedHeight(lines: text.titleLines, lineHeight: text.titleLineHeight)
        let stationHeight = cappedHeight(lines: text.stationLines, lineHeight: text.stationLineHeight)
        let row = controlSide
        let statusHeight = max(0, finite(text.statusHeight))
        let statusChrome = statusHeight > 0 ? statusHeight + gap : 0
        let textChrome = titleHeight + gap + stationHeight + gap + statusChrome + row
        let room = max(0, bottom - top)
        let artSide: Double
        if fold {
            artSide = 0
        } else {
            // The gap under the art counts too, or the heart row rides up into the station.
            // The heart's lane beside the art (#537: not in the title row) comes off the width.
            let fitted = min(max(0, width - row - gap), max(0, room - textChrome - gap))
            // A sliver of art (AX5 on the closed Duo) is dropped so the text gets the room.
            artSide = fitted >= row ? fitted : 0
        }
        let art = Rect(x: minX, y: top, width: artSide, height: artSide)
        var cursor = top + artSide + (artSide > 0 ? gap : 0)
        if fold, heartSlotRemoved, artSide < row {
            return slotRemovedBlock(minX: minX, maxX: maxX, top: top, bottom: bottom, text: text)
        }
        let title = Rect(x: minX, y: cursor, width: width, height: min(titleHeight, max(0, bottom - cursor)))
        cursor = title.maxY + gap
        let station = Rect(x: minX, y: cursor, width: width, height: min(stationHeight, max(0, bottom - cursor)))
        cursor = station.maxY + gap
        let status = Rect(x: minX, y: cursor, width: width,
                          height: statusHeight > 0 ? min(statusHeight, max(0, bottom - row - gap - cursor)) : 0)
        cursor = min((statusHeight > 0 ? status.maxY : station.maxY) + gap, max(top, bottom - row))
        let besideArt = artSide >= row
        let heart: Rect
        let moreX: Double
        if besideArt {
            // Bottom-aligned with the art, in the lane between the art and the column.
            heart = Rect(x: art.maxX + gap, y: art.maxY - row, width: controlSide, height: controlSide)
            moreX = minX
        } else {
            heart = Rect(x: minX, y: cursor, width: min(controlSide, width), height: controlSide)
            moreX = min(minX + controlSide + gap, max(minX, maxX - controlSide))
        }
        let more = Rect(x: moreX, y: cursor, width: min(controlSide, width), height: controlSide)
        return ContentBlock(art: art, title: title, station: station, status: status, heart: heart, more: more)
    }

    /// The open book with a song (Orion, Dec 10 2026): the heart's empty slot left of ⋯ is removed
    /// from the row. ⋯ stays exactly where the row put it.
    ///
    /// The title, the station and the status row already span the slot's width: they start at the
    /// content's leading edge, where the slot did, and end a gap before the column. So there is no width
    /// for them to gain, and the boxes keep the full content width. What the removed row frees is its
    /// height, below ⋯; the text above it is unchanged, and never runs into ⋯.
    private static func slotRemovedBlock(minX: Double, maxX: Double, top: Double, bottom: Double,
                                         text: TextReserve) -> ContentBlock {
        let width = max(0, maxX - minX)
        let gap = controlClearance
        let row = controlSide
        let titleHeight = cappedHeight(lines: text.titleLines, lineHeight: text.titleLineHeight)
        let stationHeight = cappedHeight(lines: text.stationLines, lineHeight: text.stationLineHeight)
        let statusHeight = max(0, finite(text.statusHeight))

        // The row, as `contentBlock` places it, so ⋯ does not move.
        let title = Rect(x: minX, y: top, width: width, height: min(titleHeight, max(0, bottom - top)))
        var c = title.maxY + gap
        let station = Rect(x: minX, y: c, width: width, height: min(stationHeight, max(0, bottom - c)))
        c = station.maxY + gap
        let status = Rect(x: minX, y: c, width: width,
                          height: statusHeight > 0 ? min(statusHeight, max(0, bottom - row - gap - c)) : 0)
        let rowTop = min((statusHeight > 0 ? status.maxY : station.maxY) + gap, max(top, bottom - row))
        let more = Rect(x: min(minX + row + gap, max(minX, maxX - row)), y: rowTop, width: min(row, width), height: row)
        // The removed slot, where the heart led the row: reported as an empty rect.
        let heart = Rect(x: minX, y: rowTop, width: 0, height: 0)
        let art = Rect(x: minX, y: top, width: 0, height: 0)
        return ContentBlock(art: art, title: title, station: station, status: status, heart: heart, more: more)
    }

    /// AX5 has no line cap. Two lines is enough for the overlap test and the
    /// frame; the view wraps inside it and does not grow into the rail.
    private static func cappedHeight(lines: Int?, lineHeight: Double) -> Double {
        let line = max(1, finite(lineHeight))
        let count = max(1, Double(lines ?? 2))
        return max(line, count * line + (count - 1) * textLineSpacing)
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

    private static func distance(_ dx: Double, _ dy: Double) -> Double {
        (dx * dx + dy * dy).squareRoot()
    }

    private static func finite(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }
}
