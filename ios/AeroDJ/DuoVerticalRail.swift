import AeroDJCore
import SwiftUI

// The unfolded Duo's right rail (#465, mockup 02). Glass styling lives only in this file
// so it can move into Nova's shared glass helper later. No other control is restyled here.
//
// The custom rail below is drawn in every build (#542). The iOS 27.1 system vertical
// toolbar is still compiled under that SDK but not attached (`usesSystemBar` is false).

/// Actions the rail and, on iOS 27.1, the system vertical toolbar share.
struct DuoRailHooks {
    var dj: DJStatusPresentation
    var reviewCount: Int?
    var upNext: [TrackInfo]
    var onConnections: () -> Void
    var onQueue: () -> Void
    var onTune: () -> Void
    var onCollapse: () -> Void
    var pause: () -> Void
    var transport: TransportState = .stopped
    var startTimedOut: Bool = false
    var showsTransport: Bool = false
    var cancelStart: () -> Void = {}
    var resume: () async -> Void = {}
    var skip: () async -> Void = {}
}

extension View {
    /// No-op unless this binary is the iOS 27.1 SDK and the container is the unfolded Duo.
    /// `keepBehavior` stays set while the container is still that size, including after collapse,
    /// so the vertical-bar behavior is not toggled as view state.
    func duoSystemVerticalRail(_ hooks: DuoRailHooks?, keepBehavior: Bool) -> some View {
        modifier(DuoSystemRailAttacher(hooks: hooks, keepBehavior: keepBehavior))
    }
}

struct DuoVerticalRail: View {
    let dj: DJStatusPresentation
    let reviewCount: Int?
    let upNext: [TrackInfo]
    let onCollapse: () -> Void
    let onConnections: () -> Void
    let onQueue: () -> Void
    let onTune: () -> Void
    let pause: () -> Void
    var transport: TransportState = .stopped
    var startTimedOut: Bool = false
    var showsTransport: Bool = false
    var cancelStart: () -> Void = {}
    var resume: () async -> Void = {}
    var skip: () async -> Void = {}
    @Binding var moreOpen: Bool
    /// Mockup D: the vertical song-position bar between the sleep timer and the live dot.
    /// Nil (no track or no duration) keeps the spacer that holds the dot at the bottom.
    var scrubber: RailScrubberInput? = nil
    /// Build 54 follow-up (-Nova): on the open Duo the top slot is the now-playing thumbnail (the
    /// Stations rail's), still Collapse (`folded.collapse`, same action, label and hint). Nil
    /// keeps the chevron: every other rail is unchanged.
    var thumbnail: StationRef? = nil

    /// Always false (#542). Build 49 (Xcode 27.2, iOS 27.1) took the system vertical toolbar
    /// here, a path no CI build or UI test has ever run, and the Duo lost the 2.0 rail. Every
    /// build now draws this custom rail. `DuoSystemVerticalToolbar` below stays compiled under
    /// `#if compiler(>=6.4)` but is not attached; turning it back on needs UI tests on a 27.1
    /// SDK runner first.
    ///
    /// #465 item 1 (-Nova): the one exception is a DEBUG Studio capture launched with
    /// `-AeroDJCaptureSystemVerticalBars YES` on a binary and OS that have the 27.1 vertical bar
    /// (`SystemVerticalBarsCaptureFlag`), so the owner gets real shots to decide from. Release
    /// compiles only `false`, and a default Debug run reads `false`.
    static var usesSystemBar: Bool {
        #if DEBUG
        return SystemVerticalBarsCaptureFlag.isOn
        #else
        return false
        #endif
    }

    var body: some View {
        VStack(spacing: CGFloat(DuoRailLayout.spacing)) {
            if let thumbnail {
                DuoRailNowPlayingButton(station: thumbnail, action: onCollapse)
            } else {
                DuoRailIconButton(systemImage: "chevron.down", label: "Collapse",
                                  hint: "Shows the folded player. Music continues.",
                                  identifier: "folded.collapse", action: onCollapse)
            }
            DuoRailMoreButton(open: $moreOpen, reviewCount: reviewCount)
            if showsTransport {
                DuoRailPlayPauseButton(transport: transport, startTimedOut: startTimedOut,
                                       pause: pause, cancelStart: cancelStart, resume: resume)
                DuoRailIconButton(systemImage: "forward.fill", label: "Skip",
                                  hint: "Skips this song.",
                                  identifier: "transport.skip",
                                  action: { Task { await skip() } })
            }
            DuoRailIconButton(systemImage: "list.bullet", label: Self.queueLabel(upNext),
                              hint: "Opens the queue",
                              identifier: "queue.affordance", value: DuoVerticalRail.queueValue(upNext), action: onQueue)
            DuoSleepTimerButton(pause: pause)
            if let scrubber {
                // D: the bar fills the lower rail down to the live dot.
                RailScrubber(input: scrubber)
            } else {
                Spacer(minLength: CGFloat(DuoRailLayout.spacerMinLength))
            }
            DuoLiveDot(state: dj.state)
        }
        .padding(.vertical, CGFloat(DuoRailLayout.verticalPadding))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Identifiers stay on the buttons. The glass modifier must not become the element.
        .accessibilityElement(children: .contain)
        .modifier(DuoRailGlass())
    }

    /// Every rail's Queue button is labeled "Queue"; the next song is its value (`queueValue`),
    /// so the closed and open rails read the same. VoiceOver only; nothing drawn changes. -Nova
    static func queueLabel(_: [TrackInfo]) -> String {
        "Queue"
    }

    /// "Up next: <title> by <artist>", or "Up next: nothing queued" when the queue is empty.
    static func queueValue(_ upNext: [TrackInfo]) -> String {
        upNext.first.map { "Up next: \($0.title) by \($0.artistName)" } ?? "Up next: nothing queued"
    }
}

/// Mockup D (owner: "Yes, build it"): the closed (phone-width) reskin's rail, shared by the
/// iPhone and the closed Duo. One full-height glass column, top to bottom: ⋯ (`more`, the
/// header's menu moved here, with Tune, the star and Connections), Play/Pause and Skip (the
/// #479 plates, `transport.playPause` / `transport.skip`), Queue (`queue.affordance`,
/// promoted from ⋯), the sleep timer, the vertical song-position bar and the live dot. No
/// Collapse: the header keeps Back and there is nothing to collapse.
struct ClosedVerticalRail<More: View>: View {
    let dj: DJStatusPresentation
    let upNext: [TrackInfo]
    let transport: TransportState
    let startTimedOut: Bool
    let showsTransport: Bool
    let pause: () -> Void
    let cancelStart: () -> Void
    let resume: () async -> Void
    let skip: () async -> Void
    let onQueue: () -> Void
    var scrubber: RailScrubberInput? = nil
    @ViewBuilder let more: () -> More

    var body: some View {
        VStack(spacing: CGFloat(DuoRailLayout.spacing)) {
            more()
            if showsTransport {
                DuoRailPlayPauseButton(transport: transport, startTimedOut: startTimedOut,
                                       pause: pause, cancelStart: cancelStart, resume: resume)
                DuoRailIconButton(systemImage: "forward.fill", label: "Skip",
                                  hint: "Skips this song.",
                                  identifier: "transport.skip",
                                  action: { Task { await skip() } })
            }
            DuoRailIconButton(systemImage: "list.bullet", label: Self.queueLabel(upNext),
                              hint: "Opens the queue",
                              identifier: "queue.affordance", value: DuoVerticalRail.queueValue(upNext), action: onQueue)
            DuoSleepTimerButton(pause: pause)
            if let scrubber {
                RailScrubber(input: scrubber)
            } else {
                Spacer(minLength: CGFloat(DuoRailLayout.spacerMinLength))
            }
            DuoLiveDot(state: dj.state)
        }
        .padding(.vertical, CGFloat(DuoRailLayout.verticalPadding))
        .frame(width: CGFloat(FoldedOuterLayout.closedRailWidth))
        .frame(maxHeight: .infinity)
        .modifier(DuoRailGlass())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folded.closedRail")
    }

    /// The closed rail's Queue label: the same "Queue" as the open rail (`DuoVerticalRail.queueLabel`). -Nova
    static func queueLabel(_ upNext: [TrackInfo]) -> String {
        DuoVerticalRail.queueLabel(upNext)
    }
}

// MARK: - Glass (local to this rail)

/// One glass column. Reduce Transparency and Increase Contrast use an opaque fill.
/// Internal (not private) so the open-Duo Stations rail (`DuoStationsRail`) draws the same glass.
/// Nothing here animates, so Reduce Motion has no transition to remove.
struct DuoRailGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(RailDLayout.railCornerRadius), style: .continuous)
        let strong = contrast == .increased
        if reduceTransparency || strong {
            content
                .background(FoldedStyle.opaqueGlass, in: shape)
                .overlay {
                    shape.strokeBorder(Color.white.opacity(strong ? 0.95 : 0.45),
                                       lineWidth: strong ? 2 : 1)
                }
        } else {
            glass(content, shape: shape)
        }
    }

    @ViewBuilder
    private func glass<S: InsettableShape>(_ content: Content, shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            filled(content, shape: shape)
        }
        #else
        filled(content, shape: shape)
        #endif
    }

    private func filled<S: InsettableShape>(_ content: Content, shape: S) -> some View {
        content
            .background(FoldedStyle.glassFill, in: shape)
            .overlay { shape.strokeBorder(FoldedStyle.hairline, lineWidth: 1) }
    }
}

/// Rail SF Symbols use `.title2`. At accessibility sizes that font is wider than the
/// 56 pt glass, so Skip, Queue and the sleep timer overflow the rail (closed-ax5_iPhone-Duo,
/// iOS run 45629736914, Orion to the owner). When a trailing system inset is present (the
/// closed-Duo status column) the glyph is held at default title2 so it stays inside the
/// 44 pt plate. No cap on iPhone or at default type sizes: those snapshots stay
/// byte-identical. Accessibility / layout only; no playback change. -Nova
private struct DuoRailSymbolFont: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.trailingSystemInset) private var trailingSystemInset

    func body(content: Content) -> some View {
        if let size = RailDLayout.cappedSymbolPointSize(
            accessibilityText: typeSize.isAccessibilitySize,
            trailingSystemInset: trailingSystemInset
        ) {
            content.font(.system(size: CGFloat(size), weight: .semibold))
        } else {
            content.font(.title2.weight(.semibold))
        }
    }
}

// MARK: - Controls

struct DuoRailIconButton: View {
    let systemImage: String
    let label: String
    let hint: String
    let identifier: String
    /// Optional VoiceOver value (the Queue button's "Up next: …"). Nil adds no value. -Nova
    var value: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .modifier(DuoRailSymbolFont())
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .modifier(DuoRailOptionalValue(value: value))
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }
}

/// Sets an accessibility value only when one is given, so buttons without a value keep
/// exactly the modifiers they had. VoiceOver only. -Nova
private struct DuoRailOptionalValue: ViewModifier {
    let value: String?

    func body(content: Content) -> some View {
        if let value {
            content.accessibilityValue(value)
        } else {
            content
        }
    }
}

/// The player rail's top slot on the open Duo: the Stations rail's 44 pt now-playing thumbnail
/// (`DuoStationsLayout.thumbnailSide`, the 38 pt mark with the accent ring). It keeps the
/// chevron's job, Collapse: the rail folds away to the pinned column, music continues, and
/// `folded.expandRail` brings it back. Back to Stations stays the navigation bar's Back. -Nova
struct DuoRailNowPlayingButton: View {
    let station: StationRef
    let action: () -> Void

    var body: some View {
        let side = CGFloat(DuoStationsLayout.thumbnailSide)
        let art = CGFloat(DuoStationsLayout.thumbnailArtSide)
        let radius = CGFloat(DuoStationsLayout.thumbnailArtRadius)
        Button(action: action) {
            ZStack {
                DuoStationRefMark(ref: station, side: art - 4, radius: radius - 2)
                RoundedRectangle(cornerRadius: radius + 1, style: .continuous)
                    .strokeBorder(DuoStationsStyle.accent, lineWidth: 2)
                    .frame(width: art + 2, height: art + 2)
            }
            .frame(width: side, height: side)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collapse")
        .accessibilityValue(station.name.isEmpty ? "" : "Now playing \(station.name)")
        .accessibilityHint("Shows the folded player. Music continues.")
        .accessibilityIdentifier("folded.collapse")
    }
}

/// The same tap policy as `TransportRow`, sized to the rail's 44 pt plate so it fits
/// in `duoBarWidth`. Identifiers stay `transport.playPause` / `transport.skip`.
struct DuoRailPlayPauseButton: View {
    let transport: TransportState
    let startTimedOut: Bool
    let pause: () -> Void
    let cancelStart: () -> Void
    let resume: () async -> Void

    private var face: TransportButtonFace {
        TransportTapPolicy.face(transport: transport, startTimedOut: startTimedOut)
    }

    var body: some View {
        Button {
            switch TransportTapPolicy.decide(transport: transport, startTimedOut: startTimedOut) {
            case .ignore:
                break
            case .cancelStart:
                cancelStart()
            case .pause:
                pause()
            case .play:
                Task { await resume() }
            }
        } label: {
            Group {
                if let systemImage = face.systemImage {
                    Image(systemName: systemImage)
                        .modifier(DuoRailSymbolFont())
                        .foregroundStyle(.white)
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .accessibilityLabel(face.accessibilityLabel)
                }
            }
            .frame(width: CGFloat(DuoRailLayout.controlSize), height: CGFloat(DuoRailLayout.controlSize))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(face.accessibilityLabel)
        .accessibilityRemoveTraits(face.isActionable ? [] : .isButton)
        .accessibilityIdentifier("transport.playPause")
    }
}

/// ⋯ for the rail only. The navigation-bar menu is untouched.
struct DuoRailMoreButton: View {
    @Binding var open: Bool
    var reviewCount: Int? = nil

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "ellipsis")
                .modifier(DuoRailSymbolFont())
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(reviewCount.map { $0 > 0 ? "More, \($0) to review" : "More" } ?? "More")
        .accessibilityIdentifier("folded.more")
    }
}

/// Inward of the rail, inside the safe box. The panel hugs its labels up to `width`
/// (the space that ends before the rail) so the title is not clipped at the trailing
/// edge, including at the largest Dynamic Type the UI tests launch. Rows stay 44 pt
/// and scroll when the stack is taller than the window. Not a system popover: that
/// one opened off the trailing edge.
struct DuoRailMorePanel: View {
    let reviewCount: Int?
    /// Widest the panel may be. The trailing edge stays put; extra room grows inward.
    let width: CGFloat
    let maxHeight: CGFloat
    let onConnections: () -> Void
    let onTune: () -> Void
    let dismiss: () -> Void

    var body: some View {
        RailMenuWidth(maxWidth: width) {
            ViewThatFits(in: .vertical) {
                horizontalFit
                ScrollView { horizontalFit }
                    .frame(maxHeight: maxHeight)
            }
        }
        .background(FoldedStyle.opaqueGlass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folded.moreMenu")
    }

    /// One line when the titles fit before the rail; otherwise wrap inside `width`.
    private var horizontalFit: some View {
        ViewThatFits(in: .horizontal) {
            menuRows.fixedSize(horizontal: true, vertical: true)
            menuRows.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var menuRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Connections", systemImage: "link", identifier: "more.connections", action: onConnections)
            if let reviewCount, reviewCount > 0 {
                row("Review \(reviewCount) shared \(reviewCount == 1 ? "item" : "items")",
                    systemImage: "exclamationmark.bubble", identifier: "more.review", action: onConnections)
            }
            row("Tune station", systemImage: "slider.horizontal.3", identifier: "transport.tune",
                hint: "Opens the tuner. Music continues.", action: onTune)
        }
        .padding(.vertical, 4)
    }

    private func row(_ title: String, systemImage: String, identifier: String, hint: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: systemImage)
                    .font(.body)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(MoreMenuLabelID(identifier: "\(identifier).label"))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(MoreMenuRowAccessibility(title: title, identifier: identifier, hint: hint))
    }
}

/// The capture launch (`-AeroDJStudioCapture YES`) exposes the title as its own element
/// so a UI test can read that frame. Same gate as #493's `ContinuityScrollerID`:
/// Debug, and only when that launch argument is set. Release, and Debug outside the
/// capture, keep one element: the button trait and the hint stay on the row.
private struct MoreMenuRowAccessibility: ViewModifier {
    var title: String
    var identifier: String
    var hint: String?

    private var exposesLabel: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: StudioCapture.defaultsKey)
        #else
        false
        #endif
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if exposesLabel {
            content
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
                .modifier(RailHint(hint: hint))
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
                .modifier(RailHint(hint: hint))
        }
    }
}

/// Title identifier for the capture launch only. A combined row does not publish it.
private struct MoreMenuLabelID: ViewModifier {
    var identifier: String

    private var enabled: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: StudioCapture.defaultsKey)
        #else
        false
        #endif
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

/// Proposes at most `maxWidth` and reports the child's size, so the menu hugs its
/// labels and still stops before the rail. A plain `frame(maxWidth:)` fills the
/// proposal instead of shrinking to the text.
private struct RailMenuWidth: Layout {
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return CGSize(width: 44, height: 44) }
        let limit = min(proposal.width ?? maxWidth, maxWidth)
        let size = child.sizeThatFits(ProposedViewSize(width: limit, height: proposal.height))
        return CGSize(width: min(max(size.width, 44), limit), height: max(size.height, 44))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

private struct RailHint: ViewModifier {
    var hint: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let hint, !hint.isEmpty {
            content.accessibilityHint(hint)
        } else {
            content
        }
    }
}

/// Pauses with the existing pause action after the chosen duration. Off does not pause.
/// Internal (not private) so the open-Duo Stations rail (`DuoStationsRail`) uses the same timer.
/// The timer is per rail (`DuoRailSleepTimerState`). `isShown` false (the Stations rail while
/// the player is pushed) turns it Off, so a rail that is not on screen never pauses playback.
/// The player's rails leave it true.
struct DuoSleepTimerButton: View {
    let pause: () -> Void
    var isShown: Bool = true
    @State private var timer = DuoRailSleepTimerState()

    var body: some View {
        Menu {
            Button("Off") { timer.arm(nil) }
                .accessibilityIdentifier("folded.sleepTimer.off")
            ForEach(DuoSleepTimer.minuteChoices, id: \.self) { choice in
                Button("\(choice) minutes") { timer.arm(choice) }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("folded.sleepTimer.\(choice)")
            }
        } label: {
            Image(systemName: "timer")
                .modifier(DuoRailSymbolFont())
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Sleep timer")
        .accessibilityHint("Pauses playback after the time you choose. Music continues until then.")
        .accessibilityValue(DuoSleepTimer.accessibilityValue(minutes: timer.minutes))
        .accessibilityIdentifier("folded.sleepTimer")
        .onChange(of: isShown, initial: true) { _, shown in
            timer.setShown(shown)
        }
        .task(id: timer.generation) {
            guard let delay = timer.delaySeconds else { return }
            let armed = timer.generation
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, timer.expire(generation: armed) else { return }
            pause()
        }
    }
}

/// Lit only from `DJStudioState.onAirLabel` (`.speaking`). Not a new on-air flag.
/// Internal (not private) so the open-Duo Stations rail (`DuoStationsRail`) shows the same dot.
struct DuoLiveDot: View {
    let state: DJStudioState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var lit: Bool { DuoPresentation.railLiveDotLit(state) }

    var body: some View {
        let strong = contrast == .increased
        // The visible mark stays the mockup's small dot. The 44 pt plate is the hit target,
        // so VoiceOver and the UI test measure the control, not the 12 pt mark.
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.01))
                .frame(width: 44, height: 44)
            Circle()
                .fill(lit ? Self.litColor : Color.white.opacity(strong ? 0.85 : 0.28))
                .frame(width: strong ? 14 : 12, height: strong ? 14 : 12)
                .overlay {
                    if strong { Circle().strokeBorder(Color.white, lineWidth: 1.5) }
                }
                .shadow(color: lit && !reduceTransparency && !strong ? Self.litColor.opacity(0.75) : .clear,
                        radius: 8)
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("DJ live dot")
        .accessibilityValue(state.onAirLabel ?? "Off")
        .accessibilityIdentifier("folded.liveDot")
    }

    /// Mockup 02's live dot.
    private static let litColor = Color(red: 1, green: 59 / 255, blue: 47 / 255)
}

// MARK: - iOS 27.1 system vertical bar

private struct DuoSystemRailAttacher: ViewModifier {
    var hooks: DuoRailHooks?
    var keepBehavior: Bool

    func body(content: Content) -> some View {
        attached(content)
    }

    @ViewBuilder
    private func attached(_ content: Content) -> some View {
        #if compiler(>=6.4)
        // Gated on `usesSystemBar` (false since #542) so the custom rail is never doubled by,
        // or swapped for, the system toolbar.
        if #available(iOS 27.1, *), keepBehavior, DuoVerticalRail.usesSystemBar {
            content.modifier(DuoSystemVerticalToolbar(hooks: hooks))
        } else {
            content
        }
        #else
        // Compiled out of every `ios.yml` job that builds with the runner's default `Xcode.app`
        // (Xcode 26.6 / Swift 6.3 on the self-hosted Mac). Only the Release archive, pinned
        // to Xcode 27.2 (iOS 27.2 SDK), takes the branch above;
        // `usesSystemBar` is still false, so the custom rail is the bar either way.
        let _ = (hooks?.dj.onAirBadge, keepBehavior)
        content
        #endif
    }
}

#if compiler(>=6.4)
/// iOS 27.1 toolbar item. The arrow sits on the trailing edge so the menu opens inward.
@available(iOS 27.1, *)
private struct DuoRailSystemMore: View {
    let reviewCount: Int?
    let onConnections: () -> Void
    let onTune: () -> Void
    @State private var open = false

    var body: some View {
        let menu = DuoMoreMenuLayout.resolve(safeWidth: 640, safeHeight: 820)
        DuoRailMoreButton(open: $open, reviewCount: reviewCount)
            .popover(isPresented: $open, arrowEdge: .trailing) {
                DuoRailMorePanel(reviewCount: reviewCount, width: CGFloat(menu.width),
                                 maxHeight: CGFloat(min(menu.maxHeight, 360)),
                                 onConnections: onConnections, onTune: onTune, dismiss: { open = false })
                    .presentationCompactAdaptation(.popover)
            }
    }
}

@available(iOS 27.1, *)
private struct DuoSystemVerticalToolbar: ViewModifier {
    var hooks: DuoRailHooks?

    func body(content: Content) -> some View {
        if let hooks {
            content
                .toolbarVerticalBehavior(.automatic)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        DuoRailIconButton(systemImage: "chevron.down", label: "Collapse",
                                          hint: "Shows the folded player. Music continues.",
                                          identifier: "folded.collapse", action: hooks.onCollapse)
                    }
                    .axisBehavior(.verticalPreferred)
                    ToolbarItem(placement: .primaryAction) {
                        DuoRailSystemMore(reviewCount: hooks.reviewCount,
                                          onConnections: hooks.onConnections, onTune: hooks.onTune)
                    }
                    .axisBehavior(.verticalPreferred)
                    if hooks.showsTransport {
                        ToolbarItem(placement: .primaryAction) {
                            DuoRailPlayPauseButton(transport: hooks.transport,
                                                   startTimedOut: hooks.startTimedOut,
                                                   pause: hooks.pause, cancelStart: hooks.cancelStart,
                                                   resume: hooks.resume)
                        }
                        .axisBehavior(.verticalPreferred)
                        ToolbarItem(placement: .primaryAction) {
                            DuoRailIconButton(systemImage: "forward.fill", label: "Skip",
                                              hint: "Skips this song.",
                                              identifier: "transport.skip",
                                              action: { Task { await hooks.skip() } })
                        }
                        .axisBehavior(.verticalPreferred)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        DuoRailIconButton(systemImage: "list.bullet",
                                          label: DuoVerticalRail.queueLabel(hooks.upNext),
                                          hint: "Opens the queue",
                                          identifier: "queue.affordance",
                                          value: DuoVerticalRail.queueValue(hooks.upNext), action: hooks.onQueue)
                    }
                    .axisBehavior(.verticalPreferred)
                    ToolbarItem(placement: .primaryAction) {
                        DuoSleepTimerButton(pause: hooks.pause)
                    }
                    .axisBehavior(.verticalPreferred)
                    ToolbarItem(placement: .bottomBar) {
                        DuoLiveDot(state: hooks.dj.state)
                    }
                    .axisBehavior(.verticalPreferred)
                }
        } else {
            content.toolbarVerticalBehavior(.automatic)
        }
    }
}
#endif
