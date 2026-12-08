import Foundation

// Prepare-ahead for DJ breaks. Speech is rendered *before* its song boundary,
// within a deadline. At the boundary the audio engine asks for the break without
// waiting: if it is not ready, or rendering failed, timed out or hit the cost
// cap with no fallback, the break is skipped and the next song starts on time.

public enum DJBreakSkipReason: String, Codable, Equatable, Sendable, CaseIterable {
    /// Every route failed.
    case renderFailed
    /// A clip was longer than its cue allows.
    case overDuration
    /// Paid routes were over the user's daily cap and no free route succeeded.
    case costCap
    /// Rendering did not finish within the preparation deadline.
    case timedOut
    /// The boundary arrived while rendering was still in progress.
    case notReadyAtBoundary
    /// Measured audio for the whole break exceeded the cadence cap.
    case overBreakBudget
    /// Nothing was prepared for this boundary.
    case notPlanned
    /// The song did not end naturally (user skip, queue change): never talk over or after a cut song.
    case notNaturalBoundary
    /// Preparation was cancelled because the boundary will not come (station change, queue replaced, stop).
    case cancelled
    /// A personal item the break was built from was deleted or its consent revoked.
    case sourceRevoked
    /// Build 18 P0: the system was still holding playback (a call, another app's audio) when
    /// the break would have started, so it was skipped.
    case interrupted
    /// Cloud-voice consent was withdrawn (declined, or the Cloud voice toggle turned off) after
    /// this break was rendered with a cloud voice: it is not played (Echo's N2 on #395). Same
    /// case and raw value as #258's paid-voice revocation, so the two converge when it lands.
    case paidVoiceRevoked
    /// This boundary's planned break did not air because the station intro took the boundary.
    /// One break per boundary: the intro is the speech, and this break is not played after it.
    case stationIntro
    /// #304 R3: the catalog song reported no usable duration at start, so no break was planned.
    case durationUnknown
}

/// Why a planned time-check line did not air (#347). Only that line is dropped; the rest of
/// the break airs as prepared.
public enum DJTimeCheckDropReason: String, Equatable, Sendable, CaseIterable {
    /// Its render could not start or finish before the render deadline.
    case late
    /// Its render failed (provider error, revoked, over duration, no template).
    case renderFailed
    /// Over a cap: its own line length, a break cap (measured main, closing or 12 s whole-break)
    /// or the paid-voice cap.
    case overCap
    /// The voice the break was rendered in is not available for it (never re-voiced).
    case noVoice
    /// The break was taken while the line was still waiting or rendering.
    case taken
    /// At the take the clock no longer reads the rendered time (pause, seek back).
    case stale
    /// The rounded local time is not on the listener's clock: a daylight-saving gap, or a fold
    /// inside the rounding window (#360). Only this line is omitted. No clock time was spoken.
    case notOnTheClock
}

/// A dropped time-check line: its cue ID and the reason code. No text.
public struct DJTimeCheckDrop: Equatable, Sendable {
    public let cueID: UUID
    public let reason: DJTimeCheckDropReason
    public init(cueID: UUID, reason: DJTimeCheckDropReason) {
        self.cueID = cueID
        self.reason = reason
    }
}

/// Audio ready to play at a boundary, in order, with measured durations.
public struct PreparedDJBreak: Equatable, Sendable {
    public let afterTrack: Int
    /// Cues with `renderedSeconds`, `voiceID`, `providerID` and `audioCacheKey` filled in.
    public let cues: [NarrationCue]
    public let clips: [RenderedClip]
    /// Where every spoken cue's words came from (same keys as `cues`).
    public let attributions: [UUID: SpokenAttribution]
    public var includesBriefing: Bool { cues.contains { $0.isContent } }
    public var measuredSeconds: Double { clips.reduce(0) { $0 + $1.audio.seconds } }
    /// The planned talk-over closing cue (`DJBreak.talkOverCueID`). The hooks below are derived
    /// from `cues`/`clips`, so a rebuild that drops cues recomputes or clears them on its own.
    public var talkOverCueID: UUID? = nil
    /// Optional lines (`DJBreak.optionalCueIDs`) dropped because the measured audio ran over
    /// `DJCadence.maxOrdinaryBreakSeconds`. See `DJSessionPlan.capReport(afterBreaks:)`.
    public var trimmedCueIDs: [UUID] = []
    /// The planned time-check line, when it does not air in this break, and why (#347).
    /// Set by `takeBreak`; reason code and cue ID only.
    public var droppedTimeCheck: DJTimeCheckDrop? = nil
    /// The clock reading the time-check line was written for (its expected air time), while
    /// that line is in the break. `takeBreak` checks it against the clock at the take.
    public var timeCheckAirTime: Date? = nil
    /// The planned time check whose line is in this break (set with `timeCheckAirTime`), so a
    /// break resumed after an interruption can re-check that line (#379 N1, `BreakResumePlan`).
    public var timeCheck: DJPlannedTimeCheck? = nil

    /// Speech gap before the closing line, in seconds. A pause between two lines of speech,
    /// not compensation for player latency.
    public static let talkOverGapSeconds = 0.3

    /// The closing cue's clip, when it is still the last clip and something plays before it.
    private var talkOverClip: (index: Int, clip: RenderedClip)? {
        guard let id = talkOverCueID, cues.count == clips.count, cues.count > 1,
              cues.last?.id == id, let last = clips.last, last.cueID == id else { return nil }
        return (clips.count - 1, last)
    }

    /// Hook for the player (Fry): when the closing line's audio starts within the break, in
    /// seconds from the first clip's start: the rendered durations of every clip before it plus
    /// `talkOverGapSeconds`. Nil when there is no closing cue (or it was dropped). Clips still
    /// play one at a time, back to back; this never overlaps two lines of speech.
    public var talkOverStartSeconds: Double? {
        guard let (index, _) = talkOverClip else { return nil }
        return clips[..<index].reduce(0) { $0 + $1.audio.seconds } + Self.talkOverGapSeconds
    }

    /// Hook for the player (Fry): the closing cue's rendered clip duration, so the next song
    /// can swell back in under it. Nil exactly when `talkOverStartSeconds` is nil.
    public var talkOverSeconds: Double? { talkOverClip?.clip.audio.seconds }
}

public enum DJBreakOutcome: Equatable, Sendable {
    case ready(PreparedDJBreak)
    case skipped(DJBreakSkipReason)
}

/// What `DJSessionPlan.capReport(afterBreaks:)` reads from one boundary's outcome, and nothing
/// else (Sentinel's B1 on #603): the render-time dropped time check (cue id and reason only), how
/// many optional lines the measured cap trimmed, and whether the break was skipped over the
/// ordinary budget. No cue text, no clip audio, no `PreparedDJBreak`, so a session can keep one
/// per aired break without holding personal content past a purge.
public struct DJBreakCapOutcome: Equatable, Sendable {
    public var droppedTimeCheck: DJTimeCheckDrop?
    public var trimmedCount: Int
    public var overBreakBudget: Bool

    public init(droppedTimeCheck: DJTimeCheckDrop? = nil, trimmedCount: Int = 0, overBreakBudget: Bool = false) {
        self.droppedTimeCheck = droppedTimeCheck
        self.trimmedCount = trimmedCount
        self.overBreakBudget = overBreakBudget
    }

    public init(_ outcome: DJBreakOutcome) {
        switch outcome {
        case .ready(let prepared):
            self.init(droppedTimeCheck: prepared.droppedTimeCheck, trimmedCount: prepared.trimmedCueIDs.count)
        case .skipped(let reason):
            self.init(overBreakBudget: reason == .overBreakBudget)
        }
    }
}

/// Renders planned breaks ahead of time and hands them out at boundaries without blocking.
public actor DJBreakPreparer {
    private let renderer: VoiceRenderer
    private let userID: String
    private let stationID: String
    private let breakCap: @Sendable (DJBreak) -> BreakCap
    /// Bundled pre-rendered presenter lines, tried per whole cue before the renderer. Nil or an
    /// empty manifest (build 27) changes nothing.
    private let bundledClips: BundledClipResolver?
    /// Whether the listener's cloud-voice consent is granted right now (`CloudVoiceConsentStore.isGranted`),
    /// read when consent is withdrawn (`dropCloudVoiceBreaks`) and again at every take, so a
    /// break rendered in a cloud voice never plays after a decline. Nil: no cloud-consent check
    /// (every build without the tester voice, and tests whose renderer has no cloud route). -Nova
    private let cloudVoiceConsent: (@Sendable () -> Bool)?
    /// Optional 18+ answer (#267, #719). A store is asked at prepare and again before a
    /// denied break may be prepared on the cloud voice. A nil age denies only on a
    /// cloud-voice preparer (`nilAgeDeniesCloud`): consent is wired and a route leaves the
    /// device. A preparer with no cloud-voice check keeps a nil age as no gate, so Debug,
    /// Release and App Store builds that do not offer a cloud voice stay as they are.
    private let paidVoiceAge: (any PaidVoiceAgeProviding)?
    /// True when a nil age must keep breaks on-device. See `paidVoiceAge`.
    private let nilAgeDeniesCloud: Bool
    /// The renderer's routes that are not on-device and free (cloud or paid), and those that
    /// are, worked out once in `init` (Fry's nit 3 on #398: no set rebuilt per call). -Nova
    private let cloudProviderIDs: Set<String>
    private let localProviderIDs: Set<String>
    /// The last re-purge of cached cloud clips started by a take-time consent drop (Sentinel's
    /// N2 on #398). Kept so tests can wait for it; never awaited by the take. -Nova
    private var cloudClipPurge: Task<Void, Never>?
    private var cloudVoiceDropObservers: [@Sendable (Int, ExcludedCueCounts) -> Void] = []
    /// Boundaries prepared on-device because the cloud-voice check (consent, or the 18+ answer)
    /// was denied at the start of the render. After a grant, `releaseBreakPreparedWhileDenied`
    /// may let the session prepare such a break again (#267).
    private var preparedWhileDenied: Set<Int> = []
    /// Whether DJ talk-over is on, read when a render starts (`prepare`, `rearm`). P0 build 26
    /// (-Fry): the 4 s closing cap is a talk-over cap, so it only applies while this is true.
    private let talkOverEnabled: @Sendable () -> Bool
    private var tasks: [Int: Task<Void, Never>] = [:]
    /// Generation that owns the render at a boundary. A late cancel for an older generation does nothing.
    private var breakOwner: [Int: Int] = [:]
    private var results: [Int: DJBreakOutcome] = [:]
    private var planned: [Int: DJBreak] = [:]
    /// Song scrubbing (-Atlas): boundaries a seek may still re-arm. Opened when song `k`
    /// starts (`openBoundary`); closed when boundary `k` is taken (`takeBreak`) or everything is
    /// dropped (`cancelAll`), so a seek that resumes after the song already ended (or the queue
    /// was replaced) cannot start an orphan render for a boundary that went by.
    private var openForRearm: Set<Int> = []
    /// Song scrubbing (-Atlas): open boundaries whose one seek re-arm is spent.
    private var rearmed: Set<Int> = []
    private var observers: [@Sendable (DJBreakEvent) -> Void] = []
    /// Boundaries already taken (`takeBreak`) in this queue. A taken boundary never prepares or
    /// re-arms again: a duplicate `songStarted(k)` after the talk-over's early take (song k is
    /// still playing) must not render, and spend on, a second break (-Fry, Sentinel #210).
    /// Cleared with everything else by `cancelAll()` (new queue: indices restart).
    private var taken: Set<Int> = []
    /// #347: the planned time check of each boundary being prepared, and why its line was
    /// dropped before the take (late, failed, over cap, no voice). Read and cleared by `takeBreak`.
    private var timeChecks: [Int: DJPlannedTimeCheck] = [:]
    private var timeCheckDrops: [Int: DJTimeCheckDropReason] = [:]
    /// The render deadline of each boundary's time-check line. At the take, a line that is not
    /// there and has no recorded reason is `.late` once this has passed, whether or not the
    /// prepare task got to record it first, so the reason never depends on task scheduling.
    private var timeCheckDeadlines: [Int: ContinuousClock.Instant] = [:]
    private var timeCheckDropObservers: [@Sendable (Int, DJTimeCheckDrop) -> Void] = []
    /// #200: see `observeFactCueDrops` and `setFactCueGate`.
    private var factCueDropObservers: [@Sendable (Int, FactCueDropCounts) -> Void] = []
    private var factCueGate: (@Sendable (NarrationCue) -> Bool)?
    /// Lane 2 time checks (Orion option (a), #347): the clock the time-check line is read from
    /// when it renders, and the wait until its render starts. Injected; Core never calls `Date()`.
    private let now: @Sendable () -> Date
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

    /// How long before the render deadline the time-check line renders: 72 s, so about 75 s
    /// before the boundary at the default 3 s margin (Orion: 60-90 s). A song that starts with
    /// less left renders it straight after the rest of the break.
    public static let timeCheckLead: Duration = .seconds(72)
    /// The default gap between the render deadline and the boundary (`deadline(remainingInSong:)`).
    public static let boundaryMargin: Duration = .seconds(3)

    /// The production clock and wait, as plain nonisolated functions, so nothing the prepare task
    /// calls carries the caller's isolation. The init takes `sleepUntil` as an optional and falls
    /// back to `sleep(until:)` in its body, never as a default argument: an async function value in
    /// a public default argument is emitted into every client object, and with Xcode 26.5/26.6
    /// (Swift 6.3.x) those copies can record a smaller async context than the library's body uses.
    /// If the macOS linker pairs them, the wait writes past its task allocation and the next
    /// `swift_task_dealloc` aborts with "freed pointer was not the last allocation"
    /// (swiftlang/swift#92017; macOS CI on #347). `systemNow` is synchronous, so it has no async
    /// context and may stay a default. -Fry
    @Sendable public nonisolated static func systemNow() -> Date { Date() }
    @Sendable public nonisolated static func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until: deadline, clock: .continuous)
    }

    public enum DJBreakEvent: Equatable, Sendable {
        case preparing(afterTrack: Int, includesBriefing: Bool)
        case prepared(afterTrack: Int, includesBriefing: Bool, seconds: Double)
        case skipped(afterTrack: Int, DJBreakSkipReason)
    }

    /// `talkOverEnabled` defaults to `DJTalkoverFlag.isEnabled()` (the saved Settings toggle, else
    /// ON as on a live station), the same flag `TalkoverCoordinator` reads.
    public init(renderer: VoiceRenderer, userID: String, stationID: String, cadence: DJCadence = .init(),
                talkOverEnabled: @escaping @Sendable () -> Bool = { DJTalkoverFlag.isEnabled() },
                cloudVoiceConsent: (@Sendable () -> Bool)? = nil,
                age: (any PaidVoiceAgeProviding)? = nil,
                bundledClips: BundledClipResolver? = nil,
                now: @escaping @Sendable () -> Date = DJBreakPreparer.systemNow,
                sleepUntil: (@Sendable (ContinuousClock.Instant) async throws -> Void)? = nil) {
        let local = Set(renderer.routes.filter(\.isLocalAndFree).map(\.providerID))
        let cloud = Set(renderer.routes.filter { !$0.isLocalAndFree }.map(\.providerID))
        self.localProviderIDs = local
        self.cloudProviderIDs = cloud
        // With a consent check and a cloud route, every render this preparer starts writes
        // through `CloudVoiceConsentCache`: a cloud clip is not cached after a decline, a write
        // in flight at the decline is purged again, and a stale cloud clip is not read back
        // (Sentinel's N2, Fry's nit 2 on #398). Same routes, budget and revocations. -Nova
        if let consent = cloudVoiceConsent, !cloud.isEmpty {
            self.renderer = VoiceRenderer(routes: renderer.routes, budget: renderer.budget,
                                          cache: CloudVoiceConsentCache(base: renderer.cache, localProviders: local,
                                                                        isGranted: consent),
                                          revocations: renderer.revocations, cloudScope: renderer.cloudScope)
        } else {
            self.renderer = renderer
        }
        self.bundledClips = bundledClips
        self.cloudVoiceConsent = cloudVoiceConsent
        self.paidVoiceAge = age
        self.nilAgeDeniesCloud = cloudVoiceConsent != nil && renderer.routes.contains(where: \.leavesDevice)
        self.now = now
        // Nil default, filled in here: an async function value in a default argument is emitted
        // into every client object, and Swift 6.3.3 gives those copies a smaller async context
        // than the library's own (32 vs 48 bytes). When the linker pairs the library body with a
        // client's size record, the wait writes past its allocation and the task allocator aborts
        // with "freed pointer was not the last allocation" (macOS CI at ffe040c and 45044e7;
        // swiftlang/swift#92017). Here the wait is emitted once, in this module. -Fry
        self.sleepUntil = sleepUntil ?? DJBreakPreparer.sleep(until:)
        self.userID = userID
        self.stationID = stationID
        self.talkOverEnabled = talkOverEnabled
        // Measured audio. Briefing: 45 s in total, closing line included. Ordinary: the main
        // segment is capped at 15 s and a talk-over closing line at 4 s, separately. A closing
        // line over 4 s (or any closing line with talk-over off) loses its talk-over marker and,
        // when over 4 s, counts toward the 15 s main budget instead of skipping the break
        // (P0 build 26, -Fry). See `BreakCap`. An ordinary break's whole measured audio, closing
        // line included, is also capped at `maxOrdinaryBreakSeconds` (12 s): optional lines are
        // dropped in the planner's order to fit, and the break is skipped if opener plus closing
        // alone run over it.
        // Build 34: the show opener (`DJBreakShape.showOpener`, never with briefing content) has
        // its own cap, `maxOpenerBreakSeconds` (22 s), for the main segment and the whole break.
        self.breakCap = { djBreak in
            if djBreak.hasBriefing {
                return BreakCap(main: Double(cadence.maxBriefingBreakSeconds), closingCueID: nil, closing: 0)
            }
            let opener = djBreak.shape == .showOpener
            return BreakCap(main: Double(opener ? cadence.maxOpenerBreakSeconds : cadence.maxTransitionSeconds),
                            closingCueID: djBreak.talkOverCueID, closing: Double(cadence.maxClosingSeconds),
                            whole: Double(opener ? cadence.maxOpenerBreakSeconds : cadence.maxOrdinaryBreakSeconds),
                            optional: djBreak.optionalCueIDs)
        }
    }

    public func observe(_ observer: @escaping @Sendable (DJBreakEvent) -> Void) { observers.append(observer) }

    /// #347: told when a break is taken without its planned time-check line (boundary, cue ID
    /// and reason code only). Line-level, so separate from the break events the Studio shows.
    /// #200 (-Echo): told when `takeBreak` drops provider-fact lines (boundary and counts only).
    public func observeFactCueDrops(_ observer: @escaping @Sendable (Int, FactCueDropCounts) -> Void) {
        factCueDropObservers.append(observer)
    }

    /// #200: whether a provider-fact cue may still air (location consent, a source turned off).
    /// Nil: every unexpired fact cue may air. Read at the take.
    public func setFactCueGate(_ gate: (@Sendable (NarrationCue) -> Bool)?) { factCueGate = gate }

    public func observeTimeCheckDrops(_ observer: @escaping @Sendable (Int, DJTimeCheckDrop) -> Void) {
        timeCheckDropObservers.append(observer)
    }

    /// Echo's N2 on #398: told when a break is dropped because cloud-voice consent was withdrawn
    /// (`dropCloudVoiceBreaks` or the take-time check), with its cues counted by kind (time
    /// check, briefing, other; `kept` is 0). Counts only, for the P0 trace. -Nova
    public func observeCloudVoiceDrops(_ observer: @escaping @Sendable (Int, ExcludedCueCounts) -> Void) {
        cloudVoiceDropObservers.append(observer)
    }

    /// Render deadline for a song with `remaining` time left: `remaining - margin`, or nil if too late to prepare.
    public static func deadline(remainingInSong remaining: Duration, margin: Duration = boundaryMargin) -> Duration? {
        remaining > margin ? remaining - margin : nil
    }

    /// Starts rendering now. `deadline` must end before the boundary (see `deadline(remainingInSong:)`).
    /// `onDeviceOnly` (a station with a library seed) renders on the on-device, free routes only;
    /// with none configured the break is skipped as `.renderFailed`, never sent off the device.
    /// No default: every caller must decide, so a new call site cannot silently skip the gate.
    ///
    /// Lane 2 time checks (Orion option (a), #347): a break with a time check renders in the same
    /// task, in two steps. First every other cue, as before; the break is then ready and airs as
    /// it is if nothing more happens. Then, `timeCheckLead` before the deadline, the time-check
    /// line alone: written from `now()` at that moment (never from the plan), rendered by this
    /// renderer narrowed to the voice the break's clips used (paid routes are charged by the
    /// renderer as for every cue), and added only if it finishes before the deadline, before the
    /// break is taken, and within the break's cap. Otherwise the line is dropped and the rest of
    /// the prepared break airs unchanged.
    /// Returns whether this break was accepted: false (nothing changes) when a render for `k` is
    /// in flight or ready, or `k` was taken, so the caller can tell which break's audio it holds (#445).
    @discardableResult
    public func prepare(_ djBreak: DJBreak, deadline: Duration, onDeviceOnly: Bool) -> Bool {
        let k = djBreak.afterTrack
        guard tasks[k] == nil, results[k] == nil, !taken.contains(k) else { return false }
        planned[k] = djBreak
        emit(.preparing(afterTrack: k, includesBriefing: djBreak.hasBriefing))
        // Owner, Nov 9 2026: with consent to copy v2 (`.allLines`) a library station's lines may use
        // the cloud voice too; each cue is still checked by `mayLeaveDevice` as it renders. -Fry
        // #267 / #719: no stored yes at the start of this render keeps the whole break
        // on-device, so a later yes cannot switch voices mid-break. A nil age does the same
        // on a cloud-voice preparer, and is not a denial otherwise. Consent withdrawal is a
        // different check (`cloudVoiceWithdrawn`).
        let deniedAtStart = paidVoiceAge.map { !PaidVoiceAgeGate.allowsCloudVoice($0) } ?? nilAgeDeniesCloud
        let renderer: VoiceRenderer?
        if deniedAtStart {
            renderer = self.renderer.onDeviceOnly
        } else {
            renderer = onDeviceOnly && self.renderer.cloudScope() != .allLines ? self.renderer.onDeviceOnly : self.renderer
        }
        let userID = userID, stationID = stationID, cap = breakCap(djBreak).talkOver(talkOverEnabled())
        // The time check is held back from the first step (its plan-time words never render).
        // Looked up here, outside the async task: no non-escaping closure is formed inside it
        // (a suspected trigger of the Xcode 26.6 task-allocator abort, see 10468a2). -Fry
        let plannedLine = djBreak.timeCheck.flatMap { tc in djBreak.cues.first { $0.id == tc.cueID } }
        let timeCheck = plannedLine == nil ? nil : djBreak.timeCheck
        let rest: DJBreak
        if let timeCheck { rest = Self.removing(timeCheck.cueID, from: djBreak) } else { rest = djBreak }
        let end = ContinuousClock.now + deadline
        let now = now, sleepUntil = sleepUntil
        let bundled = bundledClips
        timeChecks[k] = timeCheck
        timeCheckDrops[k] = nil
        timeCheckDeadlines[k] = timeCheck == nil ? nil : end
        // The task holds the preparer weakly and touches it only in short actor hops, so a
        // preparer nobody holds any more is freed and its `deinit` cancels the task. A long
        // time-check wait never outlives its preparer (a leaked wait woke up during a later,
        // unrelated test when the macOS abort hit, #347 at ffe040c). The render steps are
        // static functions that return values: no closure, `let` or result is held across
        // an await except the escaping `@Sendable` work given to `withTimeout`. -Fry
        tasks[k] = Task { [weak self] in
            let outcome = await Self.renderRest(rest, renderer: renderer, userID: userID, stationID: stationID,
                                                cap: cap, deadline: deadline, bundled: bundled)
            await self?.finish(k, outcome, preparedWhileDenied: deniedAtStart)
            guard let timeCheck, let plannedLine, let renderer, case .ready(let main) = outcome else { return }
            // Same task, same deadline: wait for the time-check window (cancelled by takeBreak,
            // cancelAll, purge or deinit like any render), then read the clock and render the line.
            // Cancelled here or below: taken first (`takeBreak` reports it) or cancelled.
            let late = await Self.renderTimeCheck(timeCheck, plannedLine, after: main, in: djBreak, renderer: renderer,
                                                  userID: userID, stationID: stationID, end: end,
                                                  now: now, sleepUntil: sleepUntil)
            guard !Task.isCancelled else { return }
            switch late {
            case .cancelled: return
            case .dropped(let reason): await self?.dropTimeCheck(k, reason)
            case .rendered(let line, let clip, let airTime):
                await self?.addTimeCheck(k, line, clip, airTime: airTime, to: main, in: djBreak, cap: cap)
            }
        }
        return true
    }

    deinit {
        for task in tasks.values { task.cancel() }
    }

    /// Step 1 of a prepare task: every cue but the held-back time check, under the deadline.
    nonisolated static func renderRest(_ rest: DJBreak, renderer: VoiceRenderer?, userID: String, stationID: String,
                                       cap: BreakCap, deadline: Duration,
                                       bundled: BundledClipResolver? = nil) async -> DJBreakOutcome {
        guard let renderer else { return .skipped(.renderFailed) }
        guard !rest.cues.isEmpty else { return .skipped(.notPlanned) }
        let work: @Sendable () async -> DJBreakOutcome = {
            await render(rest, renderer: renderer, userID: userID, stationID: stationID, cap: cap, bundled: bundled)
        }
        guard let outcome = try? await VoiceRenderer.withTimeout(deadline, work) else { return .skipped(.timedOut) }
        return outcome
    }

    enum LateTimeCheck: Sendable {
        case cancelled
        case dropped(DJTimeCheckDropReason)
        case rendered(NarrationCue, RenderedClip, airTime: Date)
    }

    /// Step 2: wait for the time-check window, write the line for its expected air time and
    /// render it alone in the break's voice, inside what is left of the deadline.
    nonisolated static func renderTimeCheck(_ timeCheck: DJPlannedTimeCheck, _ plannedLine: NarrationCue,
                                            after main: PreparedDJBreak, in djBreak: DJBreak, renderer: VoiceRenderer,
                                            userID: String, stationID: String, end: ContinuousClock.Instant,
                                            now: @escaping @Sendable () -> Date,
                                            sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void)
        async -> LateTimeCheck {
        guard (try? await sleepUntil(end - timeCheckLead)) != nil, !Task.isCancelled else { return .cancelled }
        guard let voice = sameVoice(as: main, in: renderer) else { return .dropped(.noVoice) }
        // The time it will be on air (Echo, #347): now plus what is left before the boundary.
        let toAir = end - ContinuousClock.now + boundaryMargin
        let airTime = now().addingTimeInterval(seconds(toAir))
        // No truthful wall clock at the air time (DST). Drop before any voice call, paid or free.
        guard DJTimeCheck.roundedInstant(at: airTime, calendar: timeCheck.calendar) != nil else {
            return .dropped(.notOnTheClock)
        }
        guard let text = timeCheck.text(at: airTime) else { return .dropped(.renderFailed) }
        let line = cue(plannedLine, saying: text)
        let attribution = djBreak.attributions[line.id]
        let left = end - ContinuousClock.now
        guard left > .zero else { return .dropped(.late) }
        // Still rendered alone and late (#347). Stitching context is the lines that will air
        // (`main`), with this line in its planned slot: a held-back reading and any line the cap
        // trimmed are not in that break, so they are not sent as neighbours (#365). The other
        // lines were rendered from `rest`, which does not contain this cue, so their cache keys
        // do not include this minute's reading.
        let before = Set(djBreak.cues.prefix { $0.id != line.id }.map(\.id))
        let slot = main.cues.filter { before.contains($0.id) }.count
        var aired = main.cues
        aired.insert(line, at: min(slot, aired.count))
        let cues = aired
        let attributions = djBreak.attributions
        let work: @Sendable () async -> Result<RenderedClip, VoiceRenderer.Failure> = {
            await voice.render(line, userID: userID, stationID: stationID, attribution: attribution,
                               breakCues: cues, breakAttributions: attributions)
        }
        guard let rendered = try? await VoiceRenderer.withTimeout(left, work) else {
            return Task.isCancelled ? .cancelled : .dropped(.late)
        }
        switch rendered {
        case .success(let clip): return .rendered(line, clip, airTime: airTime)
        case .failure(let failure): return .dropped(timeCheckDropReason(failure))
        }
    }

    /// Records why boundary `k`'s time-check line was dropped before the take, while `k` is
    /// still being prepared by this task (a cancelled or replaced render records nothing).
    private func dropTimeCheck(_ k: Int, _ reason: DJTimeCheckDropReason) {
        guard tasks[k] != nil, timeChecks[k] != nil else { return }
        timeCheckDrops[k] = reason
    }

    static func timeCheckDropReason(_ failure: VoiceRenderer.Failure) -> DJTimeCheckDropReason {
        switch skipReason(failure) {
        case .costCap, .overDuration: .overCap
        case .timedOut: .late
        default: .renderFailed
        }
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// `djBreak` without cue `id` (and its attribution); talk-over and shape kept.
    static func removing(_ id: UUID, from djBreak: DJBreak) -> DJBreak {
        var rest = DJBreak(afterTrack: djBreak.afterTrack, cues: djBreak.cues.filter { $0.id != id },
                           attributions: djBreak.attributions.filter { $0.key != id })
        rest.talkOverCueID = djBreak.talkOverCueID
        rest.shape = djBreak.shape
        rest.optionalCueIDs = djBreak.optionalCueIDs.filter { $0 != id }
        rest.catalogFactCues = djBreak.catalogFactCues.filter { $0.key != id }
        return rest
    }

    /// The renderer narrowed to the one route (provider and voice) the break's closing clip used,
    /// sharing its budget, cache and revocations, so the time check is in the break's voice.
    /// Nil when that route is not in `renderer` (the line is dropped, never re-voiced).
    static func sameVoice(as main: PreparedDJBreak, in renderer: VoiceRenderer) -> VoiceRenderer? {
        guard let last = main.clips.last,
              let route = renderer.routes.first(where: { $0.providerID == last.audio.providerID && $0.voice.id == last.audio.voiceID })
        else { return nil }
        return renderer.narrowed(to: [route])
    }

    /// The planned time-check cue with its render-time words. It keeps the planned cue's `presenterTone`
    /// (#741), so a line that ever becomes bundle-eligible still resolves by its tone; today a time check
    /// carries a `{time}` slot and never is.
    static func cue(_ planned: NarrationCue, saying text: String) -> NarrationCue {
        let seconds = DefaultBriefingPlanner.estimatedSpokenSeconds(for: text)
        return NarrationCue(id: planned.id, order: planned.order, group: planned.group, kind: planned.kind, text: text,
                            estimatedSeconds: seconds, maxSeconds: max(planned.maxSeconds, 8, seconds * 2),
                            sourceItemID: planned.sourceItemID, source: planned.source, provenance: planned.provenance,
                            expiresAt: planned.expiresAt, presenterTone: planned.presenterTone)
    }

    /// Adds the late time-check clip to boundary `k`'s ready break, in its planned place, when
    /// that break is still the one this render made (not taken, cancelled, purged or replaced)
    /// and the whole break still fits its caps, the 12 s whole-break cap included (#320). The
    /// late line is never a reason to trim another line: over a cap, it alone is dropped and the
    /// break airs as prepared. Its slot counts only the planned cues before it that were kept.
    private func addTimeCheck(_ k: Int, _ line: NarrationCue, _ clip: RenderedClip, airTime: Date,
                              to main: PreparedDJBreak, in djBreak: DJBreak, cap: BreakCap) {
        guard tasks[k] != nil, case .ready(let current)? = results[k], current == main else { return }
        let before = Set(djBreak.cues.prefix { $0.id != line.id }.map(\.id))
        let slot = main.cues.filter { before.contains($0.id) }.count
        var spoken = line
        spoken.renderedSeconds = clip.audio.seconds
        spoken.voiceID = clip.audio.voiceID
        spoken.providerID = clip.audio.providerID
        spoken.audioCacheKey = clip.cacheKey
        var cues = main.cues, clips = main.clips
        cues.insert(spoken, at: slot)
        clips.insert(clip, at: slot)
        let fit = cap.fit(clips)
        guard fit != .skip else { return dropTimeCheck(k, .overCap) }
        if let whole = cap.whole, BreakCap.spokenSeconds(clips, closingCueID: cap.closingCueID) > whole {
            return dropTimeCheck(k, .overCap)
        }
        let kept = Set(cues.map(\.id))
        var ready = PreparedDJBreak(afterTrack: k, cues: cues, clips: clips,
                                    attributions: djBreak.attributions.filter { kept.contains($0.key) },
                                    talkOverCueID: fit == .keepMarker ? djBreak.talkOverCueID : nil,
                                    trimmedCueIDs: main.trimmedCueIDs)
        ready.timeCheckAirTime = airTime
        ready.timeCheck = djBreak.timeCheck
        results[k] = .ready(ready)
    }

    /// Song scrubbing (-Atlas): a user seek changed the time left before boundary `k`.
    /// A render in flight or a ready break is kept (no second render, no extra spend; a render
    /// that cannot finish before the new boundary is skipped there as `.notReadyAtBoundary`, so
    /// music never waits). A render starts when nothing was started for `k`, or when the last
    /// one only ran out of time (`.timedOut`) and the seek gave it time again. Every other skip
    /// (revoked, cost cap, failure, cut, cancelled) is final.
    /// At most ONE re-arm per boundary: scrubbing back and forth must not restart a render (and
    /// spend voice characters) again and again. Starting a break that never started rendering
    /// counts as that one re-arm; after it, a second timeout stays a final skip until the
    /// boundary is taken. Returns whether a render started.
    /// `onDeviceOnly` is the library-seed gate, exactly as in `prepare`.
    @discardableResult
    public func rearm(_ djBreak: DJBreak, deadline: Duration, onDeviceOnly: Bool) -> Bool {
        let k = djBreak.afterTrack
        guard mayRearm(afterTrack: k) else { return false }
        rearmed.insert(k)
        results[k] = nil
        prepare(djBreak, deadline: deadline, onDeviceOnly: onDeviceOnly)
        return true
    }

    /// Song `k` started: seeks may re-arm boundary `k` (once) until it is taken or cancelled.
    /// A repeated start report for a song whose boundary is already open keeps the spent re-arm,
    /// so a duplicate start never buys a second one.
    public func openBoundary(afterTrack k: Int) {
        if openForRearm.insert(k).inserted { rearmed.remove(k) }
    }

    /// True when `rearm` would start a render for boundary `k`.
    public func mayRearm(afterTrack k: Int) -> Bool {
        guard openForRearm.contains(k), tasks[k] == nil, !rearmed.contains(k), !taken.contains(k) else { return false }
        switch results[k] {
        case nil, .skipped(.timedOut)?: return true
        default: return false
        }
    }

    /// Test hook: true when boundary `k` was taken in this queue (never prepared again).
    func testTaken(afterTrack k: Int) -> Bool { taken.contains(k) }
    /// Test hook: boundaries with a render in flight.
    var testInFlight: Set<Int> { Set(tasks.keys) }
    /// Test hook: why boundary `k`'s time-check line was dropped before the take, if it was.
    func testTimeCheckDrop(afterTrack k: Int) -> DJTimeCheckDropReason? { timeCheckDrops[k] }
    /// Test hook: the recorded outcome for boundary `k`.
    func testResult(afterTrack k: Int) -> DJBreakOutcome? { results[k] }
    /// Test hook: records an outcome as if a render for `k` had finished with it.
    func testRecord(_ outcome: DJBreakOutcome, afterTrack k: Int) {
        tasks.removeValue(forKey: k)?.cancel()
        results[k] = outcome
    }

    /// Called at the boundary. Never waits: returns what is ready or an explicit skip.
    /// `natural` is false when the song was cut (skip, queue change); the break is then dropped.
    /// DJ talk-over (-Fry): true when boundary `k` has a rendered break waiting. Does not take
    /// it, cancel a render or close the boundary, so the normal hand-out is unchanged when
    /// the talk-over does not run.
    public func isReady(afterTrack k: Int) -> Bool {
        if case .ready? = results[k] { return true }
        return false
    }

    public func takeBreak(afterTrack k: Int, natural: Bool = true) -> DJBreakOutcome {
        let timeCheck = timeChecks.removeValue(forKey: k), earlyDrop = timeCheckDrops.removeValue(forKey: k)
        let timeCheckDeadline = timeCheckDeadlines.removeValue(forKey: k)
        defer { tasks[k] = nil; planned[k] = nil; openForRearm.remove(k); rearmed.remove(k); taken.insert(k) }
        guard natural else {
            tasks[k]?.cancel()
            let wasPlanned = tasks[k] != nil || results.removeValue(forKey: k) != nil
            results[k] = .skipped(.notNaturalBoundary)
            if wasPlanned { emit(.skipped(afterTrack: k, .notNaturalBoundary)) }
            return .skipped(.notNaturalBoundary)
        }
        if let result = results.removeValue(forKey: k) {
            tasks[k]?.cancel()   // a time-check line still rendering is dropped (#347)
            // Cloud-voice consent re-check at the take (Echo's N2 on #395): a break that finished
            // rendering in a cloud voice after a decline (or raced `dropCloudVoiceBreaks`) is not played.
            // Its time-check state (`timeChecks`, `timeCheckDrops`, `timeCheckDeadlines`) was
            // removed above and its late-line task cancelled, as on every take path (Echo's N1
            // on #398). A clip that render cached after the decline's purge is purged again
            // (Sentinel's N2 on #398). -Nova
            if case .ready(let prepared) = result, cloudClipRevoked(prepared) {
                revokeCloudClip(k, prepared, timeCheckCueID: timeCheck?.cueID)
                emit(.skipped(afterTrack: k, .paidVoiceRevoked))
                return .skipped(.paidVoiceRevoked)
            }
            // #200 (-Echo): a provider-fact line (weather, news) past its expiry, or one its gate
            // no longer allows (location consent withdrawn), is dropped here, never aired late.
            let result = checkFactCues(result, afterTrack: k)
            guard let timeCheck, case .ready(let prepared) = result else { return result }
            // Past the line's render deadline it can no longer air: `.late`, even if the prepare
            // task has not yet woken to record that (it would race this take). Before it: `.taken`.
            let missing = earlyDrop ?? (timeCheckDeadline.map { ContinuousClock.now >= $0 } == true ? .late : nil)
            return .ready(checkTimeCheck(timeCheck, in: prepared, droppedEarlier: missing))
        }
        guard let task = tasks[k] else { return .skipped(.notPlanned) }
        task.cancel()
        results[k] = .skipped(.notReadyAtBoundary)   // a late finish must not replace this
        emit(.skipped(afterTrack: k, .notReadyAtBoundary))
        return .skipped(.notReadyAtBoundary)
    }

    /// #200 (-Echo), at the take: drops every cue with an `expiresAt` at or before `now()`, or that
    /// `factCueGate` refuses. Only those lines go; the rest of the break is unchanged (shorter, so
    /// every cap still holds). A dropped closing cue takes its talk-over marker with it.
    private func checkFactCues(_ outcome: DJBreakOutcome, afterTrack k: Int) -> DJBreakOutcome {
        guard case .ready(let prepared) = outcome else { return outcome }
        let at = now()
        let gate = factCueGate
        var counts = FactCueDropCounts()
        var dropIDs: Set<UUID> = []
        for cue in prepared.cues where cue.expiresAt != nil || FactProvenance.isFact(cue.provenance) {
            if let expiry = cue.expiresAt, expiry <= at { counts.expired += 1; dropIDs.insert(cue.id) }
            else if let gate, !gate(cue) { counts.notAllowed += 1; dropIDs.insert(cue.id) }
        }
        guard !dropIDs.isEmpty else { return outcome }
        let cues = prepared.cues.filter { !dropIDs.contains($0.id) }
        counts.kept = cues.count
        for observer in factCueDropObservers { observer(k, counts) }
        // Never in practice: a fact line is an optional extra beside required lines. Fail closed.
        guard !cues.isEmpty else {
            emit(.skipped(afterTrack: k, .sourceRevoked))
            return .skipped(.sourceRevoked)
        }
        var result = PreparedDJBreak(afterTrack: k, cues: cues, clips: prepared.clips.filter { !dropIDs.contains($0.cueID) },
                                     attributions: prepared.attributions.filter { !dropIDs.contains($0.key) },
                                     talkOverCueID: prepared.talkOverCueID.flatMap { dropIDs.contains($0) ? nil : $0 },
                                     trimmedCueIDs: prepared.trimmedCueIDs)
        result.droppedTimeCheck = prepared.droppedTimeCheck
        result.timeCheckAirTime = prepared.timeCheckAirTime
        result.timeCheck = prepared.timeCheck
        return .ready(result)
    }

    /// #347, at the take: a time-check line that aired would say the time it was rendered for.
    /// It is kept while it is still true within `timeCheckTolerance` (Echo, #347 follow-up), so a
    /// take just past a minute or a rounding edge keeps a correct line. Further off (a pause, a
    /// seek back), only that clip is dropped (`.stale`). A line that is not there was dropped earlier (its reason), had
    /// passed its render deadline (`.late`, set by `takeBreak`), or was still waiting or rendering (`.taken`). Every drop is set on the break and emitted.
    private func checkTimeCheck(_ timeCheck: DJPlannedTimeCheck, in prepared: PreparedDJBreak,
                                droppedEarlier: DJTimeCheckDropReason?) -> PreparedDJBreak {
        let id = timeCheck.cueID, k = prepared.afterTrack
        var result = prepared
        if let index = prepared.cues.firstIndex(where: { $0.id == id }) {
            guard !Self.timeCheckStillTrue(timeCheck, saying: prepared.cues[index].text,
                                           airTime: prepared.timeCheckAirTime, now: now()) else { return prepared }
            var cues = prepared.cues, clips = prepared.clips
            cues.remove(at: index)
            clips.removeAll { $0.cueID == id }
            // Shorter only: every cap still holds; the closing line and its marker are unchanged.
            result = PreparedDJBreak(afterTrack: k, cues: cues, clips: clips,
                                     attributions: prepared.attributions.filter { $0.key != id },
                                     talkOverCueID: prepared.talkOverCueID, trimmedCueIDs: prepared.trimmedCueIDs)
            result.droppedTimeCheck = DJTimeCheckDrop(cueID: id, reason: .stale)
        } else {
            result.droppedTimeCheck = DJTimeCheckDrop(cueID: id, reason: droppedEarlier ?? .taken)
        }
        if let drop = result.droppedTimeCheck { for observer in timeCheckDropObservers { observer(k, drop) } }
        return result
    }

    /// How far the clock at the take may be from the time-check line's expected air time (Echo).
    public static let timeCheckTolerance: TimeInterval = 90

    /// How far from its rounded time T each kind of line may air (Echo, #357): the rounding gap
    /// at the air time (up to 2 min) plus `timeCheckTolerance`.
    public static let timeCheckComingUpLead: TimeInterval = 210
    public static let timeCheckJustAfterLag: TimeInterval = 210
    public static let timeCheckOnSpread: TimeInterval = 120

    /// Whether a time-check line written for `airTime` may still air at `now`. Both must hold:
    /// - `now` is within `timeCheckTolerance` of `airTime` (either side);
    /// - what the line claims about its rounded time T (read at `airTime` in the planned check's
    ///   calendar) is still true at `now`, by direction (Echo, #357):
    ///   - "Almost / Coming up on T": −210 s ≤ now − T < 0 (never at or after T);
    ///   - "Just after T": 0 ≤ now − T ≤ 210 s (never before T);
    ///   - "It's T": |now − T| < 120 s.
    /// T is an instant, so midnight and the 12 h/24 h wrap need no special case. A daylight-saving
    /// gap or fold has no T (`roundedTime` is nil): the line is not true, including a cue whose
    /// words name the hour the paper rounding would have invented. The words must be the line
    /// rendered for `airTime`; anything else, or no air time, fails closed.
    nonisolated static func timeCheckStillTrue(_ timeCheck: DJPlannedTimeCheck, saying text: String,
                                               airTime: Date?, now: Date) -> Bool {
        guard let airTime, abs(now.timeIntervalSince(airTime)) <= timeCheckTolerance,
              timeCheck.text(at: airTime) == text,
              let claim = roundedTime(at: airTime, calendar: timeCheck.calendar) else { return false }
        let fromT = now.timeIntervalSince(claim.time)
        switch claim.relation {
        case .comingUp: return fromT >= -timeCheckComingUpLead && fromT < 0
        case .justAfter: return fromT >= 0 && fromT <= timeCheckJustAfterLag
        case .on: return abs(fromT) < timeCheckOnSpread
        }
    }

    /// The rounded time T a line read at `date` names, as an instant (the start of T's minute),
    /// and which way it rounded. `DJTimeCheck.roundedInstant`, the value the line was written from.
    nonisolated static func roundedTime(at date: Date, calendar: Calendar) -> (time: Date, relation: DJTimeCheckRelation)? {
        DJTimeCheck.roundedInstant(at: date, calendar: calendar).map { ($0.time, $0.relation) }
    }

    /// Cancels preparation for boundaries that will not happen (station change, queue replaced, stop).
    /// In-flight renders are cancelled (their cost reservations are released), prepared audio is
    /// discarded, and each dropped break is reported as `.skipped(.cancelled)` so no UI keeps
    /// showing a break that will not play. A late render finish is ignored.
    public func cancelAll() {
        let dropped = Set(tasks.keys).union(results.compactMap { if case .ready = $0.value { $0.key } else { nil } })
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        results.removeAll()
        planned.removeAll()
        timeChecks.removeAll()
        timeCheckDrops.removeAll()
        timeCheckDeadlines.removeAll()
        openForRearm.removeAll()
        rearmed.removeAll()
        taken.removeAll()
        breakOwner.removeAll()
        preparedWhileDenied.removeAll()
        for k in dropped.sorted() { emit(.skipped(afterTrack: k, .cancelled)) }
    }

    /// Test only. Suspends inside `noteBreakOwner` after the owner is recorded, so a cancel can land during that await.
    var testSuspendAfterNotingOwner: (@MainActor () async -> Void)?

    /// Test only. Installs the suspend above.
    public func noteOwnerSuspend(_ hook: @escaping @MainActor () async -> Void) {
        testSuspendAfterNotingOwner = hook
    }

    /// Records which intro generation owns the render at `k`. Set when that render begins.
    public func noteBreakOwner(_ owner: Int, afterTrack k: Int) async {
        breakOwner[k] = owner
        if let hook = testSuspendAfterNotingOwner { await hook() }
    }

    /// Cancels the render at `k` only when `owner` is still the generation that began it.
    /// A late cancel for an older intro does not touch a newer one on the same slot.
    public func cancelIfOwner(_ owner: Int, afterTrack k: Int) async {
        guard breakOwner[k] == owner else { return }
        let task = tasks.removeValue(forKey: k)
        let result = results.removeValue(forKey: k)
        planned[k] = nil
        timeChecks[k] = nil
        timeCheckDrops[k] = nil
        timeCheckDeadlines[k] = nil
        openForRearm.remove(k)
        rearmed.remove(k)
        taken.remove(k)
        if breakOwner[k] == owner { breakOwner[k] = nil }
        let wasReady = if case .ready? = result { true } else { false }
        task?.cancel()
        await task?.value
        guard breakOwner[k] == nil || breakOwner[k] == owner else { return }
        if task != nil || wasReady { emit(.skipped(afterTrack: k, .cancelled)) }
    }

    /// Cancels one boundary and waits until its render task has stopped, so a paid-voice
    /// reservation made for it is released before the caller starts another render.
    /// Same skip report as `cancelAll` when a render was in flight or audio was ready.
    public func cancelAndWait(afterTrack k: Int) async {
        let task = tasks.removeValue(forKey: k)
        let result = results.removeValue(forKey: k)
        planned[k] = nil
        timeChecks[k] = nil
        timeCheckDrops[k] = nil
        timeCheckDeadlines[k] = nil
        openForRearm.remove(k)
        rearmed.remove(k)
        taken.remove(k)
        let wasReady = if case .ready? = result { true } else { false }
        task?.cancel()
        await task?.value
        if task != nil || wasReady { emit(.skipped(afterTrack: k, .cancelled)) }
    }

    /// `cancelAll`, except the boundaries in `kept`: those keep rendering, or stay prepared.
    /// Only `DJBreakSession.stationChanged` passes a non-empty set, for a plain music break
    /// with no personal content (it can carry nothing a withdrawal or briefing-off removes).
    public func cancelAll(except kept: Set<Int>) {
        guard !kept.isEmpty else { return cancelAll() }
        let ready = results.compactMap { if case .ready = $0.value { $0.key } else { nil } }
        let dropped = Set(tasks.keys).union(ready).subtracting(kept)
        for k in Set(tasks.keys).union(results.keys).union(planned.keys) where !kept.contains(k) {
            tasks.removeValue(forKey: k)?.cancel()
            results[k] = nil
            planned[k] = nil
            timeChecks[k] = nil
            timeCheckDrops[k] = nil
            timeCheckDeadlines[k] = nil
        }
        // Stale marks are cleared as for a new queue (Sentinel #210), except a kept boundary:
        // that is the playing song's, and if the talk-over already took it early, a duplicate
        // `onSongStarted(k)` must still never render it a second time.
        taken.formIntersection(kept)
        openForRearm.formIntersection(kept)   // a dropped boundary can't be re-armed by a seek
        rearmed.formIntersection(kept)
        preparedWhileDenied.formIntersection(kept)
        for k in dropped.sorted() { emit(.skipped(afterTrack: k, .cancelled)) }
    }

    /// Drops any pending or prepared break built from these personal items (deleted or consent
    /// revoked), so their audio is never played. Pair with `AudioCache.purge(sourceItemIDs:)`.
    public func purge(sourceItemIDs: Set<UUID>) {
        for (k, djBreak) in planned where djBreak.cues.contains(where: { $0.sourceItemID.map(sourceItemIDs.contains) ?? false }) {
            tasks.removeValue(forKey: k)?.cancel()
            planned[k] = nil
            timeChecks[k] = nil
            timeCheckDrops[k] = nil
            timeCheckDeadlines[k] = nil
            results[k] = .skipped(.sourceRevoked)
            emit(.skipped(afterTrack: k, .sourceRevoked))
        }
    }

    /// Cloud-voice consent was withdrawn, or the 18+ answer is not a yes: every prepared break
    /// with a cloud clip is dropped as `.paidVoiceRevoked` (Echo's N2 on #395, #719). On-device
    /// breaks are kept. A render still in flight is left to `finish`, which refuses a cloud clip
    /// unless the answer is a yes. Returns the dropped boundaries.
    /// Pair with `VoiceRenderer.purgeCloudClips()`. -Nova
    @discardableResult
    public func dropCloudVoiceBreaks() -> [Int] {
        guard cloudVoiceWithdrawn || storedAgeDeniesCloud else { return [] }
        let dropped = results.compactMap { k, outcome -> Int? in
            guard case .ready(let prepared) = outcome, usesCloudVoice(prepared) else { return nil }
            return k
        }.sorted()
        for k in dropped {
            if case .ready(let prepared)? = results[k] { cloudVoiceDropped(k, prepared, timeCheckCueID: timeChecks[k]?.cueID) }
            tasks.removeValue(forKey: k)?.cancel()   // a time-check line still waiting for its window
            planned[k] = nil
            timeChecks[k] = nil
            timeCheckDrops[k] = nil
            timeCheckDeadlines[k] = nil
            results[k] = .skipped(.paidVoiceRevoked)
            emit(.skipped(afterTrack: k, .paidVoiceRevoked))
        }
        return dropped
    }

    /// Access was granted after boundary `k` was prepared on-device because the cloud-voice
    /// check was denied (Nova, #267: an 18+ "yes" mid-session). If `k` is still untaken, its
    /// result is a ready on-device break, and the check now allows the cloud voice, the result
    /// is cleared (no skip is reported) and `true` is returned so the session can prepare it
    /// again. Anything else: `false`, and the on-device break stays.
    public func releaseBreakPreparedWhileDenied(afterTrack k: Int) -> Bool {
        let ageAllows = paidVoiceAge.map { PaidVoiceAgeGate.allowsCloudVoice($0) } ?? !nilAgeDeniesCloud
        guard eligibleForUpgrade(k), !cloudVoiceWithdrawn, ageAllows, eligibleForUpgrade(k) else { return false }
        preparedWhileDenied.remove(k)
        tasks[k] = nil      // finished (its result is set); `prepare` needs the slot free
        results[k] = nil
        return true
    }

    private func eligibleForUpgrade(_ k: Int) -> Bool {
        guard preparedWhileDenied.contains(k), !taken.contains(k),
              case .ready(let ready)? = results[k] else { return false }
        return !usesCloudVoice(ready)
    }

    /// True when there is a consent check and it reads "not granted" now.
    /// The closure may also include the 18+ answer (#267): unanswered or no is a withdrawal.
    private var cloudVoiceWithdrawn: Bool { cloudVoiceConsent.map { !$0() } ?? false }

    /// A cloud clip may be kept only while the stored answer is yes. A wired store with any other
    /// answer denies. A nil provider denies on a cloud-voice preparer (`nilAgeDeniesCloud`, the
    /// fail-closed rule) and is not an age gate on any other preparer.
    private var ageAllowsCloudClip: Bool {
        if let paidVoiceAge { return PaidVoiceAgeGate.allowsCloudVoice(paidVoiceAge) }
        return !nilAgeDeniesCloud
    }

    /// The 18+ answer, when this preparer has one, is not a yes. See `ageAllowsCloudClip`.
    private var storedAgeDeniesCloud: Bool { !ageAllowsCloudClip }

    /// Whether any clip of `prepared` came from a route of this renderer that is not local and
    /// free (a cloud or paid voice). A cache hit carries the provider that rendered it, so cached
    /// cloud audio counts too. Bundled clips are not a renderer route and are left to their own gate.
    private func usesCloudVoice(_ prepared: PreparedDJBreak) -> Bool {
        !cloudProviderIDs.isEmpty && prepared.clips.contains { cloudProviderIDs.contains($0.audio.providerID) }
    }

    /// Reports a break dropped for cloud-voice consent, its cues counted by kind (Echo's N2 on #398).
    private func cloudVoiceDropped(_ k: Int, _ prepared: PreparedDJBreak, timeCheckCueID: UUID?) {
        guard !cloudVoiceDropObservers.isEmpty else { return }
        let counts = ExcludedCueCounts(dropped: prepared.cues, timeCheckCueID: prepared.timeCheck?.cueID ?? timeCheckCueID,
                                       kept: 0)
        for observer in cloudVoiceDropObservers { observer(k, counts) }
    }

    /// Sentinel's N2 on #398: the take found a cloud break after a decline, so a render may have
    /// cached a cloud clip after the decline's own purge. Deletes cached cloud clips again
    /// (on-device clips stay), in the background: the take never waits. -Nova
    private func repurgeCloudClips() {
        let cache = renderer.cache, keep = localProviderIDs, previous = cloudClipPurge
        cloudClipPurge = Task {
            await previous?.value
            await cache.purgeClips(keepingProviders: keep)
        }
    }

    /// Test hook: waits for the last take-time re-purge of cloud clips, if one started.
    func testAwaitCloudClipPurge() async { await cloudClipPurge?.value }
    /// Test hook: boundary `k`'s time-check bookkeeping (planned check, early drop, deadline).
    func testHasTimeCheckState(afterTrack k: Int) -> Bool {
        timeChecks[k] != nil || timeCheckDrops[k] != nil || timeCheckDeadlines[k] != nil
    }

    private func finish(_ k: Int, _ outcome: DJBreakOutcome, preparedWhileDenied denied: Bool = false) {
        guard results[k] == nil, tasks[k] != nil else { return }  // already taken, cancelled or purged
        // A cloud render that finishes after the 18+ answer is cleared must not be stored as ready.
        let outcome = revokeCloudClipUnlessAgeAllows(outcome, afterTrack: k)
        results[k] = outcome
        if denied, case .ready(let ready) = outcome, !usesCloudVoice(ready) {
            preparedWhileDenied.insert(k)
        } else {
            preparedWhileDenied.remove(k)
        }
        switch outcome {
        case .ready(let b): emit(.prepared(afterTrack: k, includesBriefing: b.includesBriefing, seconds: b.measuredSeconds))
        case .skipped(let reason): emit(.skipped(afterTrack: k, reason))
        }
    }

    /// A ready cloud break is `.skipped(.paidVoiceRevoked)` unless the age answer is yes right now.
    private func revokeCloudClipUnlessAgeAllows(_ outcome: DJBreakOutcome, afterTrack k: Int) -> DJBreakOutcome {
        guard case .ready(let prepared) = outcome, usesCloudVoice(prepared), !ageAllowsCloudClip else { return outcome }
        revokeCloudClip(k, prepared, timeCheckCueID: prepared.timeCheck?.cueID)
        return .skipped(.paidVoiceRevoked)
    }

    /// The `takeBreak` refusal: a cloud-voice render (a clip whose provider is a cloud route
    /// of this preparer) must not air when consent is withdrawn or the stored 18+ answer is
    /// not yes. A nil age denies on a cloud-voice preparer and is not a gate otherwise.
    private func cloudClipRevoked(_ prepared: PreparedDJBreak) -> Bool {
        usesCloudVoice(prepared) && (cloudVoiceWithdrawn || !ageAllowsCloudClip)
    }

    /// A staged station intro has already left `results`, so `takeBreak` will not see it again.
    /// Same refusal as `takeBreak`: counts the drop and re-purges cached cloud clips. The
    /// session reports `.paidVoiceRevoked`. Returns whether the intro must not air.
    public func revokeStagedCloudIntro(_ prepared: PreparedDJBreak) -> Bool {
        guard cloudClipRevoked(prepared) else { return false }
        revokeCloudClip(StationIntro.afterTrack, prepared, timeCheckCueID: prepared.timeCheck?.cueID)
        return true
    }

    /// Counts a revoked cloud clip and deletes cached cloud audio again. The take never waits.
    private func revokeCloudClip(_ k: Int, _ prepared: PreparedDJBreak, timeCheckCueID: UUID?) {
        cloudVoiceDropped(k, prepared, timeCheckCueID: timeCheckCueID)
        repurgeCloudClips()
    }

    private func emit(_ event: DJBreakEvent) { for observer in observers { observer(event) } }

    /// One pooled cap for the whole break (no separate closing cap).
    static func render(_ djBreak: DJBreak, renderer: VoiceRenderer, userID: String, stationID: String,
                       cap: Double, bundled: BundledClipResolver? = nil) async -> DJBreakOutcome {
        await render(djBreak, renderer: renderer, userID: userID, stationID: stationID,
                     cap: BreakCap(main: cap, closingCueID: nil, closing: 0), bundled: bundled)
    }

    static func render(_ djBreak: DJBreak, renderer: VoiceRenderer, userID: String, stationID: String,
                       cap: BreakCap, bundled: BundledClipResolver? = nil) async -> DJBreakOutcome {
        let first: (cues: [NarrationCue], clips: [RenderedClip], complete: Bool)
        switch await renderCues(djBreak, renderer: renderer, userID: userID, stationID: stationID, bundled: bundled,
                                stopWhenDiscarded: cap) {
        case .success(let pass): first = pass
        case .failure(let skip): return .skipped(skip.reason)
        }
        // A pass stopped early is already over the main cap on required clips and is never played.
        // A complete pass may still drop optional lines to fit (`BreakCap.fitting`).
        if first.complete, let fitted = cap.fitting((first.cues, first.clips)) { return ready(djBreak, fitted) }
        // Build 20: each cue can fit its own cap in a slower Enhanced or Premium voice while the
        // whole break runs past the cadence cap. Re-render the whole break once on the last route
        // (the standard on-device voice, $0), so every cue is in one voice, before skipping it.
        guard let fallback = renderer.lastRouteOnly, let last = fallback.routes.first,
              !first.clips.allSatisfy({ $0.audio.providerID == last.providerID && $0.audio.voiceID == last.voice.id }) else {
            return .skipped(.overBreakBudget)
        }
        // The fallback's first route is on-device, so the bundle never resolves on this retry.
        switch await renderCues(djBreak, renderer: fallback, userID: userID, stationID: stationID, bundled: bundled,
                                stopWhenDiscarded: nil) {
        case .success(let retry):
            return cap.fitting((retry.cues, retry.clips)).map { ready(djBreak, $0) } ?? .skipped(.overBreakBudget)
        case .failure(let skip): return .skipped(skip.reason)  // the retry's own reason (Fry, #158)
        }
    }

    private struct Skip: Error { let reason: DJBreakSkipReason }
    typealias Pass = (cues: [NarrationCue], clips: [RenderedClip])

    /// Measured-audio cap. `main` covers every clip except the closing clip, which has its own
    /// `closing` allowance while it is within it. Without a closing cue, `main` is the whole
    /// break's cap.
    ///
    /// P0 build 26 (-Fry): the closing line used to be capped at `closing` (4 s) even with
    /// talk-over off, so a 5 s closing line skipped the whole break as `.overBreakBudget` and
    /// the Studio showed "DJ voice unavailable". Now a closing clip over `closing` is never a
    /// skip on its own: it loses the talk-over marker and counts toward `main` with every other
    /// clip. Only a break whose clips still exceed `main` that way is skipped.
    struct BreakCap: Equatable, Sendable {
        let main: Double
        let closingCueID: UUID?
        let closing: Double
        /// Ordinary breaks: cap on every measured clip, closing line included. Nil: none.
        var whole: Double? = nil
        /// Clips that may be dropped to fit, in drop order (`DJBreak.optionalCueIDs`).
        var optional: [UUID] = []
        /// False: talk-over is off, so the closing line is never marked for talk-over.
        var talkOverEnabled = true

        func talkOver(_ enabled: Bool) -> BreakCap {
            var c = self
            c.talkOverEnabled = enabled
            return c
        }

        enum Fit: Equatable { case skip, keepMarker, dropMarker }

        /// `.skip`: over budget. `.keepMarker`: the planned talk-over marker stays (talk-over on,
        /// closing clip within `closing`). `.dropMarker`: the closing line plays as an ordinary
        /// line (talk-over off, or its clip is over `closing` and was counted in `main`).
        func fit(_ clips: [RenderedClip]) -> Fit {
            let closingClips = clips.filter { $0.cueID == closingCueID }
            let mainClips = clips.filter { $0.cueID != closingCueID }
            let mainSeconds = DJBreakPreparer.measured(mainClips), closingSeconds = DJBreakPreparer.measured(closingClips)
            if closingSeconds <= closing {
                guard mainSeconds <= main else { return .skip }
                return talkOverEnabled ? .keepMarker : .dropMarker
            }
            // Closing line over its allowance: an ordinary line, inside the main budget.
            guard mainSeconds + closingSeconds <= main else { return .skip }
            return .dropMarker
        }

        func fits(_ clips: [RenderedClip]) -> Bool { fit(clips) != .skip }

        /// Wall-clock length of the break for the `whole` cap: every measured clip plus the
        /// `talkOverGapSeconds` pause before the closing line whenever something plays before it.
        /// The gap is counted whether or not talk-over is on, so no break runs past `whole`.
        static func spokenSeconds(_ clips: [RenderedClip], closingCueID: UUID?) -> Double {
            let gap = clips.count > 1 && closingCueID != nil && clips.last?.cueID == closingCueID
                ? PreparedDJBreak.talkOverGapSeconds : 0
            return DJBreakPreparer.measured(clips) + gap
        }

        /// `pass` within every cap, after dropping optional clips (in `optional` order) while it
        /// is over. Never drops a required line (opener, closing). Nil: still over, skip.
        func fitting(_ pass: Pass) -> (pass: Pass, fit: Fit, trimmed: [UUID])? {
            var pass = pass, trimmed: [UUID] = [], queue = optional
            while true {
                let f = fit(pass.clips)
                if f != .skip, whole.map({ Self.spokenSeconds(pass.clips, closingCueID: closingCueID) <= $0 }) ?? true { return (pass, f, trimmed) }
                guard let id = queue.first(where: { id in pass.clips.contains { $0.cueID == id } }) else { return nil }
                queue.removeAll { $0 == id }
                pass.cues.removeAll { $0.id == id }
                pass.clips.removeAll { $0.cueID == id }
                trimmed.append(id)
            }
        }
    }

    fileprivate static func measured(_ clips: [RenderedClip]) -> Double { clips.reduce(0) { $0 + $1.audio.seconds } }

    private static func ready(_ djBreak: DJBreak, _ fitted: (pass: Pass, fit: BreakCap.Fit, trimmed: [UUID])) -> DJBreakOutcome {
        let kept = Set(fitted.pass.cues.map(\.id))
        return .ready(PreparedDJBreak(afterTrack: djBreak.afterTrack, cues: fitted.pass.cues, clips: fitted.pass.clips,
                                      attributions: djBreak.attributions.filter { kept.contains($0.key) },
                                      talkOverCueID: fitted.fit == .keepMarker ? djBreak.talkOverCueID : nil,
                                      trimmedCueIDs: fitted.trimmed))
    }

    /// Cues whose text may be sent as stitching context while `cue` renders. Routes that do not
    /// send context keep the plan (the request never carries it). A context-sending route omits
    /// a held-back time check and every optional line: the measured cap can still drop an
    /// optional, and that drop happens after this request, so a dropped line must not already
    /// have left as a neighbour. The cue itself stays, so its required neighbours resolve. The
    /// late time check is rendered after the fit and uses the lines that remain.
    private static func contextCues(for cue: NarrationCue, in djBreak: DJBreak, sendingContext: Bool) -> [NarrationCue] {
        guard sendingContext else { return djBreak.cues }
        let optional = Set(djBreak.optionalCueIDs)
        let heldBack = djBreak.timeCheck?.cueID
        let stable = Set(djBreak.cues.map(\.id).filter { !optional.contains($0) && $0 != heldBack })
        let included = stable.union([cue.id])
        return djBreak.cues.filter { included.contains($0.id) }
    }

    /// Renders every cue in order. With `stopWhenDiscarded` (the first pass), it stops making
    /// requests once the required clips already cannot fit, and returns `complete == false`, so
    /// later cues are not charged for a pass that will be thrown away and retried on the last
    /// on-device route (the remaining #293 / #646 spend fix):
    /// - the required clips other than the closing line already exceed the main cap;
    /// - or, when `cap.whole` is set, the required clips (opener and closing as rendered, still
    ///   excluding optionals) already exceed that whole-break cap, gap included.
    /// `BreakCap.fitting` can only drop optional lines from there, since clips only add seconds.
    /// Optional lines do not trigger the stop: they can still be trimmed and the pass kept.
    /// The retry runs with `stopWhenDiscarded: nil`.
    private static func renderCues(_ djBreak: DJBreak, renderer: VoiceRenderer, userID: String, stationID: String,
                                   bundled: BundledClipResolver?,
                                   stopWhenDiscarded cap: BreakCap?) async
        -> Result<(cues: [NarrationCue], clips: [RenderedClip], complete: Bool), Skip> {
        var cues: [NarrationCue] = []
        var clips: [RenderedClip] = []
        for var cue in djBreak.cues {
            // The only cancellation whose result is kept is the preparation deadline: takeBreak,
            // cancelAll and purge record their own outcome first and ignore this one.
            if Task.isCancelled { return .failure(Skip(reason: .timedOut)) }
            // A whole presenter line whose text hash is in the bundle plays the bundled clip, with
            // its measured seconds, and makes no proxy call. Anything else: today's path.
            // (One voice per break, if a later live clip falls to on-device, is a follow-up.)
            // Pro + consent are checked per cue inside gatedClip (fail closed).
            let resolved = await bundled?.gatedClip(for: cue, attribution: djBreak.attributions[cue.id], renderer: renderer)
            let result: Result<RenderedClip, VoiceRenderer.Failure>
            if let resolved { result = .success(resolved) }
            else {
                // Context is the lines that will air, not the whole plan. A held-back time check
                // and every optional line (the cap may trim it after this request) stay out. -Echo
                let breakCues = contextCues(for: cue, in: djBreak,
                                            sendingContext: renderer.routes.contains(where: \.sendsSpeechContext))
                result = await renderer.render(cue, userID: userID, stationID: stationID,
                                               attribution: djBreak.attributions[cue.id],
                                               breakCues: breakCues, breakAttributions: djBreak.attributions)
            }
            switch result {
            case .success(let clip):
                cue.renderedSeconds = clip.audio.seconds
                cue.voiceID = clip.audio.voiceID
                cue.providerID = clip.audio.providerID
                cue.audioCacheKey = clip.cacheKey
                cues.append(cue)
                clips.append(clip)
                // Optional lines may still be trimmed by `BreakCap.fitting`, so they do not
                // count toward either early stop.
                if let cap {
                    if measured(clips.filter { $0.cueID != cap.closingCueID && !cap.optional.contains($0.cueID) }) > cap.main {
                        return .success((cues, clips, false))
                    }
                    // The whole-break cap includes the closing line and the pause before it.
                    if let whole = cap.whole {
                        let required = clips.filter { !cap.optional.contains($0.cueID) }
                        if BreakCap.spokenSeconds(required, closingCueID: cap.closingCueID) > whole {
                            return .success((cues, clips, false))
                        }
                    }
                }
            case .failure(let failure):
                // A render cut short by the deadline is a timeout, whichever side of the race
                // (worker or timer) reports first.
                return .failure(Skip(reason: Task.isCancelled ? .timedOut : skipReason(failure)))
            }
        }
        return .success((cues, clips, true))
    }

    static func skipReason(_ failure: VoiceRenderer.Failure) -> DJBreakSkipReason {
        let results = failure.attempts.map(\.result)
        if results.contains(.overCostCap) { return .costCap }
        if !results.isEmpty, results.allSatisfy({ $0 == .timedOut }) { return .timedOut }
        return failure.reason == .overDuration ? .overDuration : .renderFailed
    }
}

extension DJSessionPlan {
    /// `ordinaryCapReport` plus what the measured-audio cap left out: optional lines trimmed at
    /// render time, and ordinary breaks skipped as `.overBreakBudget` (music-only boundary).
    public func capReport(afterBreaks outcomes: [Int: DJBreakOutcome]) -> OrdinaryBreakCapReport {
        capReport(afterBreaks: outcomes.mapValues(DJBreakCapOutcome.init))
    }

    /// The same report from the slim per-boundary values a session keeps (Sentinel's B1 on #603).
    public func capReport(afterBreaks outcomes: [Int: DJBreakCapOutcome]) -> OrdinaryBreakCapReport {
        var report = ordinaryCapReport
        for djBreak in breaks where !djBreak.hasBriefing {
            let k = djBreak.afterTrack
            guard let outcome = outcomes[k] else { continue }
            if let drop = outcome.droppedTimeCheck {
                report.droppedTimeChecks[k] = drop
            }
            if outcome.overBreakBudget {
                report.trimmedOptionalLines[k] = nil
                if !report.skippedOverCap.contains(k) { report.skippedOverCap.append(k) }
            } else if outcome.trimmedCount > 0 {
                report.trimmedOptionalLines[k, default: 0] += outcome.trimmedCount
            }
        }
        report.skippedOverCap.sort()
        return report
    }

    /// Merges preparation outcomes: briefing cues in a skipped break become explicit drops,
    /// so every original cue still has exactly one outcome.
    public func report(afterBreaks outcomes: [Int: DJBreakOutcome]) -> NarrationScheduleReport {
        var skipped: [UUID: NarrationDropReason] = [:]
        for djBreak in breaks {
            guard case .skipped(let reason)? = outcomes[djBreak.afterTrack] else { continue }
            for id in djBreak.briefingCueIDs { skipped[id] = reason == .overDuration ? .overDuration : .renderFailed }
        }
        return NarrationScheduleReport(entries: briefingReport.entries.map { entry in
            skipped[entry.cue.id].map { NarrationScheduleEntry(cue: entry.cue, outcome: .dropped($0)) } ?? entry
        })
    }
}
