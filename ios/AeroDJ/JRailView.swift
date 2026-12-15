import AeroDJCore
import SwiftUI

/// Integrated Now Playing J. The column is Shuffle, Repeat, Next, Play/Pause,
/// Previous. The scrubber is the bottom run and the corner only. Title and
/// station sit under the art, leading, clear of the column. -Nova
struct JRailChrome: View {
    let placement: JRailLayout.Placement
    let title: String
    let station: String
    let tier: JRailLayout.TypeTier
    let showsTransport: Bool
    let transport: TransportState
    let startTimedOut: Bool
    let pause: () -> Void
    let cancelStart: () -> Void
    let resume: () async -> Void
    let skip: () async -> Void
    var scrubber: RailScrubberInput?

    @ScaledMetric(relativeTo: .body) private var glyph = 17.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            JRailGlass(path: placement.path)
            JRailTrack(placement: placement, scrubber: scrubber)
            timeLabel(PlaybackTimeFormat.label(scrubber?.time.elapsed() ?? 0), box: placement.elapsed,
                      identifier: "jrail.elapsed")
            timeLabel(PlaybackTimeFormat.label(scrubber?.time.duration() ?? 0), box: placement.duration,
                      identifier: "jrail.duration")
            wordText(title, lines: JRailLayout.titleLineLimit(tier), font: .title2,
                     color: AeroDJPalette.onMediaLight, box: placement.title,
                     identifier: "jrail.title", priority: 8)
            wordText(station, lines: JRailLayout.stationLineLimit(tier), font: .subheadline,
                     color: AeroDJPalette.slabSecondary, box: placement.station,
                     identifier: "jrail.station", priority: 7)
            if showsTransport {
                unavailableButton(placement.column.shuffle, priority: 6, systemImage: "shuffle",
                                  label: "Shuffle", identifier: "transport.shuffle")
                unavailableButton(placement.column.repeatMode, priority: 5, systemImage: "repeat",
                                  label: "Repeat", identifier: "transport.repeat")
                columnButton(placement.column.next, priority: 4) {
                    Button {
                        Task { await skip() }
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: cappedGlyph(play: false)))
                            .foregroundStyle(AeroDJPalette.onMediaLight)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .accessibilityLabel("Next track")
                    .accessibilityIdentifier("transport.next")
                    .accessibilityShowsLargeContentViewer {
                        Label("Next track", systemImage: "forward.fill")
                    }
                }
                columnButton(placement.column.play, priority: 3) {
                    JRailPlayPause(transport: transport, startTimedOut: startTimedOut,
                                   side: placement.play.width, glyph: cappedGlyph(play: true),
                                   pause: pause, cancelStart: cancelStart, resume: resume)
                }
                unavailableButton(placement.column.previous, priority: 2, systemImage: "backward.fill",
                                  label: "Previous track", identifier: "transport.previous")
            }
        }
        .frame(width: CGFloat(placement.frame.width), height: CGFloat(placement.frame.height),
               alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jrail.container")
    }

    private func cappedGlyph(play: Bool) -> CGFloat {
        CGFloat(JRailLayout.glyphPointSize(scaled: glyph, play: play))
    }

    private func timeLabel(_ text: String, box: JRailLayout.Rect, identifier: String) -> some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(AeroDJPalette.slabSecondary)
            .frame(width: CGFloat(box.width), height: CGFloat(box.height), alignment: .leading)
            .position(x: box.midX, y: box.midY)
            .accessibilityHidden(true)
            .accessibilityIdentifier(identifier)
    }

    /// Shown in the column, 44 pt, and not tappable. SwiftUI's disabled style dims
    /// the glyph. VoiceOver keeps the label and reads the control as unavailable.
    private func unavailableButton(_ box: JRailLayout.Rect, priority: Double, systemImage: String,
                                   label: String, identifier: String) -> some View {
        columnButton(box, priority: priority) {
            Button(action: {}) {
                Image(systemName: systemImage)
                    .font(.system(size: cappedGlyph(play: false)))
                    .foregroundStyle(AeroDJPalette.onMediaLight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .disabled(true)
            .accessibilityLabel(label)
            .accessibilityValue(JRailLayout.Control.unavailableValue)
            .accessibilityIdentifier(identifier)
            // Icon-only: show the label in the Large Content Viewer at large text sizes.
            .accessibilityShowsLargeContentViewer {
                Label(label, systemImage: systemImage)
            }
        }
    }

    private func columnButton<Label: View>(_ box: JRailLayout.Rect, priority: Double,
                                           @ViewBuilder label: () -> Label) -> some View {
        label()
            .buttonStyle(.plain)
            .frame(width: CGFloat(box.width), height: CGFloat(box.height))
            .contentShape(Rectangle())
            .position(x: box.midX, y: box.midY)
            .accessibilitySortPriority(priority)
    }

    private func wordText(_ text: String, lines: Int?, font: Font, color: Color,
                          box: JRailLayout.Rect, identifier: String, priority: Double) -> some View {
        JRailWordFlow(maxLines: lines ?? 2, showsEllipsis: lines != nil) {
            ForEach(Array(JRailLayout.words(in: text).enumerated()), id: \.offset) { _, word in
                Text(word)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text("…")
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .frame(width: max(0, CGFloat(box.width)), height: max(0, CGFloat(box.height)),
               alignment: .topLeading)
        .position(x: box.midX, y: box.midY)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityIdentifier(identifier)
        .accessibilitySortPriority(priority)
    }
}

/// Play and Pause on the 56 pt disc. Same tap policy as the other rails.
private struct JRailPlayPause: View {
    let transport: TransportState
    let startTimedOut: Bool
    let side: Double
    let glyph: CGFloat
    let pause: () -> Void
    let cancelStart: () -> Void
    let resume: () async -> Void

    private var face: TransportButtonFace {
        TransportTapPolicy.face(transport: transport, startTimedOut: startTimedOut)
    }

    var body: some View {
        Button {
            switch TransportTapPolicy.decide(transport: transport, startTimedOut: startTimedOut) {
            case .ignore: break
            case .cancelStart: cancelStart()
            case .pause: pause()
            case .play: Task { await resume() }
            }
        } label: {
            ZStack {
                Circle().fill(AeroDJPalette.slab.opacity(0.72))
                if let systemImage = face.systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: glyph))
                        .foregroundStyle(AeroDJPalette.onMediaLight)
                } else {
                    ProgressView().tint(AeroDJPalette.onMediaLight)
                }
            }
            .frame(width: CGFloat(side), height: CGFloat(side))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(face.accessibilityLabel)
        .accessibilityIdentifier("transport.playPause")
        .modifier(JRailPlayPauseFaceAccessibility(face: face))
    }
}

/// "Starting playback" (the spinner face) does nothing on tap, so VoiceOver reads it as
/// static text, not a button. The other faces keep the button trait. Every face shows its
/// label and glyph in the Large Content Viewer. The modifiers are applied unconditionally
/// (no if/else branch) so the button keeps one structural identity when the face changes;
/// a branch here rebuilt the button on the spinner-to-Pause flip. Traits only; nothing
/// visual changes. -Nova
private struct JRailPlayPauseFaceAccessibility: ViewModifier {
    let face: TransportButtonFace

    func body(content: Content) -> some View {
        content
            .accessibilityShowsLargeContentViewer {
                // Neutral glyph for "Starting playback" so the viewer doesn't suggest a tap.
                Label(face.accessibilityLabel,
                      systemImage: face.isActionable ? (face.systemImage ?? "play.fill") : "hourglass")
            }
            .accessibilityRemoveTraits(face.isActionable ? [] : .isButton)
            .accessibilityAddTraits(face.isActionable ? [] : .isStaticText)
    }
}

/// The glass column and the bottom run, one stroke the width of the column.
private struct JRailGlass: View {
    let path: JRailLayout.Path
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        JRailGlassShape(path: path)
            .stroke(AeroDJPalette.onMediaLight.opacity(reduceTransparency ? 0.22 : 0.14),
                    style: StrokeStyle(lineWidth: CGFloat(JRailLayout.columnWidth), lineCap: .round, lineJoin: .round))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct JRailGlassShape: Shape {
    var path: JRailLayout.Path

    func path(in rect: CGRect) -> Path {
        var shape = Path()
        shape.move(to: CGPoint(x: path.rightX, y: path.topY))
        shape.addLine(to: CGPoint(x: path.rightX, y: path.junctionY))
        let steps = 24
        for step in stride(from: steps, through: 0, by: -1) {
            let point = path.point(at: Double(step) / Double(steps))
            shape.addLine(to: CGPoint(x: point.x, y: point.y))
        }
        return shape
    }
}

extension JRailLayout.SizeClass {
    init(_ sizeClass: UserInterfaceSizeClass?) {
        switch sizeClass {
        case .compact: self = .compact
        case .regular: self = .regular
        default: self = .unspecified
        }
    }
}

extension JRailLayout.TypeTier {
    init(_ size: DynamicTypeSize) {
        switch size {
        case .accessibility1, .accessibility2, .accessibility3:
            self = .ax3
        case .accessibility4, .accessibility5:
            self = .ax5
        default:
            self = .standard
        }
    }
}

/// Words on their own, so a line breaks only between them. The last subview is
/// the ellipsis, shown only when a capped line count cannot hold every word.
private struct JRailWordFlow: Layout {
    var maxLines: Int
    var showsEllipsis: Bool
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 2

    private struct Row {
        var indexes: [Int]
        var height: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let rows = rows(of: subviews, width: width)
        let used = rows.prefix(max(1, maxLines))
        let height = used.reduce(CGFloat(0)) { $0 + $1.height }
            + lineSpacing * CGFloat(max(0, used.count - 1))
        return CGSize(width: width, height: max(0, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let ellipsis = subviews.indices.last else { return }
        let rows = rows(of: subviews, width: bounds.width)
        let limit = max(1, maxLines)
        let overflow = showsEllipsis && rows.count > limit
        let visible = Array(rows.prefix(limit))
        var keep = Set(visible.flatMap(\.indexes))
        if overflow, var last = visible.last {
            let mark = subviews[ellipsis].sizeThatFits(.unspecified).width
            var used: CGFloat = 0
            var fitting: [Int] = []
            for index in last.indexes {
                let word = subviews[index].sizeThatFits(.unspecified).width
                let next = fitting.isEmpty ? word : used + spacing + word
                if bounds.width > 0, next + spacing + mark > bounds.width, !fitting.isEmpty { break }
                fitting.append(index)
                used = next
            }
            keep.subtract(last.indexes)
            keep.formUnion(fitting)
            last.indexes = fitting
        }
        var placed = Set<Int>()
        var y = bounds.minY
        for (offset, row) in visible.enumerated() {
            let indexes = offset == visible.count - 1 && overflow
                ? row.indexes.filter { keep.contains($0) }
                : row.indexes
            var x = bounds.minX
            for index in indexes {
                let subview = subviews[index]
                let size = subview.sizeThatFits(.unspecified)
                subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
                placed.insert(index)
            }
            if offset == visible.count - 1, overflow {
                let mark = subviews[ellipsis]
                mark.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                           proposal: ProposedViewSize(mark.sizeThatFits(.unspecified)))
                placed.insert(ellipsis)
            }
            y += row.height + lineSpacing
        }
        if !placed.contains(ellipsis) {
            subviews[ellipsis].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
            placed.insert(ellipsis)
        }
        for index in subviews.indices where !placed.contains(index) {
            subviews[index].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
        }
    }

    private func rows(of subviews: Subviews, width: CGFloat) -> [Row] {
        let words = subviews.indices.dropLast()
        var rows: [Row] = []
        var current: [Int] = []
        var currentWidth: CGFloat = 0
        var currentHeight: CGFloat = 0
        for index in words {
            let size = subviews[index].sizeThatFits(.unspecified)
            let next = current.isEmpty ? size.width : currentWidth + spacing + size.width
            if !current.isEmpty, width > 0, next > width {
                rows.append(Row(indexes: current, height: currentHeight))
                current = [index]
                currentWidth = size.width
                currentHeight = size.height
            } else {
                current.append(index)
                currentWidth = next
                currentHeight = max(currentHeight, size.height)
            }
        }
        if !current.isEmpty {
            rows.append(Row(indexes: current, height: currentHeight))
        }
        return rows
    }
}

/// The J stroke and its adjustable scrubber. The thumb's hit target is 44 pt
/// and is not an extra VoiceOver element: the scrubber is the one adjustable
/// child, read after Skip.
private struct JRailTrack: View {
    let placement: JRailLayout.Placement
    var scrubber: RailScrubberInput?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrub = ScrubberState()
    @State private var dragStarts = 0
    @State private var commits = 0
    @GestureState private var isTouching = false

    private var isWired: Bool { scrubber?.onSeek != nil }
    private var isInteractive: Bool { isWired && scrubber?.canSeek == true }

    private var key: PlaybackProgressClock.Key {
        PlaybackProgressClock.Key(transport: scrubber?.transport ?? .stopped,
                                 trackID: scrubber?.trackID)
    }

    var body: some View {
        let path = placement.path
        TimelineView(.periodic(from: .now, by: PlaybackProgressClock.interval(for: key, reduceMotion: reduceMotion))) { context in
            let _ = context.date
            let duration = scrubber?.time.duration() ?? 0
            let elapsed = max(0, scrubber?.time.elapsed() ?? 0)
            let shown = duration > 0
                ? scrub.displayedPosition(snapshotPosition: elapsed, duration: duration, now: Self.now())
                : 0
            let fraction = duration > 0 ? ScrubberState.fraction(position: shown, duration: duration) : 0
            stroke(path, fraction: fraction)
                .accessibilityHidden(true)
            thumb(path.point(at: fraction))
                .accessibilityHidden(true)
            if scrub.isDragging {
                timeBubble(PlaybackTimeFormat.label(shown), at: path.point(at: fraction))
                    .accessibilityHidden(true)
            }
            Color.clear
                .frame(width: CGFloat(max(1, path.rightX - path.startX)),
                       height: CGFloat(max(1, path.bottomY - path.topY)))
                .position(x: (path.startX + path.rightX) / 2, y: (path.topY + path.bottomY) / 2)
                .accessibilityElement()
                .accessibilityLabel("Playback position")
                .accessibilityValue(duration > 0
                                    ? PlaybackTimeFormat.accessibilityValue(position: shown, duration: duration)
                                    : "Unknown")
                .modifier(JRailScrubberAccessibility(isWired: isWired, canSeek: scrubber?.canSeek == true,
                                                    unavailableHint: PlaybackScrubber.unavailableHint(isDJSpeaking: scrubber?.isDJSpeaking == true),
                                                    step: { accessibilityStep($0) }))
                .accessibilityIdentifier("playback.progress")
                .accessibilitySortPriority(0)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(JRailHitShape(path: placement.path))
        .gesture(scrubGesture, including: isInteractive ? .all : .subviews)
        .onAppear { scrub.trackChanged(to: scrubber?.trackID) }
        .onChange(of: scrubber?.trackID) { _, new in scrub.trackChanged(to: new) }
        .onChange(of: scrubber?.canSeek) { _, new in scrub.canSeekChanged(new ?? false) }
        .onChange(of: isTouching) { _, touching in
            guard !touching else { return }
            Task { @MainActor in scrub.cancelDrag() }
        }
        .sensoryFeedback(.selection, trigger: dragStarts)
        .sensoryFeedback(.selection, trigger: commits)
    }

    private func stroke(_ path: JRailLayout.Path, fraction: Double) -> some View {
        ZStack {
            curve(path, to: 1)
                .stroke(AeroDJPalette.slabSecondary.opacity(0.45),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            curve(path, to: fraction)
                .stroke(AeroDJPalette.onMediaLight,
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    private func curve(_ path: JRailLayout.Path, to fraction: Double) -> Path {
        var shape = Path()
        let steps = 48
        let end = min(1, max(0, fraction))
        let first = path.point(at: 0)
        shape.move(to: CGPoint(x: first.x, y: first.y))
        if end <= 0 { return shape }
        for step in 1...steps {
            let point = path.point(at: end * Double(step) / Double(steps))
            shape.addLine(to: CGPoint(x: point.x, y: point.y))
        }
        return shape
    }

    private func timeBubble(_ text: String, at centre: JRailLayout.Point) -> some View {
        Text(text)
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(AeroDJPalette.slab)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(AeroDJPalette.onMediaLight, in: Capsule())
            .position(x: CGFloat(centre.x), y: CGFloat(centre.y) - 36)
            .accessibilityIdentifier("jrail.timeBubble")
    }

    private func thumb(_ centre: JRailLayout.Point) -> some View {
        let box = placement.thumb(at: placement.path.progress(near: centre))
        return Circle()
            .fill(AeroDJPalette.onMediaLight)
            .overlay(Circle().strokeBorder(AeroDJPalette.teal, lineWidth: 2))
            .frame(width: 16, height: 16)
            .frame(width: CGFloat(box.width), height: CGFloat(box.height))
            .contentShape(Rectangle())
            .position(x: box.midX, y: box.midY)
            .accessibilityIdentifier("jrail.thumb")
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                guard let duration = scrubber?.time.duration(), duration > 0 else { return }
                let progress = placement.path.progress(near: JRailLayout.Point(
                    x: Double(value.location.x), y: Double(value.location.y)))
                let target = progress * duration
                if scrub.drag(to: target, duration: duration, canSeek: scrubber?.canSeek == true) {
                    dragStarts += 1
                }
            }
            .onEnded { _ in
                guard scrubber?.canSeek == true else { scrub.cancelDrag(); return }
                guard let target = scrub.endDrag(now: Self.now()) else { return }
                send(target, commitID: scrub.commitID)
            }
    }

    private func accessibilityStep(_ delta: TimeInterval) {
        guard isInteractive, let duration = scrubber?.time.duration(), duration > 0 else { return }
        let now = Self.now()
        let current = scrub.displayedPosition(snapshotPosition: max(0, scrubber?.time.elapsed() ?? 0),
                                              duration: duration, now: now)
        let target = scrub.commit(current + delta, duration: duration, now: now)
        send(target, commitID: scrub.commitID)
    }

    private func send(_ target: TimeInterval, commitID: Int) {
        commits += 1
        guard let onSeek = scrubber?.onSeek, scrubber?.canSeek == true else {
            scrub.seekFinished(commitID: commitID, succeeded: false)
            return
        }
        let pinned = scrub.trackID
        let time = scrubber?.time
        Task { @MainActor in
            let succeeded = await onSeek(target, pinned)
            scrub.seekFinished(commitID: commitID, succeeded: succeeded)
            guard succeeded, let time else { return }
            try? await Task.sleep(for: .seconds(ScrubberState.holdTimeout))
            scrub.settle(snapshotPosition: max(0, time.elapsed()), now: Self.now())
        }
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

/// A band along the J, wide enough to grab, and clear of the column above it.
private struct JRailHitShape: Shape {
    var path: JRailLayout.Path
    var animatableData: EmptyAnimatableData {
        get { EmptyAnimatableData() }
        set { }
    }

    func path(in rect: CGRect) -> Path {
        var shape = Path()
        let steps = 36
        for step in 0...steps {
            let point = path.point(at: Double(step) / Double(steps))
            shape.addEllipse(in: CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44))
        }
        return shape
    }
}

private struct JRailScrubberAccessibility: ViewModifier {
    let isWired: Bool
    let canSeek: Bool
    let unavailableHint: String
    let step: (TimeInterval) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isWired, canSeek {
            content.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: step(ScrubberState.accessibilityStep)
                case .decrement: step(-ScrubberState.accessibilityStep)
                @unknown default: break
                }
            }
        } else if isWired {
            content.accessibilityHint(unavailableHint)
        } else {
            content
        }
    }
}
