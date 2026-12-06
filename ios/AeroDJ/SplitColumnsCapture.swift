#if DEBUG
import AeroDJCore
import SwiftUI

/// #499 (-Nova), draft capture only: the real `StationSplitRoot` with a station selected, in a
/// window of each width the Split View mockups (`patches/499-mockups`) could only derive.
/// Debug only (compiled out of Release), test station only, behind `-AeroDJStudioCapture YES`
/// like `AppWideCaptureScenario`. The scenario is `-AeroDJStudioCaptureScenario splitColumns<W>`
/// and the station comes from `-AeroDJRestoreStationID` (the first fixture station, set by the
/// UI test), so nothing is tapped, searched or played.
///
/// The container is `W` × `height` (an iPad's height) in the regular width class wherever the
/// width can be regular. 340 is the compact class (Slide Over, one third). Insets are the
/// window's own (none, as on a full-screen iPad and Stage Manager); the leading and trailing
/// insets of a real Split View are device-only. No layout decision lives here: every column
/// width on screen is the one `StationSplitRoot` and UIKit produce. -Nova
enum SplitColumnsCaptureScenario: String, CaseIterable {
    case splitColumns340
    case splitColumns540
    case splitColumns639
    case splitColumns640
    case splitColumns680
    case splitColumns900
    case splitColumns1024

    static func requested(defaults: UserDefaults = .standard) -> SplitColumnsCaptureScenario? {
        defaults.string(forKey: StudioCapture.scenarioKey).flatMap(Self.init(rawValue:))
    }

    /// An iPad window's height. The same 760 pt as `SplitViewLayout.narrow`, `.half` and `.wide`,
    /// so it fits an iPad Air 11" in portrait (820 wide) and landscape (820 tall).
    static let height: CGFloat = 760

    var width: CGFloat {
        switch self {
        case .splitColumns340: 340
        case .splitColumns540: 540
        case .splitColumns639: 639
        case .splitColumns640: 640
        case .splitColumns680: 680
        case .splitColumns900: 900
        case .splitColumns1024: 1024
        }
    }

    var size: CGSize { CGSize(width: width, height: Self.height) }

    /// Compact only at the one-third / Slide Over width. Every wider window is drawn in the
    /// regular class so the code path that asks for both columns is the one captured.
    var hasRegularWidth: Bool { width >= 420 }
}

struct SplitColumnsCaptureView: View {
    let scenario: SplitColumnsCaptureScenario
    let dependencies: AppDependencies

    var body: some View {
        let size = scenario.size
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack {
            Color(white: 0.14).ignoresSafeArea().accessibilityHidden(true)
            StationSplitRoot(stations: StationsLayoutFixtures.stations,
                             onAddStation: {}, onOpenSettings: {}) { station in
                PlayingScreen(station: StationRef(id: station.id.uuidString, name: station.name),
                              access: .authorized,
                              snapshot: PlaybackFixtures.playing, actions: .preview,
                              search: .captureOffline,
                              studio: dependencies.studio, isTestStation: true,
                              timeSource: .fixture)
            }
            .environment(\.horizontalSizeClass, scenario.hasRegularWidth ? .regular : .compact)
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1).allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("capture.splitColumnsContainer")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
