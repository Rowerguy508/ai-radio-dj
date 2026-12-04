import AeroDJCore
import SwiftUI

// Stations picker on compact width (wireframe 01): station cards on a
// curved arc. UI only. Scrolling moves focus and nothing else; a tap on a card is the
// existing selection (`StationSplitRoot.selection`), which opens the station and never
// starts playback. No station data is read or sent beyond the list it is given.

/// Horizontal arc of station cards. The centred card is full size; neighbours shrink, tilt
/// outward and drop (`StationCarouselArc`). Cards snap to the centre (`.viewAligned`) and a
/// selection haptic plays when the centred card changes. Reduce Motion lays the row flat.
/// Accessibility text sizes get a plain vertical stack of full-width cards instead.
struct StationCarousel: View {
    let stations: [Station]
    /// The split root's selection. Drawn as a ring on that card and the `.isSelected` trait.
    let selectedID: Station.ID?
    /// The window (safe areas and bars included), same reading the toolbar gate uses.
    /// Zero when the caller has not measured it; the column size then decides alone.
    /// Declared before `onSelect` so a trailing-closure call can pass `windowSize:`
    /// (Release archive 47353249959 failed when this property sat after the closure).
    var windowSize: CGSize = .zero
    /// The existing selection path. Called only from a tap on a card.
    let onSelect: (Station.ID) -> Void

    /// The card nearest the centre. Focus only: changing it never selects.
    /// Scene storage, not `@State`: the compact/regular `if` destroys this view.
    @SceneStorage("aerodj.stations.scrollAnchor") private var storedFocus = ""
    @State private var containerWidth: CGFloat = 0
    /// The whole column, safe areas and bars included. Only decides `isOpenDuo`.
    @State private var columnSize: CGSize = .zero

    private var focusBinding: Binding<Station.ID?> {
        Binding(
            get: { storedFocus.isEmpty ? nil : UUID(uuidString: storedFocus) },
            set: { storedFocus = $0?.uuidString ?? "" }
        )
    }
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// System Reduce Motion, or the capture launch flag the UI tests use.
    private var reduceMotion: Bool {
        #if DEBUG
        systemReduceMotion || UserDefaults.standard.bool(forKey: StudioCapture.reduceMotionKey)
        #else
        systemReduceMotion
        #endif
    }

    /// Build 51 (open Duo): clip the card row and snap the centred card. Every iPhone,
    /// portrait or landscape, and every full-screen iPad / iPad Split View, is false and
    /// draws exactly what it did. Uses the window when the column excludes the nav bar.
    private var isOpenDuo: Bool {
        StationCarouselLayout.isOpenDuo(columnWidth: Double(columnSize.width),
                                        columnHeight: Double(columnSize.height),
                                        windowWidth: Double(windowSize.width),
                                        windowHeight: Double(windowSize.height))
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            // No section heading of its own: the split root's morphing "Stations" header is the
            // one heading on this screen (two read as a duplicate, and VoiceOver hit both).
            VStack(alignment: .leading, spacing: 12) {
                if typeSize.isAccessibilitySize {
                    stacked
                } else {
                    arc
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .background(
            FoldedStyle.background
                .ignoresSafeArea()
                // The same backdrop as before; it only also reports the column's full size.
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { size in
                    if size != columnSize { columnSize = size }
                }
        )
        .environment(\.colorScheme, .dark)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    // MARK: Arc

    /// Card width from the container, never a device size: 70 % of the column, 200–300 pt.
    private var cardWidth: CGFloat {
        guard containerWidth > 0 else { return 260 }
        return min(300, max(200, containerWidth * 0.7))
    }

    /// Leading and trailing margin that lets the first and last card reach the centre.
    private var sideMargin: CGFloat {
        guard containerWidth > 0 else { return 16 }
        return max(16, (containerWidth - cardWidth) / 2)
    }

    private var arc: some View {
        // Captured by value: the transition closure is `@Sendable` and must not read `self`.
        let flat = reduceMotion
        let snapsCentre = isOpenDuo
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(stations) { station in
                    StationCarouselCard(station: station, isSelected: station.id == selectedID,
                                        onSelect: onSelect)
                        .frame(width: cardWidth)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            let arc = StationCarouselArc.at(phase: phase.value, reduceMotion: flat,
                                                           snapsCentre: snapsCentre)
                            return content
                                .scaleEffect(arc.scale)
                                .rotationEffect(.degrees(arc.rotationDegrees))
                                .offset(y: arc.yOffset)
                                .opacity(arc.opacity)
                        }
                        .id(station.id)
                }
            }
            .scrollTargetLayout()
            // Room for the dropped, tilted side cards so the scroll view does not clip them.
            .padding(.top, CGFloat(StationCarouselLayout.rowTopPadding))
            .padding(.bottom, CGFloat(StationCarouselLayout.rowBottomPadding))
        }
        .contentMargins(.horizontal, sideMargin, for: .scrollContent)
        // Content margins reach every scroll view inside the modifier, so without this the
        // morphing header's top margin would be added again inside the arc.
        .contentMargins(.vertical, 0, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: focusBinding)
        .scrollClipDisabled()
        // Open Duo only: end the row at its own frame (inside the safe area), so a tilted card
        // never draws or takes taps under the trailing Settings / Shared Items / + bar.
        .modifier(OpenDuoRowClip(enabled: StationCarouselLayout.clipsRow(
            columnWidth: Double(columnSize.width), columnHeight: Double(columnSize.height),
            windowWidth: Double(windowSize.width), windowHeight: Double(windowSize.height))))
        // On the scroll view itself: the split root puts `split.sidebar` on the whole column.
        .accessibilityIdentifier("stations.carousel")
        // Only when focus moves between cards, not when it is first set on appear.
        .sensoryFeedback(.selection, trigger: storedFocus) { old, new in !old.isEmpty && !new.isEmpty }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in containerWidth = width }
            }
        }
        .onAppear {
            #if DEBUG
            if DisplayContinuityLaunch.shouldReset("stations") { storedFocus = "" }
            #endif
            // A fold destroys this carousel. The stored card wins; the selected
            // station is only the default when nothing was scrolled.
            let session = DisplayContinuity.Session(
                selectedStationID: selectedID?.uuidString,
                scrollAnchor: storedFocus.isEmpty ? nil : storedFocus,
                playbackToken: "",
                loadCount: 0
            ).appeared(defaultAnchor: (selectedID ?? stations.first?.id)?.uuidString)
            if let anchor = session.scrollAnchor, anchor != storedFocus { storedFocus = anchor }
        }
        .onChange(of: selectedID) { _, id in
            // A restored selection can arrive after the first render; bring it to the centre.
            guard let id, id.uuidString != storedFocus else { return }
            if flat {
                storedFocus = id.uuidString
            } else {
                withAnimation(.snappy) { storedFocus = id.uuidString }
            }
        }
    }

    // MARK: Accessibility sizes

    private var stacked: some View {
        VStack(spacing: 12) {
            ForEach(stations) { station in
                StationCarouselCard(station: station, isSelected: station.id == selectedID,
                                    onSelect: onSelect)
            }
        }
        .padding(.horizontal, 16)
    }
}

/// Build 51: the open Duo's card row stops at its frame. Off (every iPhone) returns the
/// row untouched, so the phone keeps `scrollClipDisabled` and draws edge to edge as before.
private struct OpenDuoRowClip: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .clipShape(Rectangle())
                .contentShape(Rectangle())
        } else {
            content
        }
    }
}

/// One station: art block, name and vibe line on dark glass, with a white ring when selected.
/// Colour comes only from the generated station art.
struct StationCarouselCard: View {
    let station: Station
    let isSelected: Bool
    let onSelect: (Station.ID) -> Void

    private static let radius: CGFloat = 24
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
    }

    private var ref: StationRef { StationRef(id: station.id.uuidString, name: station.name) }

    var body: some View {
        Button {
            onSelect(station.id)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                art
                VStack(alignment: .leading, spacing: 4) {
                    Text(station.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let description = station.description, !description.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "mic")
                                .accessibilityHidden(true)
                            Text(description)
                                .lineLimit(2)
                        }
                        .font(.subheadline)
                        .foregroundStyle(FoldedStyle.secondaryInk)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foldedGlass(shape)
            .overlay {
                if isSelected {
                    shape.strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(station.openHint)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("stations.card.\(station.id.uuidString)")
    }

    private var art: some View {
        // Square art, sized by the card's own width (no device size).
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    StationArtwork(style: .station(ref), size: max(1, min(geo.size.width, geo.size.height)))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(FoldedStyle.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        [station.name, station.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

#if DEBUG
#Preview("Carousel, nothing selected") {
    NavigationStack {
        StationCarousel(stations: Station.defaultStations, selectedID: nil, onSelect: { _ in })
            .navigationTitle(AppName.display)
    }
}

#Preview("Carousel, Late Night selected") {
    NavigationStack {
        StationCarousel(stations: Station.defaultStations + StationCarouselPreview.extra,
                        selectedID: Station.lateNightID, onSelect: { _ in })
            .navigationTitle(AppName.display)
    }
}

#Preview("Carousel, accessibility text") {
    NavigationStack {
        StationCarousel(stations: Station.defaultStations, selectedID: Station.morningCalmID, onSelect: { _ in })
            .navigationTitle(AppName.display)
    }
    .dynamicTypeSize(.accessibility2)
}

private enum StationCarouselPreview {
    static let extra: [Station] = [
        Station(id: UUID(uuidString: "9E4C3D32-6071-4C8D-AE1F-2A3B4C5D6E7F")!,
                name: "Sunday Paper", description: "Bright, chatty, a little nosy"),
        Station(id: UUID(uuidString: "AF5D4E43-7182-4D9E-BF20-3B4C5D6E7F80")!,
                name: "Deep Focus", description: "Says almost nothing"),
    ]
}
#endif
