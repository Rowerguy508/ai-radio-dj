import AeroDJCore
import os
import SwiftUI

/// The playing screen: one `GeometryReader` decides compact (closed Duo) or Studio (open
/// Duo) through `DisplayContinuity.layout`, the same function the folded player uses.
/// Size class gates the Studio. Folding changes that class and the container. Nothing
/// here creates or restarts playback: the session is app-scoped (`AppDependencies.playback`)
/// and arrives as a snapshot plus actions.
///
/// State that must survive folding lives here, above the switch: the workspace segment
/// (`@SceneStorage`, so it also survives scene restoration), the player scroll anchor,
/// the opened station, the playback token, the search text and whether the compact
/// workspace sheet is open. Unfolding with that sheet open moves its content into
/// Zone B on the same segment. The layout `switch` does not own any of that state,
/// and nothing is keyed on the size class with `.id`.
struct PlayingScreen: View {
    let station: StationRef
    let access: PlaybackAccess
    let snapshot: PlaybackSnapshot
    let actions: PlaybackActions
    let search: MusicSearch?
    let studio: StudioPresentationModel
    let isTestStation: Bool
    /// Capture/fixture progress only for now. Live stays nil until Atlas's read-only
    /// playbackTime/currentDuration can be polled (do not reference them here yet).
    var timeSource: PlaybackTimeSource? = nil
    /// Duo station dial. Empty keeps the player as it was.
    var stationStops: [DuoStationSwitch.Stop] = []
    /// The list's station-open action. The dial calls this and nothing else.
    var onOpenStation: ((String) async -> Void)? = nil

    @SceneStorage("aerodj.studio.segment") private var segment: WorkspaceSegment = .queue
    /// Survives the compact / Studio switch and a scene restore. Not `.id`'d on the size class.
    @SceneStorage("aerodj.player.scrollAnchor") private var storedScrollAnchor = ""
    /// Capture readouts only. Debug: the only reader is `StudioCapture`, so Release
    /// must not write the opened station or `transport|track` into scene storage.
    #if DEBUG
    @SceneStorage("aerodj.continuity.station") private var continuityStation = ""
    @SceneStorage("aerodj.continuity.playback") private var continuityPlayback = ""
    /// The scroll guard's phase, for the continuity test's adoption wait.
    @SceneStorage("aerodj.continuity.anchorPhase") private var continuityAnchorPhase = ""
    #endif
    @State private var showWorkspace = false
    /// Collapse on the unfolded rail shows the centred column. The container size stays,
    /// and nothing starts or stops. A real fold clears it.
    #if DEBUG
    /// Collapsed-rail captures set this before the screen is created (`StudioCaptureCollapse`).
    @State private var duoCollapsed = StudioCaptureCollapse.initial
    #else
    @State private var duoCollapsed = false
    #endif
    /// Lives above the placement switch. Each scroller names itself, so a fold
    /// arms the machine on the first `scrollPosition` write, with no clock.
    @State private var scrollAnchorMachine = DisplayContinuity.ScrollAnchorMachine()
    /// One search session above the compact/Studio switch so a fold cannot wipe results.
    @StateObject private var studioSearch = StudioSearchModel()
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    /// System Reduce Motion, or the capture launch flag. The system value is read-only,
    /// so a UI test turns the same paths on with `-AeroDJReduceMotion YES`.
    private var reduceMotion: Bool {
        #if DEBUG
        systemReduceMotion || UserDefaults.standard.bool(forKey: StudioCapture.reduceMotionKey)
        #else
        systemReduceMotion
        #endif
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Set by the split host. Nil keeps the phone and the centred column as they are.
    @Environment(\.splitBarEdge) private var splitBarEdge
    /// The split container, set by the capture. Nil on a phone, so the reader is unchanged.
    @Environment(\.splitMeasure) private var splitMeasure
    /// Build 58 follow-up: the window's trailing-only system inset (the closed Duo's status
    /// column), measured at the window root. 0 on every iPhone and simulator window.
    @Environment(\.trailingSystemInset) private var rootTrailingSystemInset
    /// Continuity v2 (-Nova, owner: the closed rail tucks under the status bar like the open
    /// Duo): the same trailing-only inset rule, measured on this screen's own window edge
    /// (`TrailingSystemColumnProbe`). On build 61 the closed Duo's rail sat beside the status
    /// cluster, not under it (owner shot 1), so the root value did not reach this screen there.
    /// 0 on every iPhone (no inset, or insets on both sides) and every simulator window.
    @State private var measuredTrailingSystemInset: Double = 0

    /// What the player and this screen's bar rules read: the root's value, or this screen's own
    /// measurement when the root's did not arrive. Both 0 on iPhone, so iPhone is unchanged.
    private var trailingSystemInset: Double {
        max(rootTrailingSystemInset, measuredTrailingSystemInset)
    }
    @Namespace private var bleedArt

    private var morphNamespace: Namespace.ID? {
        // UI tests read frames on Zone A. A live matched-geometry effect keeps that
        // query from settling, so capture runs skip the morph. The app still animates it.
        if reduceMotion || ProcessInfo.processInfo.environment["STUDIO_SCREENSHOT_DIR"] != nil { return nil }
        return bleedArt
    }

    /// Container the split host measured. Nil unless that host is adapting, so a phone
    /// keeps the GeometryReader's own size.
    private var splitCanvas: CGSize? {
        guard splitBarEdge != nil, let splitMeasure else { return nil }
        return CGSize(width: splitMeasure.containerWidth, height: splitMeasure.containerHeight)
    }

    private var scrollAnchorStored: Binding<String?> {
        Binding(
            get: { storedScrollAnchor.isEmpty ? nil : storedScrollAnchor },
            set: { storedScrollAnchor = $0 ?? "" }
        )
    }

    private var scrollHandle: PlayerScrollAnchorHandle {
        PlayerScrollAnchorHandle(stored: scrollAnchorStored, machine: $scrollAnchorMachine)
    }

    #if DEBUG
    /// `transport|track`. Only the debug capture reads this; Release does not store it.
    private var playbackToken: String {
        DisplayContinuity.playbackToken(transport: snapshot.transport, trackID: snapshot.nowPlaying?.id)
    }
    #endif

    var body: some View {
        GeometryReader { geo in
            let canvas = splitCanvas
            let width = canvas.map { Double($0.width) } ?? Double(geo.size.width)
            let height = canvas?.height ?? geo.size.height
            // Build 51 (-Atlas): the gate reads the window-tall container, not the reader under
            // the navigation bar, so the open Duo's 820 × 640 landscape window is the rail.
            // Drawing still uses the reader (`height`).
            let routeHeight = canvas?.height ?? CGFloat(FoldedColumnLayout.routingHeight(
                readerHeight: Double(geo.size.height),
                safeAreaTop: Double(geo.safeAreaInsets.top),
                safeAreaBottom: Double(geo.safeAreaInsets.bottom),
                readerMinX: Double(geo.frame(in: .global).minX),
                readerMinY: Double(geo.frame(in: .global).minY)))
            let decision = resolvedLayout(containerWidth: width, containerHeight: Double(routeHeight))
            let mode = DisplayContinuity.screenMode(decision)
            layout(mode: mode, width: width, height: height, routeHeight: routeHeight, barEdge: splitBarEdge)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: mode)
                // Release-safe (#542): one line each time the chosen layout changes, never per
                // body pass. Size class, container points and the layout name only.
                .onChange(of: decision, initial: true) { _, chosen in
                    PlayingLayoutLog.chose(chosen, sizeClass: horizontalSizeClass,
                                           width: width, height: Double(routeHeight))
                }
            // Open-Duo Stations' rail (Queue, Tune, Connections): open the workspace on that
            // segment, as `openQueue` / `openTune` / `openConnections` do. Nil everywhere else.
            .onAppear {
                if let requested = PlayerWorkspaceRequest.take() {
                    segment = requested
                    if mode == .compact { showWorkspace = true }
                }
            }
            #if DEBUG
            .onAppear {
                if splitCanvas != nil {
                    SplitPlayerGeoLog.once(proposed: geo.size, container: splitCanvas!)
                }
                // A UI test launch clears a scroll anchor left by the previous test.
                // Later appears of this screen (a fold that rebuilds it) do not clear.
                if DisplayContinuityLaunch.shouldReset("player-scroll") {
                    storedScrollAnchor = ""
                }
                // #460: a collapsed-rail capture frame opens with Collapse tapped.
                // Stay true until Show rail, so a rebuild of this screen (the stack
                // settling, the status-column inset taking effect) does not lose Collapse.
                if StudioCaptureCollapse.initial {
                    duoCollapsed = true
                }
                if let initial = StudioCaptureSegment.initial {
                    segment = initial
                    StudioCaptureSegment.initial = nil
                    // Closed: the workspace is a sheet, so open it on that segment.
                    // Queue stays on the closed player. Tune and Connections open the sheet.
                    if mode == .compact, initial != .queue { showWorkspace = true }
                }
                // Keep the preview type in the Debug binary. Nothing reads it.
                _ = PlayingScreenPreviewLoader.self
            }
            #endif
            .onChange(of: mode) { _, newMode in
                // The compact sheet's content moves into Zone B on the same segment.
                // This must not search or play, and it must not clear the scroll anchor:
                // folding only changes which column is visible.
                if newMode != .compact { showWorkspace = false }
            }
            #if DEBUG
            .onChange(of: station.id, initial: true) { _, id in
                continuityStation = id
            }
            .onChange(of: playbackToken, initial: true) { _, token in
                continuityPlayback = token
            }
            .onChange(of: scrollAnchorMachine.phaseName, initial: true) { _, name in
                continuityAnchorPhase = name
            }
            #endif
        }
        .overlay(alignment: .topLeading) {
            // In front of the player, not in a background layer a pushed column can drop.
            // One element: the selection test counts identifiers that start with this prefix.
            ZStack(alignment: .topLeading) {
                if isTestStation {
                    Text("Studio")
                        .font(.system(size: 1))
                        .frame(width: 4, height: 4)
                        .accessibilityElement()
                        .accessibilityIdentifier(studioIdentity)
                        .accessibilityLabel("Studio")
                }
                if reduceMotion {
                    Text("Reduce Motion")
                        .font(.system(size: 1))
                        .opacity(0.02)
                        .accessibilityIdentifier("motion.reduced")
                        .accessibilityLabel("Reduce Motion")
                }
            }
            .allowsHitTesting(false)
        }
        .transaction(value: reduceMotion) { transaction in
            // Only when Reduce Motion is on. An unconditional transaction here was
            // swallowing the station-list → Studio push animation.
            if reduceMotion { transaction.disablesAnimations = true }
        }
        .background(Color(.systemBackground))
        .environment(\.artStation, currentStation)
        // #454: Try again on a failed station start (the placeholder reads it).
        .environment(\.stationStart, studio.stationStart)
        // #465 item 3: the hinge-detected tent pose swaps in the radio face. No hinge: unchanged.
        .modifier(TentPoseGate(player: tentPlayer))
        .sheet(isPresented: $showWorkspace) {
            NavigationStack {
                WorkspaceView(studio: studio, content: content, snapshot: snapshot, actions: actions,
                              search: search, studioSearch: studioSearch, segment: $segment,
                              onClose: { showWorkspace = false },
                              outerHorizontalInset: StudioLayoutMetrics.edgeInset)
                    .environment(\.artStation, currentStation)
                    .padding(.horizontal, CGFloat(StudioLayoutMetrics.edgeInset))
                    .navigationTitle(heading.header.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showWorkspace = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        // Continuity v2 (-Nova): this screen's own trailing system column (see
        // `measuredTrailingSystemInset`). Nothing is drawn; 0 on iPhone and every simulator.
        .modifier(TrailingSystemColumnProbe(value: $measuredTrailingSystemInset))
    }

    /// Each branch sets its own navigation bar. Studio keeps `stationToolbar` with the opened
    /// station, never the playing one: build 9 kept "Morning Calm" there after the owner opened
    /// Late Night, so the next song tap looked like a station jump. Folded uses `foldedToolbar`
    /// (back + ⋯) and names the same opened station in its bottom chip.
    @ViewBuilder
    private func layout(mode: StudioLayoutMode, width: Double, height: CGFloat, routeHeight: CGFloat,
                        barEdge: SplitViewLayout.BarEdge?) -> some View {
        switch mode {
        case .compact:
            // Folded redesign (wireframe 08): back + ⋯ in the bar, the station chip below.
            // iPhone landscape stays the centred column. Only a wide-and-tall container
            // (the unfolded Duo) moves the controls to the right.
            let placement = DisplayContinuity.layout(
                hasRegularWidth: horizontalSizeClass == .regular,
                containerWidth: width,
                containerHeight: Double(routeHeight),
                accessibilityTextSize: typeSize.isAccessibilitySize,
                isPhoneIdiom: DeviceIdiom.isPhone
            ).controlPlacement ?? .phoneBottom
            // Build 51 (-Atlas): the Stations sidebar open on the open Duo leaves a regular,
            // window-tall detail too narrow for the two halves. It keeps the rail: the centred
            // column beside it (`FoldedColumnLayout.usesRailColumn`). Not in a split host.
            let railColumn = splitCanvas == nil && placement != .duoHorizontal
                && FoldedColumnLayout.usesRailColumn(hasRegularWidth: horizontalSizeClass == .regular,
                                                     containerWidth: width,
                                                     containerHeight: Double(routeHeight))
            // The 01-folded reskin draws back and ⋯ itself. FoldedPlayer.body picks its body
            // with the same rule (FoldedOuterLayout.usesOuterReskin: phone width and a track,
            // never height), so the bar and the body cannot disagree. #434: Idle and Starting
            // are in the folded player too (`FoldedOuterLayout.reskinShows`).
            let showsTrack = FoldedOuterLayout.reskinShows(content)
            // A split host draws FoldedPlayer.splitMeasured, which has no reskin, so it keeps the bar.
            // #574 rework (owner: no compact player on the Duo's landscape split): the 320 / 410 /
            // 500 × 640 slices are the exception. splitMeasured draws the reskin's Rail D there
            // (`SplitViewLayout.keepsRailD`, with a track), so back and ⋯ move in as on the phone.
            let splitKeepsRailD = showsTrack && splitCanvas != nil && splitMeasure.map {
                SplitViewLayout.keepsRailD(containerWidth: $0.containerWidth, containerHeight: $0.containerHeight,
                                           leadingInset: $0.leading, trailingInset: $0.trailing)
            } == true
            // Continuity v2 (-Nova, owner b61 shot 2): the closed Duo sideways draws the reskin too
            // (`FoldedOuterLayout.usesOuterLandscape`, the same rule FoldedPlayer.phoneBody uses),
            // so its Back replaces the system one. iPhone landscape: trailing inset 0, false.
            let usesOuterLandscape = splitCanvas == nil && !railColumn
                && FoldedOuterLayout.usesOuterLandscape(placement: placement,
                                                        trailingSystemInset: trailingSystemInset,
                                                        showsTrack: showsTrack)
            let usesOuterReskin = splitKeepsRailD || usesOuterLandscape || (splitCanvas == nil && !railColumn
                && FoldedOuterLayout.usesOuterReskin(containerWidth: width, showsTrack: showsTrack))
            let hasRail = placement == .duoHorizontal || railColumn
            let showsRail = hasRail && !duoCollapsed
            let movesMoreIntoThePlayer = placement != .phoneBottom || usesOuterReskin || railColumn
            let openConnections = { segment = .connections; showWorkspace = true }
            let openQueue = { segment = .queue; showWorkspace = true }
            let openTune = { segment = .tune; showWorkspace = true }
            // #542: the two-pane arrangement (ArrangementListenPlayer) is no longer routed.
            // Every wide-and-tall container, at either size class, is this FoldedPlayer with
            // the rail (2.0 design). An adapting split keeps FoldedPlayer as before.
            FoldedPlayer(station: currentStation, heading: heading, isTestStation: isTestStation,
                         content: content, snapshot: snapshot, actions: actions, dj: dj,
                         search: search, studioSearch: studioSearch, timeSource: timeSource,
                         artworkNamespace: morphNamespace, speechLevel: studio.dj,
                         moreMenu: movesMoreIntoThePlayer
                            ? FoldedMoreMenuItems(reviewCount: dj.reviewCount, onConnections: openConnections)
                            : nil,
                         onQueue: openQueue,
                         onTune: openTune,
                         onReview: { segment = .connections; showWorkspace = true },
                         showsUnfoldedRail: showsRail,
                         onCollapseRail: { duoCollapsed = true },
                         onExpandRail: hasRail ? {
                            #if DEBUG
                            StudioCaptureCollapse.initial = false
                            #endif
                            duoCollapsed = false
                         } : nil,
                         railColumn: railColumn,
                         placementSize: splitCanvas == nil ? CGSize(width: width, height: routeHeight) : nil,
                         stationStops: stationStops,
                         onOpenStation: onOpenStation,
                         splitBarEdge: barEdge,
                         layoutSize: splitCanvas,
                         splitHost: splitCanvas == nil ? nil : splitMeasure,
                         scrollHandle: scrollHandle)
                // Continuity v2: the player and its rails read the same value as the bar rule above.
                .environment(\.trailingSystemInset, trailingSystemInset)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("layout.compact")
                .foldedToolbar(heading.header, reviewCount: dj.reviewCount,
                               showsMore: !movesMoreIntoThePlayer,
                               hidesSystemBack: showsRail || usesOuterReskin,
                               onConnections: openConnections,
                               systemRail: showsRail ? DuoRailHooks(
                                    dj: dj, reviewCount: dj.reviewCount, upNext: snapshot.upNext,
                                    onConnections: openConnections, onQueue: openQueue, onTune: openTune,
                                    onCollapse: { duoCollapsed = true }, pause: { actions.pause() },
                                    transport: snapshot.transport, startTimedOut: snapshot.startTimedOut,
                                    showsTransport: content.showsTransport,
                                    cancelStart: { actions.cancelStart() },
                                    resume: { await actions.resume() },
                                    skip: { await actions.skip() }) : nil,
                               keepSystemVerticalBar: placement == .duoHorizontal,
                               barEdge: barEdge)
                .onChange(of: placement) { _, new in
                    // Collapse applies to the unfolded-Duo rail: `.duoHorizontal` or the
                    // regular-width rail column. A sidebar or a slightly shorter landscape
                    // window still has that rail (#460); only leaving both clears Collapse.
                    let keepsRail = new == .duoHorizontal
                        || FoldedColumnLayout.usesRailColumn(
                            hasRegularWidth: horizontalSizeClass == .regular,
                            containerWidth: width,
                            containerHeight: Double(routeHeight))
                    if !keepsRail { duoCollapsed = false }
                }
        case .studio:
            if let widths = StudioZoneWidths.allocatePanes(containerWidth: width) {
                StudioLayout(widths: widths, containerHeight: height,
                             zoneA: zoneA(),
                             workspace: workspace)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("layout.studio")
                    .stationToolbar(heading.header, isTestStation: isTestStation)
            }
        case .studioStacked:
            StudioStackedLayout(zoneA: zoneA(usesParentScroll: true), workspace: workspace)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("layout.studioStacked")
                .stationToolbar(heading.header, isTestStation: isTestStation)
        }
    }

    /// Only a regular width class can open the Studio; compact or no size class (nil)
    /// collapses to Listen. Otherwise the existing width rule decides Studio vs the stacked
    /// accessibility layout. No device size is named here. The same `DisplayContinuity.layout`
    /// call the folded player makes. Since #542 height is an input: a wide-and-tall container
    /// is the rail layout at either size class, and accessibility sizes keep the stacked Studio.
    private func resolvedLayout(containerWidth: Double, containerHeight: Double) -> DisplayContinuity.Layout {
        DisplayContinuity.layout(hasRegularWidth: horizontalSizeClass == .regular,
                                 containerWidth: containerWidth,
                                 containerHeight: containerHeight,
                                 accessibilityTextSize: typeSize.isAccessibilitySize,
                                 isPhoneIdiom: DeviceIdiom.isPhone)
    }

    private var studioIdentity: String {
        "studio.model.\(String(describing: ObjectIdentifier(studio)))"
    }

    /// Header = the opened station. `currentStation` labels the now-playing track only.
    private var heading: StationHeading { StationHeading(opened: station, playing: snapshot.station) }
    private var currentStation: StationRef { heading.nowPlaying }

    /// Saved genres and moods: identity only. Song picking doesn't use them yet.
    private var soundTags: [String] {
        let active = studio.station.active
        return Array((active.genres + active.moods).prefix(4))
    }

    /// #454: a station row tap shows that station's start state (Starting / Couldn't start /
    /// can't start yet) here, never the empty search screen.
    private var content: NowPlayingContent {
        let start = StationStartStatus.shown(studio.stationStart.state, openedStationID: station.id,
                                             nowPlaying: snapshot.nowPlaying)
        return NowPlayingContent.resolve(access: access, snapshot: snapshot, start: start)
    }

    /// DJ activity comes only from the Studio model (`studio.djState`), which the player
    /// feeds from real audio callbacks. `PlaybackSnapshot.dj` is not used, and no caption
    /// is shown: the contract exposes no clip text.
    private var dj: DJStatusPresentation { DJStatusPresentation(state: studio.djState) }

    private func zoneA(usesParentScroll: Bool = false) -> NowPlayingPanel {
        NowPlayingPanel(station: currentStation, content: content, snapshot: snapshot,
                        actions: actions, dj: dj, soundTags: soundTags,
                        studioSearch: studioSearch, timeSource: timeSource,
                        showsUpNext: segment != .queue,
                        artworkNamespace: morphNamespace,
                        extendsUnderSafeArea: false, usesParentScroll: usesParentScroll,
                        onQueue: { segment = .queue }, onTune: { segment = .tune },
                        onReview: { segment = .connections })
    }

    private var workspace: WorkspaceView {
        WorkspaceView(studio: studio, content: content, snapshot: snapshot, actions: actions,
                      search: access == .authorized ? search : nil,
                      studioSearch: studioSearch, segment: $segment)
    }

    /// The tent face (#465 item 3). Same values and sheet actions as the folded player.
    private var tentPlayer: TentPosePlayer {
        TentPosePlayer(station: currentStation, heading: heading, content: content, snapshot: snapshot,
                       actions: actions, dj: dj, speechLevel: studio.dj,
                       stationStops: stationStops, onOpenStation: onOpenStation,
                       onQueue: { segment = .queue; showWorkspace = true },
                       onTune: { segment = .tune; showWorkspace = true })
    }
}

/// The search field's only stored value. Not `@SceneStorage`, which pushes a stale
/// string back into the field while the next characters are still being typed.
enum SearchText {
    static let key = "aerodj.studio.search"
    static var stored: String {
        get { UserDefaults.standard.string(forKey: key) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// The playing screen's layout choice (#542). Release-safe: the size class, the container
/// size in points and the layout name. No station, track, or other user content.
enum PlayingLayoutLog {
    private static let log = Logger(subsystem: "com.aerodj.app", category: "layout")

    static func chose(_ layout: DisplayContinuity.Layout, sizeClass: UserInterfaceSizeClass?,
                      width: Double, height: Double) {
        let sizeClassName: String
        switch sizeClass {
        case .regular: sizeClassName = "regular"
        case .compact: sizeClassName = "compact"
        default: sizeClassName = "none"
        }
        let name = DisplayContinuity.logName(layout)
        let size = String(format: "%.0fx%.0f", width, height)
        log.notice("playing layout \(name, privacy: .public) size class \(sizeClassName, privacy: .public) container \(size, privacy: .public)")
    }
}

#if DEBUG
/// One line from the split capture: the reader size that was choosing the centred
/// column, and the container size the player uses instead.
@MainActor
enum SplitPlayerGeoLog {
    private static var logged = false

    static func once(proposed: CGSize, container: CGSize) {
        guard !logged else { return }
        logged = true
        print(String(format: "split-player geo.size %.1f x %.1f container %.1f x %.1f",
                     proposed.width, proposed.height, container.width, container.height))
    }
}

#Preview("Playing screen") {
    PlayingScreenPreviewLoader()
}

struct PlayingScreenPreviewLoader: View {
    @State private var studio: StudioPresentationModel?

    var body: some View {
        Group {
            if let studio {
                PlayingScreen(station: PlaybackFixtures.station, access: .authorized,
                              snapshot: PlaybackFixtures.playing, actions: .preview, search: nil,
                              studio: studio, isTestStation: true)
            } else {
                ProgressView()
            }
        }
        .task { studio = await StudioPresentationModel.preview() }
    }
}
#endif

/// Continuity v2 (-Nova): the window's trailing-only system inset at this view, read by a clear
/// layer that extends under the safe area (so its proxy sees the insets the content sits inside).
/// `DuoStationsLayout.trailingSystemInset`: the trailing inset when the leading one is about 0,
/// otherwise 0, so iPhone landscape (insets on both sides) and portrait (none) read 0. Draws
/// nothing and takes no touches; the value only changes when the window's insets do.
struct TrailingSystemColumnProbe: ViewModifier {
    @Binding var value: Double

    func body(content: Content) -> some View {
        content.background {
            Color.clear
                .ignoresSafeArea()
                .onGeometryChange(for: Double.self) { proxy in
                    DuoStationsLayout.trailingSystemInset(leading: Double(proxy.safeAreaInsets.leading),
                                                          trailing: Double(proxy.safeAreaInsets.trailing))
                } action: { inset in
                    if inset != value { value = inset }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
