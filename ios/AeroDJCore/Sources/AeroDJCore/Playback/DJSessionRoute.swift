import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// #525 (-Atlas): the DJ voice follows the music to AirPlay.
//
// Root cause (Apple docs, code reading; NOT device evidence): `ApplicationMusicPlayer` plays like
// the built-in Music app, so AirPlay takes it on the shared long-form route. Our DJ clips play in
// the app's own session, `.playback` with `.mixWithOthers` and the default route-sharing policy,
// which stays on the system route (the phone) while long-form audio is on AirPlay.
// - `RouteSharingPolicy.longFormAudio`: "routes output to the shared long-form audio output ...
//   to play to the same output as the built-in Music and Podcast apps."
// - `RouteSharingPolicy.longFormVideo`: content not using that policy "remains local to the
//   playback device even when the system is routing long-form ... content to AirPlay."
// - `setCategory(_:mode:policy:options:)`: "You specify options only with a default routing
//   policy." So a long-form session can neither mix (`.mixWithOthers`) nor duck (`.duckOthers`),
//   and activating it interrupts other audio (Build 10 P0). Hence the narrow design below:
//   long-form ONLY for a gap break (music already paused) and ONLY while the long-form route is
//   AirPlay and the remote flag is on. Every other gap break plays with no mix options (#377);
//   `endGapBreak` puts `.normal` back before music. Music playback and talk-over are unchanged.

/// One output port type of the long-form route, reduced from `AVAudioSession.Port` in the app.
/// Types only: never a port or device name.
public enum LongFormPortType: String, Equatable, Sendable, CaseIterable {
    case airPlay, bluetoothA2DP, bluetoothLE, bluetoothHFP, carAudio
    case builtInSpeaker, builtInReceiver, headphones, usbAudio, hdmi, lineOut, other
}

/// What the long-form route is, decided from its output port types.
public enum LongFormRouteKind: String, Equatable, Sendable, CaseIterable {
    case airPlay, bluetooth, carPlay, wired, builtIn, other
    /// No probe yet, the probe was skipped, or the route reported no outputs.
    case unknown

    /// AirPlay wins when any output is AirPlay (a multi-room group can mix types).
    public static func classify(_ ports: [LongFormPortType]) -> LongFormRouteKind {
        guard !ports.isEmpty else { return .unknown }
        if ports.contains(.airPlay) { return .airPlay }
        if ports.contains(.carAudio) { return .carPlay }
        if ports.contains(where: { [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP].contains($0) }) { return .bluetooth }
        if ports.contains(where: { [.headphones, .usbAudio, .hdmi, .lineOut].contains($0) }) { return .wired }
        if ports.contains(where: { [.builtInSpeaker, .builtInReceiver].contains($0) }) { return .builtIn }
        return .other
    }
}

/// The kind of DJ break the session is asked for.
public enum DJBreakSessionKind: String, Equatable, Sendable, CaseIterable {
    /// The voice in the gap: music is paused (or the song ended) before the first clip.
    case gap
    /// The voice over the outro: the music keeps playing, ducked.
    case talkover
}

/// Which session a break ran with (DIAG and tests).
public enum DJSessionShape: String, Equatable, Sendable, CaseIterable {
    /// Today's normal session: `.playback`, `.default`, default policy, `[.mixWithOthers]`.
    case mixDefault
    /// Today's talk-over duck: `.playback`, `.default`, default policy, `[.duckOthers]`.
    case duckDefault
    /// #525: `.playback`, `.default`, `.longFormAudio`, no options.
    case longFormAirPlay
}

/// The audio-session configuration for one DJ break, as plain values. The app maps them onto
/// `AVAudioSession` (no iOS SDK in Core). Raw option values mirror `AVAudioSession.CategoryOptions`.
public struct DJSessionConfig: Equatable, Sendable {
    public enum Category: String, Equatable, Sendable { case playback }
    public enum Mode: String, Equatable, Sendable { case `default` }
    public enum Policy: String, Equatable, Sendable { case `default`, longFormAudio }
    public struct Options: OptionSet, Equatable, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        /// `AVAudioSession.CategoryOptions.mixWithOthers` (0x1).
        public static let mixWithOthers = Options(rawValue: 0x1)
        /// `AVAudioSession.CategoryOptions.duckOthers` (0x2).
        public static let duckOthers = Options(rawValue: 0x2)
    }

    public var category: Category
    public var mode: Mode
    public var policy: Policy
    public var options: Options
    public var shape: DJSessionShape
    /// False: a talk-over must not run; the break airs in the gap instead (AirPlay).
    public var talkoverAllowed: Bool
    /// The caller asked for a talk-over and got the gap break instead.
    public var fellBackToGap: Bool

    /// Today's normal session (`AppAudioSessionConfig.mixesWithOthers`). Unchanged by #525 and #377.
    /// Music playback uses this, and `endGapBreak` restores it before music resumes.
    public static let normal = DJSessionConfig(category: .playback, mode: .default, policy: .default,
                                               options: AppAudioSessionConfig.mixesWithOthers ? [.mixWithOthers] : [],
                                               shape: .mixDefault, talkoverAllowed: true, fellBackToGap: false)
    /// #377: a gap break that is not the AirPlay long-form session. `.playback`, `.default`,
    /// default policy, no options, so the clip's session is not mixable. Shape stays `.mixDefault`
    /// (the DIAG code already names that raw value). `endGapBreak` restores `.normal`.
    public static let phoneGap = DJSessionConfig(category: .playback, mode: .default, policy: .default,
                                                 options: [], shape: .mixDefault,
                                                 talkoverAllowed: true, fellBackToGap: false)
    /// Today's talk-over duck (`TalkoverSessionStep.setDuckCategory`). Unchanged by #525.
    public static let talkoverDuck = DJSessionConfig(category: .playback, mode: .default, policy: .default,
                                                     options: [.duckOthers], shape: .duckDefault,
                                                     talkoverAllowed: true, fellBackToGap: false)
    /// #525: the long-form gap-break session on AirPlay. No options: Apple allows none with a
    /// long-form policy.
    public static let airPlayGap = DJSessionConfig(category: .playback, mode: .default, policy: .longFormAudio,
                                                   options: [], shape: .longFormAirPlay,
                                                   talkoverAllowed: false, fellBackToGap: false)

    /// The one decision. AirPlay with the flag on keeps the long-form gap. Every other gap is
    /// `phoneGap` (#377). Talk-over off that route is unchanged.
    public static func resolve(route: LongFormRouteKind, kind: DJBreakSessionKind, airPlayFlag: Bool) -> DJSessionConfig {
        let airPlay = airPlayFlag && route == .airPlay
        switch (kind, airPlay) {
        case (.gap, false): return .phoneGap
        case (.talkover, false): return .talkoverDuck
        case (.gap, true): return .airPlayGap
        case (.talkover, true):
            var fallback = DJSessionConfig.airPlayGap
            fallback.fellBackToGap = true
            return fallback
        }
    }
}

/// The kill switch's value for this launch, in memory only (Orion, Nov 14): nothing is written to
/// UserDefaults or anywhere else, so every launch starts ON and a kill or un-kill lands on the next
/// launch's first AirPlay detection.
public final class DJAirPlayFlagStore: @unchecked Sendable {
    /// This launch's value.
    public static let shared = DJAirPlayFlagStore()

    private let lock = NSLock()
    private var current: Bool

    /// A new launch: `DJAirPlayRouteFlag.defaultValue` (on).
    public init() { current = DJAirPlayRouteFlag.defaultValue }

    public var value: Bool { lock.withLock { current } }

    func set(_ value: Bool) { lock.withLock { current = value } }
}

/// The remote kill switch for the #525 AirPlay path (`djAirPlayLongForm`). Default ON (Orion,
/// Nov 14): only a fetched JSON `false` turns it off, and only for the rest of that launch (the
/// value lives in memory, `DJAirPlayFlagStore`). A failed fetch or an unreadable answer keeps this
/// launch's value. Served by the aerodj-tts proxy at `GET /api/flags` from
/// `AERODJ_DJ_AIRPLAY_LONGFORM` (only the exact string `false` kills it). Fetched only from an
/// AirPlay route, once per launch (`DJAirPlayFlagFetchGate`).
public enum DJAirPlayRouteFlag {
    public static let jsonKey = "djAirPlayLongForm"
    public static let defaultValue = true
    public static let path = "api/flags"
    /// The aerodj-tts proxy (the same pinned host as the voice routes).
    public static var proxyBaseURL: URL { TesterVoice.baseURL }
    public static let timeout: TimeInterval = 5

    /// This launch's fetched value, else `defaultValue` (on).
    public static func isEnabled(store: DJAirPlayFlagStore = .shared) -> Bool { store.value }

    /// `true` / `false` from a small JSON object; nil for anything else (the cached value stays).
    /// `JSONDecoder` reads only a JSON boolean as `Bool` (not `1` or `"true"`).
    public static func parse(_ body: Data) -> Bool? {
        guard !body.isEmpty, body.count <= 1024 else { return nil }
        return (try? JSONDecoder().decode(Body.self, from: body))?.djAirPlayLongForm
    }

    private struct Body: Decodable { let djAirPlayLongForm: Bool }

    /// A bare GET: HTTPS only, no body, no query or fragment, no token, no identifier, no cookies,
    /// no route information. Nil for a base URL that is not HTTPS (nothing is sent).
    public static func request(baseURL: URL) -> URLRequest? {
        guard var parts = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false else { return nil }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpBody = nil
        request.httpShouldHandleCookies = false
        return request
    }

    /// The session the app fetches with: ephemeral (nothing written to disk), no cookie storage,
    /// no cookies set, no URL cache, and the short `timeout` for the request and the whole load.
    public static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpAdditionalHeaders = nil
        return config
    }

    /// The app's transport for the fetch: one ephemeral `URLSession` per call.
    public static func makeTransport() -> any HTTPTransport { EphemeralTransport() }

    private struct EphemeralTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let session = URLSession(configuration: DJAirPlayRouteFlag.sessionConfiguration())
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
    }

    /// Fetches the flag and keeps a parsed value in memory for this launch. A failure, a non-200 or
    /// an unreadable body leaves this launch's value as it was. Returns the value now in effect.
    @discardableResult
    public static func refresh(transport: any HTTPTransport, baseURL: URL,
                               store: DJAirPlayFlagStore = .shared) async -> Bool {
        if let request = request(baseURL: baseURL), let (data, response) = try? await transport.send(request),
           response.statusCode == 200, let value = parse(data) {
            store.set(value)
        }
        return isEnabled(store: store)
    }
}

/// Echo's N1 on #527: a talk-over downgraded at the pre-duck re-check (`DJRouteRecheck`) airs in
/// the gap, so a switch to AirPlay mid-song cannot leave the next talk-over on the phone.
public enum DJTalkoverRouteCheck {
    /// A break taken for a talk-over, as the gap-break path would have prepared it: the same cues
    /// and clips, without the talk-over marker (so no closing line is timed to the next intro).
    public static func gapBreak(from prepared: PreparedDJBreak) -> PreparedDJBreak {
        var gap = prepared
        gap.talkOverCueID = nil
        return gap
    }
}

/// When the app may fetch the kill switch (privacy, Orion and Fry, Nov 14): only when a route is
/// AirPlay (the launch probe, or the first gap break that sees AirPlay), and at most once per
/// launch. A listener off AirPlay never makes the request. The probe itself is local.
public struct DJAirPlayFlagFetchGate: Equatable, Sendable {
    /// Where the route was probed.
    public enum ProbeEvent: String, Equatable, Sendable, CaseIterable {
        case songStart, gapBreak
    }

    public private(set) var fetched = false

    public init() {}

    /// True exactly once per gate (one gate per launch): the first AirPlay detection, at the launch
    /// probe or a gap break.
    public mutating func shouldFetch(route: LongFormRouteKind, at event: ProbeEvent) -> Bool {
        guard route == .airPlay, !fetched else { return false }
        fetched = true
        return true
    }
}

/// The last long-form route the app probed, readable from any thread (the preparer reads it
/// off the main actor). Written only by the app's probe.
public final class DJLongFormRouteState: @unchecked Sendable {
    public static let shared = DJLongFormRouteState()

    private let lock = NSLock()
    private var route: LongFormRouteKind = .unknown
    private let flag: () -> Bool

    public init(flag: @escaping () -> Bool = { DJAirPlayRouteFlag.isEnabled() }) { self.flag = flag }

    public var lastRoute: LongFormRouteKind { lock.withLock { route } }

    /// Records a probe. Returns true when the talk-over permission changed (a DIAG change row).
    @discardableResult
    public func record(_ newRoute: LongFormRouteKind) -> Bool {
        let before = talkoverAllowed
        lock.withLock { route = newRoute }
        return before != talkoverAllowed
    }

    /// False only while the flag is on and the last probe saw AirPlay.
    public var talkoverAllowed: Bool {
        DJSessionConfig.resolve(route: lastRoute, kind: .talkover, airPlayFlag: flag()).talkoverAllowed
    }

    /// The preparer's `talkOverEnabled`: the Settings talk-over flag AND the route. On AirPlay the
    /// break is prepared on the gap-break path (the closing line carries no talk-over marker).
    public func preparerTalkOverEnabled(talkoverFlag: Bool) -> Bool { talkoverFlag && talkoverAllowed }
}
