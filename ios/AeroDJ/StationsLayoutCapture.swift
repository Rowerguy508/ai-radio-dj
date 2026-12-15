#if DEBUG
import AeroDJCore
import SwiftUI

/// Open-Duo Stations (owner, 2026-11-17) Studio captures: each design (A tile grid, B Daytime /
/// After dark, C featured + Switch to) on the open Duo in the book pose (820 × 640, fold band
/// 396…424 forced as in `RailDCaptureContainer`) and upright (640 × 820), drawn by the real
/// `StationSplitRoot` with a fixed playing snapshot; plus Settings > Stations layout at iPhone
/// size (390 × 844) and on the Duo (640 × 820). Debug only, test station only, behind
/// `-AeroDJStudioCapture YES` like `AppWideCaptureScenario`. Fictional stations, shows, hosts
/// and songs only. Nothing here plays: no `onUserOpenedStation`, no actions wired. -Nova
enum StationsLayoutCaptureScenario: String, CaseIterable {
    case stationsLayoutABook
    case stationsLayoutAPortrait
    case stationsLayoutBBook
    case stationsLayoutBPortrait
    case stationsLayoutCBook
    case stationsLayoutCPortrait
    case stationsLayoutSettingsPhone
    case stationsLayoutSettingsDuo
    /// Build 54 (-Nova): A at the regular width class, as the device reports it. The device
    /// window from the owner's @3x shots (951 × 669, no fold override, then with one), and the
    /// sim bands (820 × 640 book, 640 × 820 upright).
    case stationsLayoutARegularDevice
    case stationsLayoutARegularDeviceFold
    case stationsLayoutABookRegular
    case stationsLayoutAPortraitRegular
    /// #507 rest (-Nova): A in the book pose with the fold the system reports, its margins
    /// included: wider than the centred band and off the centre (352…416 at 820 × 640).
    case stationsLayoutABookReportedFold
    /// Continuity v2 (-Nova, owner b61 shot 5): Stations on the closed Duo turned sideways
    /// (678 × 466 pt, compact) with the trailing status column the device reserves (84 pt, as
    /// `RailDCaptureContainer.closedLandscapeStatusColumnWidth`): the phone carousel, its cards
    /// capped to the height under the title.
    case stationsLayoutClosedLandscape

    static func requested(defaults: UserDefaults = .standard) -> StationsLayoutCaptureScenario? {
        defaults.string(forKey: StudioCapture.scenarioKey).flatMap(Self.init(rawValue:))
    }

    var style: StationsLayoutStyle? {
        switch self {
        case .stationsLayoutABook, .stationsLayoutAPortrait, .stationsLayoutABookReportedFold: .tiles
        case .stationsLayoutClosedLandscape: .tiles
        case .stationsLayoutARegularDevice, .stationsLayoutARegularDeviceFold,
             .stationsLayoutABookRegular, .stationsLayoutAPortraitRegular: .tiles
        case .stationsLayoutBBook, .stationsLayoutBPortrait: .editorial
        case .stationsLayoutCBook, .stationsLayoutCPortrait: .featured
        case .stationsLayoutSettingsPhone, .stationsLayoutSettingsDuo: nil
        }
    }

    /// Forces the hinge and a centred fold band (`FoldPoseOverride`).
    var isBook: Bool {
        self == .stationsLayoutABook || self == .stationsLayoutBBook || self == .stationsLayoutCBook
            || self == .stationsLayoutARegularDeviceFold || self == .stationsLayoutABookRegular
            || self == .stationsLayoutABookReportedFold
    }

    /// The width class the device reports on the open Duo (build 54). The others force compact.
    var isRegular: Bool {
        switch self {
        case .stationsLayoutARegularDevice, .stationsLayoutARegularDeviceFold,
             .stationsLayoutABookRegular, .stationsLayoutAPortraitRegular: true
        default: false
        }
    }

    /// The open Duo window measured from the owner's build 54 shots (2853 × 2007 px at @3x).
    static let deviceWindowSize = CGSize(width: 951, height: 669)

    /// #507 rest: the reported fold's band (`stationsLayoutABookReportedFold`), container points.
    static let reportedFoldBand = FoldAwareness.Division(minX: 352, minY: 0, width: 64, height: 640, isActive: true)

    /// A centred 28 pt band for this container: 396…424 at 820 pt (`RailDCaptureContainer.foldBand`).
    /// `stationsLayoutABookReportedFold` forces `reportedFoldBand` instead.
    var foldBand: FoldAwareness.Division {
        if self == .stationsLayoutABookReportedFold { return Self.reportedFoldBand }
        let width = Double(size.width)
        let band = FoldedColumnLayout.duoFoldGutter
        return FoldAwareness.Division(minX: (width - band) / 2, minY: 0, width: band,
                                      height: Double(size.height), isActive: true)
    }

    var size: CGSize {
        switch self {
        case .stationsLayoutSettingsPhone: CGSize(width: 390, height: 844)
        case .stationsLayoutClosedLandscape: RailDCaptureContainer.closedLandscapeSize
        case .stationsLayoutSettingsDuo: StudioCapture.duoWideContainerSize
        case .stationsLayoutARegularDevice, .stationsLayoutARegularDeviceFold: Self.deviceWindowSize
        case .stationsLayoutABookRegular: StudioCapture.duoTentContainerSize
        case .stationsLayoutAPortraitRegular: StudioCapture.duoWideContainerSize
        default: isBook ? StudioCapture.duoTentContainerSize : StudioCapture.duoWideContainerSize
        }
    }
}

/// Fictional stations for the captures (the mock's eight). UI tests find a station by its name
/// in the label.
///
/// Build 56 (-Nova): fixed ids. A tile's colour is the station's own palette, seeded by its id
/// (`StationArtStyle.station`, FNV-1a, stable across launches), and these ids used to be fresh
/// `UUID()`s every launch, so each shot drew a different palette (Morning Calm green in one
/// 951 × 669 shot, purple in the next). The fresh ids also kept an earlier run's stored station
/// (`@SceneStorage`) from restoring and pushing a player over the screen; `noRestoreID` keeps
/// that guarantee with fixed ids (see `StationsLayoutCaptureView`).
enum StationsLayoutFixtures {
    struct Entry {
        let station: Station
        let daypart: DuoStationsLayout.Daypart
    }

    private static let ids: [UUID] = [
        "5A7E1A70-0000-4000-8000-000000000001", "5A7E1A70-0000-4000-8000-000000000002",
        "5A7E1A70-0000-4000-8000-000000000003", "5A7E1A70-0000-4000-8000-000000000004",
        "5A7E1A70-0000-4000-8000-000000000005", "5A7E1A70-0000-4000-8000-000000000006",
        "5A7E1A70-0000-4000-8000-000000000007", "5A7E1A70-0000-4000-8000-000000000008",
    ].map { UUID(uuidString: $0)! }

    static func id(_ n: Int) -> UUID { ids[n - 1] }

    /// Debug restore id (`-AeroDJRestoreStationID`, read by `StationSplitRoot.storedStationRaw`)
    /// registered for these captures: a valid id that is no fixture station, so the split never
    /// restores a stored station here, whatever an earlier run stored. A tap still opens one.
    static let noRestoreID = "5A7E1A70-0000-4000-8000-000000000000"

    static let entries: [Entry] = [
        Entry(station: Station(id: id(1), name: "Morning Calm", description: "The Slow Start · with Ada"), daypart: .daytime),
        Entry(station: Station(id: id(2), name: "Sunday Slow", description: "Porch Light · with June"), daypart: .daytime),
        Entry(station: Station(id: id(3), name: "Deep Focus", description: "Quiet Desk · with Sol"), daypart: .daytime),
        Entry(station: Station(id: id(4), name: "Café Hours", description: "Corner Table · with Lou"), daypart: .daytime),
        Entry(station: Station(id: id(5), name: "Late Night", description: "After Hours · with Theo"), daypart: .afterDark),
        Entry(station: Station(id: id(6), name: "Night Drive", description: "Open Road · with Mara"), daypart: .afterDark),
        Entry(station: Station(id: id(7), name: "Coastal Hours", description: "Low Tide · with Rafa"), daypart: .afterDark),
        Entry(station: Station(id: id(8), name: "Rainy Window", description: "Grey Skies · with Nell"), daypart: .afterDark),
    ]

    static var stations: [Station] { entries.map(\.station) }

    /// Morning Calm playing "Tidewater" by Lumen Harbor (fictional).
    static var snapshot: PlaybackSnapshot {
        let playing = entries[0].station
        return PlaybackSnapshot(station: StationRef(id: playing.id.uuidString, name: playing.name),
                                nowPlaying: TrackInfo(id: "fixture-tidewater", title: "Tidewater", artistName: "Lumen Harbor"),
                                upNext: [TrackInfo(id: "fixture-saltlines", title: "Salt Lines", artistName: "Paper Lanterns")],
                                transport: .playing, canSeek: true)
    }

    static func daypart(_ station: Station) -> DuoStationsLayout.Daypart? {
        entries.first { $0.station.id == station.id }?.daypart
    }
}

struct StationsLayoutCaptureView: View {
    let scenario: StationsLayoutCaptureScenario

    /// The Settings shots start from the default (A): an earlier run's tap must not show.
    @State private var ready = false

    var body: some View {
        let size = scenario.size
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack {
            Color(white: 0.14).ignoresSafeArea().accessibilityHidden(true)
            if ready {
                screen
                    .environment(\.horizontalSizeClass, scenario.isRegular ? .regular : .compact)
                    .environment(\.foldPoseOverride, scenario.isBook
                                 ? FoldPoseOverride(hinge: .init(status: .partiallyOpen, angleDegrees: 150),
                                                    divisions: [scenario.foldBand])
                                 : nil)
                    .frame(width: size.width, height: size.height)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1).allowsHitTesting(false) }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("capture.stationsLayoutContainer")
            } else {
                Text("Loading studio capture").accessibilityIdentifier("capture.loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(UserDefaults.standard.bool(forKey: StudioCapture.darkKey) ? .dark : nil)
        .onAppear {
            if scenario.style == nil {
                UserDefaults.standard.removeObject(forKey: StationsLayoutStyle.defaultsKey)
            }
            // Before the split exists: fixed fixture ids must never be restored from an earlier
            // run. The registration domain only, never written to disk; a launch argument still wins.
            UserDefaults.standard.register(defaults: ["AeroDJRestoreStationID": StationsLayoutFixtures.noRestoreID])
            ready = true
        }
    }

    /// The closed Duo's trailing status column, as a safe-area band on the screen the way the
    /// device reports it (`StationSplitRoot` measures it into `trailingSystemInset`). 0 elsewhere.
    private var statusColumn: CGFloat {
        scenario == .stationsLayoutClosedLandscape ? CGFloat(RailDCaptureContainer.closedLandscapeStatusColumnWidth) : 0
    }

    @ViewBuilder
    private var screen: some View {
        if statusColumn > 0.5 {
            splitOrSettings.safeAreaPadding(.trailing, statusColumn)
        } else {
            splitOrSettings
        }
    }

    @ViewBuilder
    private var splitOrSettings: some View {
        if let style = scenario.style {
            StationSplitRoot(stations: StationsLayoutFixtures.stations,
                             onAddStation: {}, onOpenSettings: {},
                             duoStations: DuoStationsSource(fixture: StationsLayoutFixtures.snapshot,
                                                            // No-op actions: the rail draws Pause and Skip; nothing plays.
                                                            actions: DuoStationsRailActions(.preview),
                                                            // 1:12 of 3:45 in the rail's song bar.
                                                            timeSource: .fixture,
                                                            pinnedStyle: style,
                                                            daypart: StationsLayoutFixtures.daypart)) { station in
                // Stands in for the player: a tap must open it and start nothing.
                StationsLayoutPlayerStandIn(name: station.name)
            }
        } else {
            SettingsView(isPresented: .constant(true), isTestStation: true)
                .appWideScreen(.settings, formMargins: true)
        }
    }
}

/// The capture's player: its name, plus the workspace segment the Stations rail asked for
/// (`PlayerWorkspaceRequest`), taken on appear as `PlayingScreen` takes it.
private struct StationsLayoutPlayerStandIn: View {
    let name: String
    @State private var segment: WorkspaceSegment?

    var body: some View {
        Text(verbatim: segment.map { "Player: \(name), \($0.rawValue)" } ?? "Player: \(name)")
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FoldedStyle.background)
            .accessibilityIdentifier("capture.stationsLayout.player")
            .onAppear { segment = PlayerWorkspaceRequest.take() }
    }
}
#endif
