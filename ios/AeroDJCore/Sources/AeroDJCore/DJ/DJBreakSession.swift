import Foundation

/// The one glue between the player and prepared narration: it plans the queue, starts
/// rendering each break while its song plays, applies station changes at song boundaries,
/// and hands the player a ready break (or nothing) without ever waiting.
///
/// The player reports three facts and plays what it is given:
/// - `songStarted(index:remaining:)` when a song starts (queue start, natural advance or skip),
/// - `naturalBoundary(afterTrack:)` when a song ends on its own: returns audio or nil (play music),
/// - `songCut(afterTrack:)` when the user skips or the queue changes.
/// Audio truth (`playbackStarted/Finished/Failed`) comes only from real audio callbacks.
///
/// Rules this enforces (see `docs/studio-presentation-contract.md`):
/// - speech renders during the song, before its boundary (`DJBreakPreparer.deadline`),
/// - routine breaks cap the main segment at `maxTransitionSeconds` (15 s) and the talk-over
///   closing line at `maxClosingSeconds` (4 s); briefing breaks at 45 s in total,
/// - late, failed, over-cap or revoked breaks are skipped: music never waits,
/// - tuner changes apply at the next boundary to *future* breaks; the playing song and the
///   break already preparing for it are untouched unless the change requires dropping them.
@MainActor
public final class DJBreakSession {
    private let preparer: DJBreakPreparer
    private let station: StationConfigurationModel
    private let dj: DJPresentationStore
    private let base: DJCadence
    /// Local hour for time-of-day phrasing. Nil (the app): read from `now()` in `calendar` each
    /// time a plan is written, so the single `now` seam drives it (#445, -Atlas).
    private let hour: (() -> Int)?
    /// Lane 2 time checks: the listener's calendar (time zone) and clock style. The plan only
    /// reserves a time-check slot; `DJBreakPreparer` writes and renders the line about 75 s
    /// before the boundary, from its own injected clock (Orion option (a), #347).
    private let calendar: Calendar
    private let clockStyle: DJClockStyle
    private var writer: DJScriptWriter
    private var tracks: [DJTrack] = []
    private var briefing: NarrationHandoff?
    private var breaks: [Int: DJBreak] = [:]
    private var plannedWith: DJCadence?
    /// The DJ personality the current plan was written in (its tone picks the copy bank).
    private var plannedPersonality: DJPersonality?
    /// #196 (-Fry): the device's Spanish voice inventory (#197). Empty, the default and today's
    /// only value, keeps every station's host English, so the tone is the personality's alone.
    private let spanishVoiceStyles: Set<SpanishVoiceStyle>

    /// The station's copy bank: its personality, hosted by its resolved host language (#196).
    private func stationTone() -> EditorialTone {
        .forStation(station.active, spanishVoiceStyles: spanishVoiceStyles)
    }
    /// #445 (-Atlas): the time of day (`DayPart`) the last plan was written in, and the one each
    /// planned break was written in. A break written in another day part than the clock's now
    /// (greeting, atmosphere, opener setup) is re-planned before it prepares and dropped at its
    /// boundary if it was already prepared: after a pause the DJ never says "good morning" at 2 PM.
    private var plannedDayPart: DayPart?
    private var breakDayParts: [Int: DayPart] = [:]
    /// The day part of the plan each boundary's break was handed to the preparer with (a later
    /// re-plan can change `breakDayParts[k]` while the preparer still holds the older audio).
    private var preparedDayParts: [Int: DayPart] = [:]
    /// Why the last `naturalBoundary` handed out no break, and whether the cadence had planned
    /// one there. Read-only; nothing decides on it (the P0 trace's boundary row reads it).
    public private(set) var lastNoBreak: (reason: DJBreakSkipReason, cadencePlanned: Bool)?
    /// Briefing cues already handed to the player: never planned again.
    private var deliveredBriefing: Set<UUID> = []
    /// Index of the song playing now; breaks after it may be replanned, its own may not.
    private var playing: Int?
    /// Bumped at the start of every `queueReordered` that suspends. A call that
    /// resumes and finds a newer value is stale: the later reorder owns `tracks`.
    private var reorderGeneration = 0
    /// Time left in the playing song, as last reported by `songStarted` or `songSeeked`,
    /// and when that snapshot was taken. `paidVoiceAccessChanged` subtracts
    /// `now() - snapshotAt` so a grant mid-song does not use a stale remaining (#267, Fry).
    /// A pause under-counts elapsed, which is the safe direction (less likely to start a
    /// cloud render that cannot finish before the boundary).
    private var playingRemaining: Duration?
    private var playingRemainingSnapshotAt: Date?
    private var changeTask: Task<Void, Never>?
    private var observing = false
    /// The break handed to the player at the last natural boundary, until its audio ends.
    private var onAir: (afterTrack: Int, sources: Set<UUID>, includesBriefing: Bool)?
    /// Set once `naturalBoundary` has taken boundary `k` and cleared on every return.
    /// `onAir` is written later, after the purge await, so a reorder in that gap
    /// must treat the boundary as already taken.
    private var boundaryInFlight: Int?
    /// True only during the station-intro hand-out, while `boundaryInFlight` is set
    /// and before the intro is marked on air. A reorder in that window is held.
    private var introHandOut = false
    /// The latest queue asked for while `introHandOut` is set. Cleared when applied.
    private var pendingIntroReorder: [DJTrack]?
    /// #318: the planned break handed out at `afterTrack` (its first cue). Template ids are
    /// recorded only once its lines have actually aired, then this is cleared with `onAir`.
    private var handedBreak: (afterTrack: Int, id: UUID)?
    /// Stops the DJ line on air. Same declaration as #67: PlayerView (82664c8) routes it to
    /// `InterludePlaybackAdapter.stopCurrentInterlude(reason:)`. `purge` calls it exactly once,
    /// and only when it removes a source the break on air depends on.
    /// If a purge hits the on-air break while this is nil, the stop is held and delivered once
    /// when a hook is set (unless that break has ended by then).
    public var onBreakMustStop: (@MainActor (InterludeStopReason, Int?) -> Void)? {
        didSet { deliverPendingStop() }
    }
    /// A stop for the break after `afterTrack` that found no hook installed.
    private var pendingStop: (afterTrack: Int, reason: InterludeStopReason)?
    /// Background `queueStarted` from a song tap. Cancelled on stop, detach, or a newer
    /// tap — not on commentary/briefing off (that lets setup finish with the new settings).
    private var queueSetupTask: Task<Void, Never>?
    /// `songStarted` arrived before background queue setup finished planning breaks.
    /// `heldAt` is when it arrived: the song keeps playing while setup runs, so the replay
    /// must subtract that time or the render deadline lands past the real boundary
    /// (build 22 P0: the afterTrack 0 break ran into `notReadyAtBoundary`, -Fry).
    private var pendingSongStart: (index: Int, remaining: Duration, heldAt: Date)?
    /// #304 (-Fry): songs that started with no usable duration. The app already logged
    /// `durationUnknown` at song start; their boundary reports that same reason, not `notPlanned`.
    private var durationUnknownSongs: Set<Int> = []
    /// #304 (-Fry, Echo's #116 finding): a no-duration song start that arrived while tap-first
    /// queue setup was pending. `queueStarted` clears `durationUnknownSongs` (old-queue marks
    /// must drop), so this one is re-inserted after it, the way `pendingSongStart` is replayed.
    private var pendingDurationUnknownSong: Int?
    /// #145 edge (Echo, #726; -Fry): the track ids of the queue MusicKit has loaded now (the app's
    /// `MusicKitService.queue`). Read only when a failed tap releases its reservation. Nil (not
    /// wired): a failed tap keeps the session's plan, as before.
    public var loadedQueueTrackIDs: (@MainActor () -> [String])?
    /// A scheduled tap setup whose `queueStarted` has not finished (its queue is loaded in
    /// MusicKit: the play succeeded or was held, `LoadedButDeferredStart`).
    private var unfinishedSetup: QueueSetupRequest?
    /// An unfinished setup that a newer reservation cancelled. If that newer tap fails while
    /// MusicKit still has this queue loaded, the session plans this queue again.
    private var supersededSetup: QueueSetupRequest?
    /// Integrations withdrawn since the kept-aside setup's tap; applied if it is replayed.
    private var supersededWithdrawn: Set<StationIntegration> = []
    /// True while `beginQueueInBackground`'s task has not finished `queueStarted`.
    private var queueSetupPending = false
    /// Bumped on every begin/cancel so a cancelled setup cannot clear a newer one.
    private var queueSetupGeneration = 0
    /// Integrations withdrawn while background tap setup was still applying the new queue.
    /// `queueStarted` strips tap-time sources/briefing for these so snapshots cannot re-introduce them.
    private var pendingWithdrawnIntegrations: Set<StationIntegration> = []
    /// Stale "up next" (-Fry): the station the planned queue belongs to, keyed the way
    /// `StationQueueFeed` decides a hand-off (`StationQueueKey`: seeds, reach, discovery).
    private var queueStation: QueueStation = .unknown
    /// The committed station when the pending queue was reserved, to catch a save that lands
    /// between the tap and `queueStarted` (the feed keys the queue inside `music.play`).
    private var reservedStation: StationQueueKey??
    /// Why the last plan's show opener left the time out, by the break's `afterTrack` (#358).
    /// Empty when that opener gave the time. A station change within 30 minutes of the last
    /// time check records `.spacing` here; the line itself is not planned.
    private var openerTimeOmissions: [Int: DJOpenerTimeCheckOmission] = [:]
    /// Planning-time ordinary-break cap report for the current queue, shifted to queue indices (#329).
    private var plannedCapReport = OrdinaryBreakCapReport()
    /// #200 (-Echo): planning-time briefing fact-line skip counts for the current queue, shifted
    /// to queue indices the same way as `plannedCapReport`.
    private var plannedBriefingFactSkips: [Int: FactCueCounts] = [:]
    /// Render-time outcomes taken at `naturalBoundary`, merged via `DJSessionPlan.capReport(afterBreaks:)` (#329).
    /// Only what that report reads (Sentinel's B1 on #603): never the prepared break, its cue text or its audio.
    private var breakOutcomes: [Int: DJBreakCapOutcome] = [:]
    /// Show opener on a new station (-Fry, #358, for Echo's #359): the `StationQueueKey` of the station
    /// the last queue was started for (outer nil: no queue yet). This is the value the feed records
    /// for every queue start (`StationQueueKey(committedDisplayed)`), and `queueStarted` reopens the
    /// show (`DJScriptWriter.greetAgain()`) only when its SEED part differs (Echo, #362): reach and
    /// discovery are tuning sliders on the same station, so their new queue keeps the show going.
    /// A refill, a re-queue or restart on the same station, a skip, or a genre, mood, personality,
    /// energy or briefing edit never re-greets (none is in the key; the feed starts no new queue for
    /// them). A tags-only station has no key (nil): two of them are told apart by the station id the
    /// caller passes (`openedStationID`, #568).
    private var openedStation: StationQueueKey??
    /// #568: the station id (`StationRef.id`) the last queue was started for, nil when the caller
    /// passed none. Only read when both the last and the new queue are tags-only (no key): two
    /// known, different ids re-greet; the same id (a re-tap, a re-queue, a tag edit) or an unknown
    /// one does not. Keyed stations still compare seeds only.
    private var openedStationID: String?
    /// Station intro (#442). One chain at a time: a new station cancels the render already
    /// in flight and does not start another until that render's voice reservation is released.
    private var stationIntroID: String?
    private var stationIntroGeneration = 0
    private var stationIntroClosed = false
    private var stationIntroChain: Task<Void, Never>?
    /// Appends are accepted only for this queue generation and epoch.
    private var stationAppendGeneration: Int?
    private var stationAppendEpoch: Int?
    private var stationAppendPending: [DJTrack] = []
    /// A ready intro waiting for the natural boundary that airs it. Not played over a song.
    private var stationIntroToAir: PreparedDJBreak?
    /// Skips reported for a station intro, for tests.
    var testReportedSkips: [(Int, DJBreakSkipReason)] = []
    /// The generation of the intro that last began, for tests.
    var testStationIntroGeneration: Int { stationIntroGeneration }

    /// Applies a station-intro cancel for `generation`, the way a late `reserveQueueSetup` would.
    func testCancelIntroRender(generation: Int) async {
        await preparer.cancelIfOwner(generation, afterTrack: StationIntro.afterTrack)
    }

    private func requestStop(afterTrack k: Int, _ reason: InterludeStopReason) {
        if let hook = onBreakMustStop { hook(reason, nil) } else { pendingStop = (k, reason) }
    }

    private func deliverPendingStop() {
        guard let pending = pendingStop, let hook = onBreakMustStop else { return }
        pendingStop = nil
        hook(pending.reason, nil)
    }
    /// Purges prepared and cached narration for sources that stop being narratable at a
    /// boundary (expiry). The app sets the same `NarrationPurger` the connections use.
    public var purger: (any NarrationPurging)?
    /// #199: Apple Music catalog facts for DJ commentary (the app sets the MusicKit adapter).
    /// Nil: no fact lines, and `queueStarted` does not wait for anything new.
    public var catalogFactsSource: (any CatalogTrackFactsSource)?
    /// #199: the longest `queueStarted` waits for catalog facts. Past it, the queue is planned
    /// without them (no fact is ever late-added to a planned break). Songs never wait: a song
    /// start during setup is held and replayed as before.
    public var catalogFactsTimeout: Duration = .milliseconds(1500)
    /// True once both the purger and the stop hook are set. Both app compositions check it
    /// before playback can start.
    public var isWiredForPurge: Bool { purger != nil && onBreakMustStop != nil }
    /// The personal items the briefing was built from, with their state when it was planned.
    /// Each boundary re-checks them against `now` (expiry), independent of `refresh()`.
    private var sources: [UUID: ConnectionItem] = [:]
    private let now: () -> Date
    /// #332 (-Fry): the once-a-day ledger. The app passes ONE instance and reads it back here for
    /// every `LiveQueueBriefing.provider` (song tap and station start), so all share the limit.
    public let personalUpdates: PersonalUpdateLedger
    /// #318: template ids of lines that aired, shared with the writer. Purged with the narration cache.
    let lineMemory: any SpokenLineMemoryStoring
    /// Personal cues of the break handed out at `afterTrack` not yet recorded on the ledger.
    /// #332 P1 (-Nova): a cue is recorded only when ITS line played to the end
    /// (`lineFinished`), or when the whole break finished naturally on a player that reports no
    /// per-line events (`playbackFinished`). The first clip starting records nothing: an intro or
    /// lead can precede the update, and a call, skip, failure or revoke before or during the
    /// update's own line leaves it unrecorded, so it keeps its chance later that day.
    /// `reportsLines`: the player said at `play` (`breakReportsLines`) that it reports each line, so
    /// only `lineFinished` lines count, even if the break ends `.finished` before any (#332 B1).
    private var handedOutPersonal: (afterTrack: Int, cues: [NarrationCue], reportsLines: Bool)?

    public init(preparer: DJBreakPreparer, station: StationConfigurationModel, dj: DJPresentationStore,
                base: DJCadence = .init(), seed: UInt64 = .random(in: .min ... .max),
                hour: (() -> Int)? = nil,
                now: @escaping () -> Date = { Date() },
                personalUpdates: PersonalUpdateLedger = PersonalUpdateLedger(),
                calendar: Calendar = .autoupdatingCurrent, clockStyle: DJClockStyle? = nil,
                extraLineSource: (any DJBreakExtraLineSource)? = nil,
                lineMemory: any SpokenLineMemoryStoring = InMemorySpokenLineMemoryStore(),
                spanishVoiceStyles: Set<SpanishVoiceStyle> = []) {
        self.preparer = preparer
        self.spanishVoiceStyles = spanishVoiceStyles
        self.now = now
        self.calendar = calendar
        self.clockStyle = clockStyle ?? DJClockStyle(locale: calendar.locale ?? .autoupdatingCurrent)
        self.personalUpdates = personalUpdates
        self.lineMemory = lineMemory
        self.station = station
        self.dj = dj
        self.base = base
        self.hour = hour
        // The station's DJ personality picks the copy bank (lane 4, docs/dj-persona.md). Only the
        // words change: no new data, request or provider (-Fry, agreed with Echo).
        self.writer = DJScriptWriter(cadence: station.active.cadence(base: base), seed: seed,
                                     tone: .forStation(station.active, spanishVoiceStyles: spanishVoiceStyles),
                                     shapes: .natural,
                                     lineMemory: lineMemory)
        // #401 (-Fry): the writer's optional extra line per natural break (Echo's
        // `FactExtraLineSource`: weather and local news). Nil, the default, plans exactly as before.
        self.writer.extraLineSource = extraLineSource
    }

    /// Forwards preparer events to the DJ status and follows station changes. Call once.
    public func start() async {
        if !observing {
            observing = true
            let dj = dj
            await preparer.observe { event in Task { @MainActor in dj.send(event.presentationEvent) } }
        }
        guard changeTask == nil else { return }
        let changes = station.changes()
        changeTask = Task { [weak self] in
            for await change in changes {
                guard let self, !Task.isCancelled else { return }
                await self.stationChanged(change)
                self.testOnStationChangeHandled?(change)
            }
        }
    }

    /// Schedules `queueStarted` in the background so a song tap can call `music.play` first.
    /// Cancels any in-flight setup from a prior tap. The returned task is also retained
    /// internally and cancelled on `stop`, `detach`, or a newer begin — not when commentary
    /// or the briefing turns off (setup finishes with the new station settings).
    /// Consent filtering in `queueStarted` is unchanged: personal cues still pass
    /// `mayBeNarrated` before they are planned.
    @discardableResult
    public func beginQueueInBackground(_ tracks: [DJTrack], briefing: NarrationHandoff? = nil,
                                       sources: [ConnectionItem] = [], stationName: String? = nil,
                                       stationID: String? = nil) -> Task<Void, Never> {
        beginQueueInBackground(reserveQueueSetup(), tracks, briefing: briefing, sources: sources,
                               stationName: stationName, stationID: stationID)
    }

    /// #116 (-Atlas): marks a new queue as pending *before* `music.play` is called, so a
    /// `songStarted` that MusicKit reports during `play` is held for the new queue instead of
    /// consulting the old queue's breaks. Cancels a prior tap's setup. Synchronous: no await
    /// separates the tap from this, so nothing can slip in between. Music never waits on it.
    public func reserveQueueSetup() -> QueueSetupReservation {
        // An unfinished setup this tap cancels is kept aside: its queue may still be what
        // MusicKit has if this tap fails (`releaseQueueSetup`). An older one already kept aside
        // stays until a newer setup is scheduled.
        if let unfinished = unfinishedSetup {
            supersededSetup = unfinished
            supersededWithdrawn.formUnion(pendingWithdrawnIntegrations)
        }
        unfinishedSetup = nil
        queueSetupTask?.cancel()
        queueSetupTask = nil
        pendingSongStart = nil
        pendingDurationUnknownSong = nil
        // A newer tap captures fresh sources; prior mid-setup withdrawals do not apply to it.
        // Withdrawals from here on (including during `play`) do apply.
        pendingWithdrawnIntegrations = []
        reservedStation = .some(StationQueueKey(station.committedDisplayed))
        queueSetupGeneration += 1
        queueSetupPending = true
        stationAppendPending = []
        stationAppendGeneration = nil
        // A new queue (station start, song tap, or search) must not let a station-intro
        // render finish only to be dropped. Cancel it before play; the song does not wait.
        cancelInFlightStationIntro()
        return QueueSetupReservation(generation: queueSetupGeneration)
    }

    /// Schedules `queueStarted` for a reservation. A reservation that a newer tap, `stop`,
    /// `detach` or `cancelBackgroundQueueSetup` replaced schedules nothing. A `songStarted`
    /// held since the reservation is replayed once the new queue is planned.
    @discardableResult
    public func beginQueueInBackground(_ reservation: QueueSetupReservation, _ tracks: [DJTrack],
                                       briefing: NarrationHandoff? = nil,
                                       sources: [ConnectionItem] = [],
                                       stationName: String? = nil,
                                       stationID: String? = nil) -> Task<Void, Never> {
        let generation = reservation.generation
        guard generation == queueSetupGeneration, queueSetupPending else { return Task {} }
        // This queue is now the one MusicKit has (or holds); an older one kept aside is not.
        supersededSetup = nil
        supersededWithdrawn = []
        unfinishedSetup = QueueSetupRequest(tracks: tracks, briefing: briefing, sources: sources,
                                            stationName: stationName, stationID: stationID,
                                            reservedStation: reservedStation)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, generation == self.queueSetupGeneration else { return }
            await self.queueStarted(tracks, briefing: briefing, sources: sources, stationName: stationName,
                                    stationID: stationID)
            guard !Task.isCancelled, generation == self.queueSetupGeneration else { return }
            self.unfinishedSetup = nil
            self.queueSetupPending = false
            if let index = self.pendingDurationUnknownSong {
                self.pendingDurationUnknownSong = nil
                self.durationUnknownSongs.insert(index)
            }
            if let pending = self.pendingSongStart {
                self.pendingSongStart = nil
                let held = max(0, self.now().timeIntervalSince(pending.heldAt))
                await self.songStarted(index: pending.index, remaining: pending.remaining - .seconds(held))
            }
        }
        queueSetupTask = task
        return task
    }

    /// `play` threw for this reservation: no new queue. Releases the hold so the old queue's
    /// song starts are handled again. A held start (from the failed play) is dropped.
    /// A replaced reservation does nothing.
    public func releaseQueueSetup(_ reservation: QueueSetupReservation) {
        guard reservation.generation == queueSetupGeneration, queueSetupTask == nil else { return }
        // #145 edge: this tap cancelled an earlier tap's unfinished setup. If MusicKit still has
        // that earlier queue loaded (this play failed before replacing it), plan it again, so the
        // session follows the loaded queue instead of the old plan. A song start held during this
        // tap is for that queue, so it is kept for the replay.
        if let earlier = supersededSetup {
            supersededSetup = nil
            let withdrawnSince = supersededWithdrawn.union(pendingWithdrawnIntegrations)
            supersededWithdrawn = []
            if let loaded = loadedQueueTrackIDs?(), !earlier.tracks.isEmpty,
               loaded.starts(with: earlier.tracks.map(\.id)) {
                let held = pendingSongStart
                let heldUnknown = pendingDurationUnknownSong
                let next = reserveQueueSetup()
                reservedStation = earlier.reservedStation
                pendingSongStart = held
                pendingDurationUnknownSong = heldUnknown
                pendingWithdrawnIntegrations = withdrawnSince
                beginQueueInBackground(next, earlier.tracks, briefing: earlier.briefing, sources: earlier.sources,
                                       stationName: earlier.stationName, stationID: earlier.stationID)
                return
            }
        }
        queueSetupGeneration += 1
        queueSetupPending = false
        reservedStation = nil
        pendingSongStart = nil
        pendingDurationUnknownSong = nil
        pendingWithdrawnIntegrations = []
    }

    /// Cancels in-flight background queue setup (and any pending songStarted replay).
    /// Call from skip/stop paths that must not leave voice rendering after the user leaves.
    public func cancelBackgroundQueueSetup() {
        queueSetupTask?.cancel()
        queueSetupTask = nil
        unfinishedSetup = nil
        supersededSetup = nil
        supersededWithdrawn = []
        pendingSongStart = nil
        pendingDurationUnknownSong = nil
        queueSetupGeneration += 1
        queueSetupPending = false
        reservedStation = nil
        // Cancelled setup never applies tap-time sources; do not poison a later tap.
        pendingWithdrawnIntegrations = []
    }

    /// Station-start intro (#442). Returns immediately. The first song must not wait on this,
    /// and the break never carries a talk-over, so it is not mixed into that song.
    ///
    /// Speech is rendered only by this session's `DJBreakPreparer` and `VoiceRenderer`, which
    /// reserve paid voice spend before the call and release it if the render is cancelled.
    /// A different `facts.id` cancels an intro render already in flight. The next render does
    /// not start until that cancellation has released its reservation, so rapid switches cannot
    /// fan out paid voice calls.
    ///
    /// Call `takeStationIntroAtSongStart(id:)` when the first song starts. That call does not
    /// wait. If the intro is not ready, it is skipped and reported through the preparer.
    public func beginStationIntro(_ facts: StationIntroFacts) {
        stationIntroClosed = false
        stationIntroID = facts.id
        stationIntroGeneration &+= 1
        let generation = stationIntroGeneration
        let previous = stationIntroChain
        let chain = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.stationIntroGeneration == generation, !self.stationIntroClosed else { return }
            await self.preparer.cancelAndWait(afterTrack: StationIntro.afterTrack)
            guard self.stationIntroGeneration == generation, !self.stationIntroClosed, !Task.isCancelled else { return }
            let cap = self.station.active.cadence(base: self.base).maxOpenerBreakSeconds
            guard let planned = StationIntro.planned(from: facts, capSeconds: cap) else {
                self.dj.send(.breakSkipped(afterTrack: StationIntro.afterTrack, .notPlanned))
                return
            }
            await self.preparer.noteBreakOwner(generation, afterTrack: StationIntro.afterTrack)
            // That await is a preparer hop. A cancel in it bumps the generation and finds no
            // render yet, so it releases nothing. Do not start one for the obsolete intro.
            guard self.stationIntroGeneration == generation, !self.stationIntroClosed, !Task.isCancelled else {
                await self.preparer.cancelIfOwner(generation, afterTrack: StationIntro.afterTrack)
                return
            }
            _ = await self.prepareBreak(planned.djBreak, deadline: .seconds(30), onDeviceOnly: planned.onDeviceOnly)
        }
        stationIntroChain = chain
    }

    /// The first song has started. Never waits on rendering and never talks over that song.
    /// Ready audio is returned with no talk-over marker; the caller must not play it over the
    /// song or hold the song for this call. Not ready: nil, and the preparer reports
    /// `.notReadyAtBoundary` (or `.notPlanned` when nothing was started).
    @discardableResult
    public func takeStationIntroAtSongStart(id: String) async -> PreparedDJBreak? {
        guard stationIntroID == id else { return nil }
        stationIntroClosed = true
        let outcome = await preparer.takeBreak(afterTrack: StationIntro.afterTrack)
        switch outcome {
        case .ready(let prepared):
            guard prepared.talkOverCueID == nil, prepared.talkOverStartSeconds == nil else {
                dj.send(.breakSkipped(afterTrack: StationIntro.afterTrack, .cancelled))
                lastNoBreak = (.cancelled, true)
                return nil
            }
            return prepared
        case .skipped(let reason):
            lastNoBreak = (reason, true)
            if reason == .notPlanned {
                dj.send(.breakSkipped(afterTrack: StationIntro.afterTrack, .notPlanned))
            }
            return nil
        }
    }

    /// A new queue: everything prepared for the old one is dropped, then the queue is planned
    /// with the active station's cadence. `briefing` is approved narration (may be nil);
    /// `sources` are the items its personal cues come from. A personal cue whose source is
    /// missing from `sources` or not narratable now is left out (fails closed). `stationID` is the
    /// queue's station (`StationRef.id`), nil when unknown; it only tells two tags-only stations
    /// apart for the show opener (#568).
    public func queueStarted(_ tracks: [DJTrack], briefing: NarrationHandoff? = nil,
                             sources: [ConnectionItem] = [], stationName: String? = nil,
                             stationID: String? = nil) async {
        if let hook = testBeforeQueueStarted {
            await hook()
            guard !Task.isCancelled else { return }
        }
        // A new queue never talks over its first song: the old queue's handed-out or speaking
        // line stops now, personal or not. Untagged, as in `purge`. Not `.sourceRevoked` (it
        // isn't one); there is no queue-change case, so the nearest non-revoke reason is used.
        if let live = onAir { requestStop(afterTrack: live.afterTrack, .interruption) }
        if stationIntroToAir != nil { stationIntroWasNotAired() }
        durationUnknownSongs = []
        await preparer.cancelAll()
        guard !Task.isCancelled else { return }
        if briefing != nil { await station.handle(.briefingWillPlan) }
        guard !Task.isCancelled else { return }
        // #199: catalog facts for this queue's `.catalog` tracks only (library and unknown ids are
        // never asked for). Bounded by `catalogFactsTimeout`; nothing, late or failed is `[:]`.
        var facts: [String: CatalogTrackFacts] = [:]
        if let source = catalogFactsSource {
            facts = await CatalogFactsFetch.facts(for: tracks, from: source, timeout: catalogFactsTimeout)
            guard !Task.isCancelled else { return }
        }
        writer.catalogFacts = facts
        self.tracks = tracks
        // A stop held for the old queue's break (no hook yet) has nothing left to stop; it must
        // not cancel a break of this queue later. Likewise the old queue's on-air break: a purge
        // of its sources must not stop this queue's break.
        pendingStop = nil
        onAir = nil
        handedOutPersonal = nil
        // #388: the old queue's exclusions belong to its station; the next `ratingChanged` sets them.
        excludedSongIDs = []
        self.sources = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Integrations withdrawn while this setup was in flight: drop their tap-time
        // ConnectionItem snapshots so mayBeNarrated fails closed (sources are snapshots,
        // not live consent — see ConnectionsPresentation.ConnectionItem.mayBeNarrated).
        let withdrawn = pendingWithdrawnIntegrations
        if !withdrawn.isEmpty {
            for (id, item) in self.sources where withdrawn.contains(item.integration) {
                self.sources[id] = nil
            }
            pendingWithdrawnIntegrations = []
        }
        let at = now()
        // Withdrawal during pending setup cleared briefing and recorded integrations;
        // never re-introduce the tap-time briefing after a withdrawal.
        if !withdrawn.isEmpty || !station.active.briefing.enabled {
            self.briefing = nil
        } else {
            self.briefing = briefing.map { b in
                NarrationHandoff(cues: b.cues.filter { mayBeNarrated($0, at: at) },
                                 maxSpokenSeconds: b.maxSpokenSeconds, experienceSeconds: b.experienceSeconds)
            }
        }
        deliveredBriefing = []
        // Lane 2: the old queue's breaks after the song playing now never air; the DJ's
        // anti-repeat and shape memory forget them (the ones that aired stay remembered).
        forgetPlanned(breaks.filter { $0.key > (playing ?? -1) }.map(\.value))
        playing = nil
        breaks = [:]
        preparedDayParts = [:]
        plannedCapReport = OrdinaryBreakCapReport()
        plannedBriefingFactSkips = [:]
        breakOutcomes = [:]
        // Same key the feed gives a new queue (`queueStarted(for: committedDisplayed)`). A save
        // since the reservation makes it uncertain, which fails closed (intros dropped).
        let committed = StationQueueKey(station.committedDisplayed)
        if let reserved = reservedStation, reserved != committed { queueStation = .unknown }
        else { queueStation = .known(committed) }
        reservedStation = nil
        // The name the opener and later station IDs speak. A usable name is this station's.
        // Seeds changed and the name is missing or unusable (no owner: `StationQueueOwner.tag`
        // is nil, and the UI shows "OnAirly"): drop the previous station's name. The same seeds
        // keep it, including a refill that passes no name. Set before the re-greet.
        let spokenName = stationName.flatMap(EditorialStationName.usable)
        let seedsChanged = openedStation.map { $0?.seeds != committed?.seeds } ?? false
        // #568: two tags-only stations (no key on either side) differ by their known station ids.
        let tagsOnlyStationChanged = openedStation.map { opened in
            opened == nil && committed == nil && stationID != nil && openedStationID != nil
                && stationID != openedStationID
        } ?? false
        let stationChanged = seedsChanged || tagsOnlyStationChanged
        if let spokenName {
            writer.stationName = spokenName
        } else if stationChanged {
            writer.stationName = DJScriptWriter.builtInStationName
        }
        // A different station opens the show again (#358). Its old queue's opener, if it already
        // aired, stays remembered by `forgetPlannedBreaks` above, so without this the new station
        // would start with no opener. Anti-repeat memory is kept (#472): the new opener won't
        // echo the last one, and a re-queue of the same seeds does not greet again. A time check
        // still inside 30 minutes is left out of that opener and reported as `.spacing`.
        if stationChanged { writer.greetAgain() }
        openedStation = .some(committed)
        openedStationID = stationID
        replan(from: 0, keepingThrough: -1)
        let queuedAppend = stationAppendPending
        stationAppendPending = []
        if stationAppendGeneration == queueSetupGeneration {
            adoptAppendedSongs(queuedAppend)
        }
    }

    /// The queue generation and epoch an append must name. Set when that queue is handed to
    /// the session (`beginQueueInBackground`'s reservation). A later station, tap, or search
    /// replaces them, so an append for the old queue is dropped.
    public func acceptStationAppends(generation: Int, queueEpoch: Int) {
        stationAppendGeneration = generation
        stationAppendEpoch = queueEpoch
    }

    /// Songs filled in behind a fast start. Plans breaks for them with the same `replan`
    /// a full queue uses. A generation or epoch that is not the current queue is ignored,
    /// and songs already in the plan are not planned again.
    public func appendStationSongs(_ songs: [DJTrack], generation: Int, queueEpoch: Int) {
        guard stationAppendGeneration == generation, stationAppendEpoch == queueEpoch else { return }
        guard queueSetupGeneration == generation, !songs.isEmpty else { return }
        if queueSetupPending {
            stationAppendPending.append(contentsOf: songs)
            return
        }
        adoptAppendedSongs(songs)
    }

    /// Adds songs the plan does not already have and plans only the new tail.
    /// A tail append reads the clock. If the time of day moved since the plan was written
    /// (paused at 8 AM, songs filled in at 2 PM), the breaks already queued are re-planned
    /// too. Planning only the new songs would stamp the plan as "now" and leave the next
    /// break greeting the morning, and a later resume would see nothing left to re-plan.
    private func adoptAppendedSongs(_ songs: [DJTrack]) {
        var seen = Set(tracks.map(\.id))
        let fresh = songs.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        let start = tracks.count
        let dayPartMoved = plannedDayPart.map { $0 != currentDayPart() } ?? false
        tracks.append(contentsOf: fresh)
        if dayPartMoved {
            writer.greetAgain()
            replanForNewDayPart(keepingThrough: playing ?? -1)
        } else {
            replan(from: max(0, start - 1), keepingThrough: start - 2)
        }
    }

    /// Stops a station-intro render that has not aired. Does not wait: the new song must not.
    private func cancelInFlightStationIntro() {
        let obsolete = stationIntroGeneration
        stationIntroClosed = true
        stationIntroID = nil
        stationIntroGeneration &+= 1
        if stationIntroToAir != nil { stationIntroWasNotAired() }
        Task { @MainActor [weak self] in
            // Only the generation that was rendering. A newer intro has already replaced the token.
            await self?.preparer.cancelIfOwner(obsolete, afterTrack: StationIntro.afterTrack)
        }
    }

    /// Holds a ready intro for the next natural boundary. Does not play it and does not render.
    public func stageStationIntro(_ prepared: PreparedDJBreak) {
        if stationIntroToAir != nil { stationIntroWasNotAired() }
        guard prepared.talkOverCueID == nil, prepared.talkOverStartSeconds == nil else {
            reportBreakSkipped(afterTrack: StationIntro.afterTrack, .cancelled, planned: true)
            return
        }
        stationIntroToAir = prepared
    }

    /// The boundary already has another break, or the intro must not air. Reports the skip.
    public func dropStagedStationIntro() {
        guard stationIntroToAir != nil else { return }
        stationIntroWasNotAired()
    }

    public func stationIntroWasNotAired() {
        stationIntroToAir = nil
        reportBreakSkipped(afterTrack: StationIntro.afterTrack, .cancelled, planned: true)
    }

    /// The station the planned queue belongs to. `unknown` fails closed.
    enum QueueStation: Equatable, Sendable {
        case known(StationQueueKey?)
        case unknown
    }

    /// Stale "up next" (-Fry, #301 -Echo): true when the song after this boundary may not be the
    /// planned `tracks[k + 1]`, because the station queue feed may hand off a new queue here.
    /// Mirrors `StationQueueFeed.takeForBoundary`: a hand-off needs a seeded active station whose
    /// key differs from the playing queue's — including a reported seedless queue (`.known(nil)`),
    /// which the feed replaces once the new seeded station is built. Fails closed on a change
    /// promoted at this boundary or an unknown queue station. Commentary, energy, genres, moods,
    /// personality and briefing edits never change the key, so they never count.
    nonisolated static func nextSongMayChange(queue: QueueStation, before: StationQueueKey?,
                                              after: StationQueueKey?) -> Bool {
        if before != after { return true }
        guard let after else { return false }          // no seeds: the feed keeps the queue
        switch queue {
        case .unknown: return true
        case .known(nil): return true                  // #301: reported seedless queue hands off once built
        case .known(let key?): return key != after
        }
    }

    /// True when any seed of the station is from the listener's library.
    nonisolated static func speaksOnDeviceOnly(_ configuration: StationConfiguration) -> Bool {
        configuration.seeds.contains { $0.source == .library }
    }

    /// The station intro took boundary `k`. The planned break is taken and not played.
    private func skipPlannedBreakForStationIntro(at k: Int, wasPlanned: Bool) async {
        if let planned = breaks.removeValue(forKey: k) { forgetPlanned([planned]) }
        breakDayParts[k] = nil
        preparedDayParts[k] = nil
        // The test stands in for a reorder landing in this await, after the planned
        // break is forgotten and before it is taken. Release does not await here.
        #if DEBUG
        await testBeforeStationIntroHandOut?()
        #endif
        _ = await preparer.takeBreak(afterTrack: k)
        guard wasPlanned else { return }
        reportBreakSkipped(afterTrack: k, .stationIntro, planned: true)
    }

    /// Forgets planned breaks. Debug builds record the boundaries for tests.
    private func forgetPlanned(_ discarded: [DJBreak]) {
        #if DEBUG
        testForgottenPlannedBreaks.append(contentsOf: discarded.map(\.afterTrack))
        #endif
        writer.forgetPlannedBreaks(discarded)
    }

    private func reportBreakSkipped(afterTrack k: Int, _ reason: DJBreakSkipReason, planned: Bool) {
        dj.send(.breakSkipped(afterTrack: k, reason))
        lastNoBreak = (reason, planned)
        testReportedSkips.append((k, reason))
    }

    /// The only `preparer.prepare` call (#154). `onDeviceOnly` is for the station intro's own
    /// facts (a library seed, or a station name). The active station's library-seed gate is
    /// always OR'd in, so neither a song break nor an intro can skip it.
    @discardableResult
    private func prepareBreak(_ djBreak: DJBreak, deadline: Duration, onDeviceOnly: Bool) async -> Bool {
        await preparer.prepare(djBreak, deadline: deadline, onDeviceOnly: onDeviceOnly || Self.speaksOnDeviceOnly(station.active))
    }

    /// #304: song `index` started with no usable duration (`PlaybackLog.songStartSkipReason`
    /// returned `durationUnknown`, and the app logged it). Nothing is planned or prepared; the
    /// song's boundary records `durationUnknown` in `lastNoBreak`, so the app does not log a
    /// second, misleading `notPlanned` line for the same missed break.
    /// While tap-first queue setup is pending (#116), the mark is held and applied after
    /// `queueStarted`, so the new queue's first song still logs only once.
    public func songStartedWithoutDuration(index: Int) {
        playing = index
        if queueSetupPending {
            pendingDurationUnknownSong = index
            if pendingSongStart?.index == index { pendingSongStart = nil }
            return
        }
        durationUnknownSongs.insert(index)
    }

    /// Song `index` started with `remaining` time left. Starts rendering its break, if one is
    /// planned and there is time to render before the boundary.
    /// When background queue setup has not finished planning yet, the start is held and
    /// replayed once `beginQueueInBackground` completes — the song itself is already playing.
    public func songStarted(index: Int, remaining: Duration) async {
        playing = index
        durationUnknownSongs.remove(index)
        notePlayingRemaining(remaining)
        // Queue identity not applied yet (tap played first; break prep still in flight).
        if queueSetupPending {
            if pendingDurationUnknownSong == index { pendingDurationUnknownSong = nil }
            pendingSongStart = (index, remaining, now())
            return
        }
        testLastSongStartRemaining = remaining
        await preparer.openBoundary(afterTrack: index)   // seeks may re-arm this boundary once (-Atlas)
        guard breaks[index] != nil, let deadline = DJBreakPreparer.deadline(remainingInSong: remaining) else { return }
        // Personality edits apply when a break starts preparing; re-plan this break if they did.
        await station.handle(.djBreakWillPrepare(afterTrack: index))
        replanIfCadenceChanged(after: index - 1)
        guard let djBreak = breaks[index] else { return }
        // Library-seed gate (#154): a station built from the listener's own library is spoken
        // on-device only, so no seed, song or artist from it reaches a cloud or paid voice.
        // #445: the tag goes with the render the preparer accepts. A duplicate start it ignores
        // (a render ready or in flight) keeps the tag of the audio it already holds.
        let part = breakDayParts[index]
        if await prepareBreak(djBreak, deadline: deadline, onDeviceOnly: false) {
            preparedDayParts[index] = part
        }
    }

    /// Song scrubbing (-Atlas): the user seeked within song `index`, which now has `remaining`
    /// left. The boundary itself is never moved here: it still comes only from the player's
    /// natural end, so a seek back never fires the break early and never drops it.
    /// - Seek back: a ready or rendering break is kept. One whose render timed out is re-armed
    ///   with the new deadline, at most once per boundary (see `DJBreakPreparer.rearm`).
    /// - Seek forward: a ready break is kept; a render in flight is kept and, if it cannot
    ///   finish, is skipped at the boundary. A planned break that never started rendering
    ///   starts now if `remaining` is still outside the render margin.
    /// While background queue setup is pending, the held song start takes the new `remaining`.
    public func songSeeked(index: Int, remaining: Duration) async {
        if queueSetupPending {
            // A seek reports `remaining` as of now, so the held time restarts here (#162).
            if pendingSongStart?.index == index { pendingSongStart = (index, remaining, now()) }
            return
        }
        notePlayingRemaining(remaining)
        guard playing == index, breaks[index] != nil,
              let deadline = DJBreakPreparer.deadline(remainingInSong: remaining),
              await preparer.mayRearm(afterTrack: index) else { return }
        // Same order as `songStarted`: personality edits apply when a break starts preparing.
        await station.handle(.djBreakWillPrepare(afterTrack: index))
        await testSeekResumed?()
        replanIfCadenceChanged(after: index - 1)
        // `playing` still reads `index` until the next song starts, so it cannot tell whether
        // the boundary went by while this seek was suspended. `rearm` re-checks inside the
        // preparer: a boundary that `takeBreak` or `cancelAll` closed is never re-armed.
        guard playing == index, let djBreak = breaks[index] else { return }
        // #445: the day part of the break handed to `rearm`, read before the await (a re-plan
        // while it is suspended must not relabel this render).
        let part = breakDayParts[index]
        // Library-seed gate (#154), read at re-arm time like `songStarted`.
        let rearmed = await preparer.rearm(djBreak, deadline: deadline, onDeviceOnly: Self.speaksOnDeviceOnly(station.active))
        await testRearmReturned?()
        if rearmed { preparedDayParts[index] = part }
    }

    /// Song `k` ended on its own. Applies pending station edits at this safe boundary, then
    /// returns the prepared break, or nil when there is none (the player plays music at once).
    /// `airStationIntro` is true only at that boundary, never from an early talk-over take:
    /// a staged intro then replaces this song's planned break (one break, no talk-over).
    public func naturalBoundary(afterTrack k: Int, airStationIntro: Bool = false) async -> PreparedDJBreak? {
        // The test stands in for a reorder a station edit sends while this await
        // is suspended. The boundary is not in flight yet, so that reorder applies.
        // Release does not await here.
        #if DEBUG
        await testBeforeSongBoundary?()
        #endif
        let stationBefore = StationQueueKey(station.active)
        await station.handle(.songBoundary(afterTrack: k))
        let stationAfter = StationQueueKey(station.active)
        let nextMayChange = Self.nextSongMayChange(queue: queueStation, before: stationBefore, after: stationAfter)
        // #301: do not adopt `stationAfter` onto `.known(nil)`; the session takes on the new key
        // only when the feed actually hands off and `queueStarted` runs.
        // The change stream is async; apply a cadence change here so the next song's break
        // is planned with it before `songStarted(index: k + 1)` arrives.
        replanIfCadenceChanged(after: k)
        let cadencePlanned = breaks[k] != nil
        lastNoBreak = nil
        if airStationIntro, let staged = stationIntroToAir {
            stationIntroToAir = nil
            if staged.talkOverCueID != nil || staged.talkOverStartSeconds != nil || nextMayChange {
                reportBreakSkipped(afterTrack: StationIntro.afterTrack, .cancelled, planned: cadencePlanned)
            } else {
                // The hand-out await sits before on-air. A reorder in that gap is
                // held, then applied with k kept taken: the queue from k + 1 follows
                // the new order, and k is not planned or prepared again. The
                // station-edit await above stays outside this flag.
                boundaryInFlight = k
                introHandOut = true
                await skipPlannedBreakForStationIntro(at: k, wasPlanned: cadencePlanned)
                var aired = PreparedDJBreak(afterTrack: k, cues: staged.cues, clips: staged.clips,
                                            attributions: staged.attributions)
                aired.talkOverCueID = nil
                let pending = endIntroHandOut()
                if let pending {
                    applyHeldIntroReorder(pending, keepingThrough: k)
                }
                onAir = (k, [], false)
                return aired
            }
        }
        boundaryInFlight = k
        defer { boundaryInFlight = nil }
        let taken = await preparer.takeBreak(afterTrack: k)
        let durationUnknown = durationUnknownSongs.remove(k) != nil
        if case .skipped(let reason) = taken {
            breakOutcomes[k] = DJBreakCapOutcome(.skipped(reason))
            lastNoBreak = (durationUnknown && reason == .notPlanned ? .durationUnknown : reason, cadencePlanned)
        }
        guard case .ready(let ready) = taken else { return nil }
        // #445 (-Atlas): prepared for another time of day (paused in the morning, resumed in the
        // afternoon): not handed out, music plays at once. The break is forgotten (it never aired,
        // so an unaired opener greets again) and the rest of the queue is re-planned for now.
        // Ready audio with no tag is of unknown day part: dropped too (fails closed).
        if preparedDayParts.removeValue(forKey: k) != currentDayPart() {
            if let stale = breaks.removeValue(forKey: k) { forgetPlanned([stale]) }
            breakDayParts[k] = nil
            replanForNewDayPart(keepingThrough: k)
            dj.send(.breakSkipped(afterTrack: k, .cancelled))
            lastNoBreak = (.cancelled, cadencePlanned)
            return nil
        }
        // Consent or expiry may have changed since the break was rendered, with no refresh():
        // re-check every source at `now`, purge what may no longer be narrated, drop its cues.
        let at = now()
        let lapsed = Set(sources.values.filter { !$0.mayBeNarrated(at: at) }.map(\.id))
            .union(ready.cues.filter { !mayBeNarrated($0, at: at) }.compactMap(\.sourceItemID))
        if !lapsed.isEmpty {
            if let purger { await purger.purge(sourceItemIDs: lapsed) } else {
                purge(sourceItemIDs: lapsed)
                await preparer.purge(sourceItemIDs: lapsed)
            }
        }
        // Re-check after the awaits: a source revoked, expired, demoted or blocked while this
        // call was suspended (before the on-air marker exists) is not handed out either.
        let handOut = now()
        // Stale "up next": the intro was written for `tracks[k + 1]` of the planned queue. If the
        // station may hand off a new queue here, drop exactly the cues attributed to that track.
        let staleNext: String? = nextMayChange && tracks.indices.contains(k + 1) ? tracks[k + 1].id : nil
        func namesStaleNext(_ cue: NarrationCue) -> Bool {
            guard let staleNext, case .trackMetadata(let ids, _)? = ready.attributions[cue.id] else { return false }
            return ids.contains(staleNext)
        }
        // #388 (Echo's #387 N2, -Nova): a song the station now leaves out drops exactly the cues
        // attributed to it, not the whole break: briefing items and a time check never name a song.
        func namesExcluded(_ cue: NarrationCue) -> Bool {
            guard !excludedSongIDs.isEmpty, case .trackMetadata(let ids, _)? = ready.attributions[cue.id] else { return false }
            return !excludedSongIDs.isDisjoint(with: ids)
        }
        let allowed = ready.cues.filter { cue in
            (cue.sourceItemID.map { !lapsed.contains($0) } ?? true) && mayBeNarrated(cue, at: handOut)
                && !namesStaleNext(cue)
        }
        let cues = allowed.filter { !namesExcluded($0) }
        if cues.count != allowed.count {
            // Echo's #396 room N1: counts only, for the P0 trace (the app's hook).
            onExcludedCuesDropped?(k, ExcludedCueCounts(dropped: allowed.filter(namesExcluded),
                                                        timeCheckCueID: ready.timeCheck?.cueID, kept: cues.count))
        }
        // Commentary or the briefing turned off while this call was suspended (before the
        // on-air marker exists, so `stationChanged` had nothing to stop): not handed out.
        if station.active.commentary == .off
            || (ready.includesBriefing && !station.active.briefing.enabled) {
            dj.send(.breakSkipped(afterTrack: k, .cancelled))
            lastNoBreak = (.cancelled, cadencePlanned)
            return nil
        }
        if ready.includesBriefing, !cues.contains(where: \.isContent) {
            // Nothing personal left to say: music plays at once.
            dj.send(.breakSkipped(afterTrack: k, .sourceRevoked))
            lastNoBreak = (.sourceRevoked, cadencePlanned)
            return nil
        }
        if cues.isEmpty {
            // Only the stale intro was left: nothing true to say, music plays at once.
            dj.send(.breakSkipped(afterTrack: k, .cancelled))
            lastNoBreak = (.cancelled, cadencePlanned)
            return nil
        }
        let kept = Set(cues.map(\.id))
        var prepared = cues.count == ready.cues.count ? ready : PreparedDJBreak(
            afterTrack: k, cues: cues, clips: ready.clips.filter { kept.contains($0.cueID) },
            attributions: ready.attributions.filter { kept.contains($0.key) },
            // Kept only if the closing cue survived; the hooks recompute from the kept clips.
            talkOverCueID: ready.talkOverCueID.flatMap { kept.contains($0) ? $0 : nil },
            trimmedCueIDs: ready.trimmedCueIDs)
        if prepared != ready {
            prepared.droppedTimeCheck = ready.droppedTimeCheck
            if let check = ready.timeCheck, kept.contains(check.cueID) {
                // The time-check line survived: keep what a resume re-checks it with (#379 N1).
                prepared.timeCheck = check
                prepared.timeCheckAirTime = ready.timeCheckAirTime
            }
        }
        breakOutcomes[k] = DJBreakCapOutcome(.ready(prepared))
        deliveredBriefing.formUnion(prepared.cues.filter(\.isContent).map(\.id))
        // The writer's id is the planned break's first cue, even if a later filter dropped it.
        if let id = breaks[k]?.cues.first?.id { handedBreak = (k, id) }
        // #332: recorded on the ledger per line, once that line has played (`lineFinished`).
        let personal = prepared.cues.filter { $0.isContent && $0.sourceItemID != nil }
        handedOutPersonal = personal.isEmpty ? nil : (k, personal, false)
        onAir = (k, Set(prepared.cues.compactMap(\.sourceItemID)), ready.includesBriefing)
        return prepared
    }

    /// Planning- and render-time ordinary-break cap report for the current queue (#329).
    /// Merges `plannedCapReport` with render-time trims, `.overBreakBudget` skips, and dropped
    /// time checks via `DJSessionPlan.capReport(afterBreaks:)`.
    public var ordinaryCapReport: OrdinaryBreakCapReport {
        var plan = DJSessionPlan(
            breaks: breaks.values.sorted { $0.afterTrack < $1.afterTrack },
            briefingReport: NarrationScheduleReport(entries: []))
        plan.ordinaryCapReport = plannedCapReport
        return plan.capReport(afterBreaks: breakOutcomes)
    }

    /// #200 (-Echo): planning-time briefing fact-line skip counts for the current queue.
    /// Copied from each `DJSessionPlan.briefingFactSkips`, shifted by the plan's queue offset.
    public var briefingFactSkips: [Int: FactCueCounts] { plannedBriefingFactSkips }

    /// DJ talk-over (-Fry): whether boundary `k`'s break is rendered, without taking it. The
    /// talk-over takes the break early (through `naturalBoundary`, so every consent re-check
    /// still runs) only when this is true; otherwise the boundary hands it out as today.
    public func breakIsReady(afterTrack k: Int) async -> Bool {
        await preparer.isReady(afterTrack: k)
    }

    /// DJ talk-over (-Fry): a break the talk-over took early and will not play (seek back out
    /// of the outro, skip, pause, new queue). Not a voice failure: the Studio goes idle.
    public func talkoverDropped(afterTrack k: Int) {
        endOnAir(k)
        dj.send(.breakSkipped(afterTrack: k, .cancelled))
    }

    /// Songs still queued that the station now leaves out, from the app's station queue (#388,
    /// -Nova). Song IDs only: nothing says why. Replaces the last set, so an Undo puts the cues back. `naturalBoundary` drops exactly the cues attributed to these songs
    /// (`SpokenAttribution.trackMetadata`) after its last await. IDs only; never logged.
    public private(set) var excludedSongIDs: Set<String> = []
    /// Echo's #396 room N1: `naturalBoundary` dropped cues for `excludedSongIDs` at boundary `k`.
    /// Counts by kind only (the app writes a P0 diag row). Never given a cue, an ID or text.
    public var onExcludedCuesDropped: (@MainActor (_ afterTrack: Int, ExcludedCueCounts) -> Void)?
    public func songsExcluded(_ songIDs: Set<String>) {
        excludedSongIDs = songIDs
    }

    /// The upcoming queue was reordered and the song after `playing` changed.
    /// The playing song stays at `playing`. A prepared break for it names the old
    /// next song, so that audio is dropped through `DJBreakPreparer.cancelAndWait`
    /// and the break is planned again for the new order.
    ///
    /// A break already on air, or a boundary that has taken its break and not
    /// yet marked it on air, is left alone. Every call bumps a generation before
    /// any early return, so an older call suspended in `cancelAndWait` cannot
    /// write over a later one, including a later call that restores the order
    /// and then returns. If the playing index moves during the hop, the new
    /// order is applied again after the song now playing. This does not cut the
    /// playing song: no `songCut`, no `takeBreak(natural: false)`, no `requestStop`.
    public func queueReordered(_ tracks: [DJTrack]) async {
        reorderGeneration &+= 1
        await runReorder(tracks, generation: reorderGeneration, suspend: true)
    }

    /// True when boundary `playing` has been handed out or is between take and on-air.
    private func reorderBlocked(at playing: Int) -> Bool {
        onAir?.afterTrack == playing || boundaryInFlight == playing
    }

    /// While the intro hand-out flag is set, keep this queue and drop nothing.
    /// The latest call replaces the one before it. Returns whether it was held.
    private func holdIntroReorder(_ tracks: [DJTrack], playing: Int) -> Bool {
        guard introHandOut, boundaryInFlight == playing else { return false }
        pendingIntroReorder = tracks
        return true
    }

    /// Clears the intro hand-out flag and returns the queue to apply, if any.
    private func endIntroHandOut() -> [DJTrack]? {
        introHandOut = false
        boundaryInFlight = nil
        let pending = pendingIntroReorder
        pendingIntroReorder = nil
        return pending
    }

    /// Applies a reorder that waited out the intro. Boundary `keepingThrough` already
    /// aired, so it stays taken: the playing song is kept at `k` and the feed's
    /// songs after it follow, even when that song sat at another index in the feed.
    /// Only the breaks after `k` are replanned. This does not call `queueReordered`,
    /// which would prepare `k` again.
    private func applyHeldIntroReorder(_ tracks: [DJTrack], keepingThrough k: Int) {
        guard let playing = self.playing, playing == k,
              self.tracks.indices.contains(playing),
              let aligned = aligned(tracks, playingID: self.tracks[playing].id, playedCount: k) else { return }
        self.tracks = aligned
        replan(from: k + 1, keepingThrough: k)
    }

    /// `proposed` with the song now playing kept at `playedCount`, and the
    /// proposed songs that follow that song placed after it.
    private func aligned(_ proposed: [DJTrack], playingID: String, playedCount: Int) -> [DJTrack]? {
        guard self.tracks.count >= playedCount,
              let at = proposed.firstIndex(where: { $0.id == playingID }) else { return nil }
        return Array(self.tracks.prefix(playedCount)) + [proposed[at]] + Array(proposed.dropFirst(at + 1))
    }

    private func runReorder(_ tracks: [DJTrack], generation: Int, suspend: Bool) async {
        guard reorderGeneration == generation else { return }
        // Hold the feed as given, including one whose playing song is not at `playing`.
        // `applyHeldIntroReorder` lines that song up, the same way `aligned` does here.
        if let playing = self.playing, holdIntroReorder(tracks, playing: playing) { return }
        guard let playing = self.playing,
              self.tracks.indices.contains(playing),
              tracks.indices.contains(playing),
              tracks[playing].id == self.tracks[playing].id else { return }
        if reorderBlocked(at: playing) { return }
        let oldNext = self.tracks.indices.contains(playing + 1) ? self.tracks[playing + 1].id : nil
        let newNext = tracks.indices.contains(playing + 1) ? tracks[playing + 1].id : nil
        guard oldNext != newNext else { return }

        if suspend { await testReorderBoundaryWon?() }
        guard reorderGeneration == generation else { return }
        guard let now = self.playing, self.tracks.indices.contains(now) else { return }
        if holdIntroReorder(tracks, playing: now) { return }
        if reorderBlocked(at: now) { return }
        if now != playing {
            if !reorderBlocked(at: playing) {
                await preparer.cancelAndWait(afterTrack: playing)
            }
            guard reorderGeneration == generation else { return }
            guard let later = self.playing, self.tracks.indices.contains(later),
                  !reorderBlocked(at: later),
                  let realigned = aligned(tracks, playingID: self.tracks[later].id, playedCount: later) else { return }
            // Same generation, so a newer call that started during the hop still wins.
            // `suspend` stays false so this continuation does not re-enter the test hook.
            await runReorder(realigned, generation: generation, suspend: false)
            return
        }

        await preparer.cancelAndWait(afterTrack: playing)
        guard reorderGeneration == generation else { return }
        if self.playing != playing || reorderBlocked(at: playing) {
            if let later = self.playing, holdIntroReorder(tracks, playing: later) { return }
            guard reorderGeneration == generation, let later = self.playing,
                  self.tracks.indices.contains(later), !reorderBlocked(at: later),
                  let realigned = aligned(tracks, playingID: self.tracks[later].id, playedCount: later) else { return }
            await runReorder(realigned, generation: generation, suspend: false)
            return
        }
        guard self.tracks.indices.contains(playing),
              self.tracks[playing].id == tracks[playing].id else { return }

        self.tracks = tracks
        replan(from: playing, keepingThrough: playing - 1)
        guard let remaining = playingRemainingNow(),
              let djBreak = breaks[playing],
              let deadline = DJBreakPreparer.deadline(remainingInSong: remaining) else { return }
        // `cancelAndWait` closed the boundary `songStarted` had opened.
        await preparer.openBoundary(afterTrack: playing)
        let part = breakDayParts[playing]
        if await prepareBreak(djBreak, deadline: deadline, onDeviceOnly: false) {
            preparedDayParts[playing] = part
        }
    }

    /// The player already moved off song `finished` onto `playedIndex` (an inserted tail
    /// Shuffle or a queue replace caught too late). Drop every unheard break from `finished`
    /// up to, but not including, `playedIndex`. A break that is on air or in flight stays,
    /// and the plan after it is rebuilt around that. This is not a skip: nothing is cut,
    /// and `songCut` is not used.
    ///
    /// When `playedIndex` is nil, or at or before `finished`, the song on the player is not
    /// a later queue entry. `songStarted` does not run, so `playing` stays on `finished`
    /// until the next poll reports the real song. That is intended: there is no queue index
    /// to adopt.
    public func recoverPlayedTail(finished: Int, playedIndex: Int?, tracks newTracks: [DJTrack],
                                  remaining: Duration) async {
        // Same contract as `queueReordered`: a call already suspended in `cancelAndWait`
        // still holds the old generation and must not write its order over this one.
        reorderGeneration &+= 1
        let generation = reorderGeneration
        if introHandOut, boundaryInFlight == finished { pendingIntroReorder = nil }
        // An index at or before `finished` is a song the listener already heard
        // (a repeated id matched the earlier copy). Treat it as no adopt.
        let forward = playedIndex.flatMap { $0 > finished ? $0 : nil }
        let end = forward ?? (finished + 1)
        if end > finished {
            for k in finished..<end {
                guard reorderGeneration == generation else { return }
                // On air, or `naturalBoundary` has taken it and not yet marked it on air.
                if reorderBlocked(at: k) { continue }
                if let stale = breaks.removeValue(forKey: k) {
                    writer.forgetPlannedBreaks([stale])
                }
                breakDayParts[k] = nil
                preparedDayParts[k] = nil
                await preparer.cancelAndWait(afterTrack: k)
            }
        }
        guard reorderGeneration == generation else { return }
        guard !newTracks.isEmpty else { return }
        self.tracks = newTracks
        if let forward, newTracks.indices.contains(forward) {
            replan(from: forward, keepingThrough: forward - 1)
            await songStarted(index: forward, remaining: remaining)
        } else {
            let from = min(finished + 1, newTracks.count)
            guard from < newTracks.count else { return }
            replan(from: from, keepingThrough: from - 1)
        }
    }

    /// Song `k` was cut (skip, queue change): its break is dropped, never played after a cut song.
    public func songCut(afterTrack k: Int) async {
        if stationIntroToAir != nil { stationIntroWasNotAired() }
        _ = await preparer.takeBreak(afterTrack: k, natural: false)
    }

    /// Player audio callbacks. `playbackStarted` only once DJ audio is actually audible.
    /// #332 P1: nothing is recorded here; audio starting says nothing about the update's own line.
    public func playbackStarted(afterTrack k: Int) {
        dj.send(.playbackStarted(afterTrack: k))
    }

    /// #332 P1 (-Nova): the line for `cueID` of the break at `afterTrack` played to its end. A
    /// personal update on it counts toward the daily limit and the gap now; any other line, or
    /// a line of another break, records nothing.
    public func lineFinished(afterTrack k: Int, cueID: UUID) {
        // #318: a line that played to its end, personal or not. Ordinary breaks have no personal cue.
        writer.noteCueFinished(handedID(k), cueID)
        guard var aired = handedOutPersonal, aired.afterTrack == k else { return }
        aired.reportsLines = true
        if let index = aired.cues.firstIndex(where: { $0.id == cueID }) {
            personalUpdates.recordAired([aired.cues.remove(at: index)], at: now())
        }
        handedOutPersonal = aired.cues.isEmpty ? nil : aired
    }

    /// #332 B1 (-Nova): the break at `afterTrack` will report its lines; set before any can end.
    public func breakReportsLines(afterTrack k: Int) {
        if handedOutPersonal?.afterTrack == k { handedOutPersonal?.reportsLines = true }
        writer.markLineReporting(break: handedID(k))
    }

    /// The whole break ended `.finished`. The app's boundary and talk-over players always report
    /// lines at `play` (`.reportsLines` / `breakReportsLines`), including on a cue-id mismatch,
    /// which reports lines with no ids so nothing counts as aired (fail closed; #414 / #424).
    /// Only `lineFinished` lines count; a `.finished` here (also how a stale or withdrawn resume
    /// ends, with lines never played) records nothing more. The `!reportsLines` fallback below is
    /// not reachable from the app; it remains for tests and any future player that does not report.
    public func playbackFinished(afterTrack k: Int) {
        if let aired = handedOutPersonal, aired.afterTrack == k, !aired.reportsLines {
            handedOutPersonal = nil
            personalUpdates.recordAired(aired.cues, at: now())
        }
        // A player that reports lines has already named the ones that finished. Otherwise the
        // whole break played through, and that is what the next session avoids.
        writer.finishAiredBreak(handedID(k), wholeIfUnreported: true)
        endOnAir(k)
        dj.send(.playbackFinished(afterTrack: k))
    }
    /// The break was stopped by a consent revoke. Not a voice failure (the Studio shows it as
    /// finished), but lines it cut never played: only `lineFinished` lines count.
    public func playbackRevoked(afterTrack k: Int) {
        writer.finishAiredBreak(handedID(k), wholeIfUnreported: false)
        endOnAir(k)
        dj.send(.playbackFinished(afterTrack: k))
    }
    public func playbackFailed(afterTrack k: Int) {
        writer.finishAiredBreak(handedID(k), wholeIfUnreported: false)
        endOnAir(k)
        dj.send(.playbackFailed(afterTrack: k))
    }

    /// #318: consent withdrawal and data reset. Next to the narration-cache purge. Template ids only.
    public func purgeSpokenLineMemory() { lineMemory.purge() }

    private func handedID(_ k: Int) -> UUID? { handedBreak?.afterTrack == k ? handedBreak?.id : nil }

    private func endOnAir(_ k: Int) {
        if onAir?.afterTrack == k { onAir = nil }
        if handedBreak?.afterTrack == k { handedBreak = nil }
        if handedOutPersonal?.afterTrack == k { handedOutPersonal = nil }   // lines not finished: not aired
        if pendingStop?.afterTrack == k { pendingStop = nil }   // nothing left to stop
    }

    /// Playback stopped or the session ended: nothing prepared may play later.
    public func stop() async {
        cancelBackgroundQueueSetup()
        await preparer.cancelAll()
        breaks = [:]
        breakDayParts = [:]
        preparedDayParts = [:]
        plannedCapReport = OrdinaryBreakCapReport()
        plannedBriefingFactSkips = [:]
        breakOutcomes = [:]
        playing = nil
        onAir = nil
        handedOutPersonal = nil
        pendingStop = nil
        dj.send(.sessionStopped)
    }

    /// Personal items deleted or revoked: they leave the briefing and every break planned from
    /// them is re-planned without them, so they can never start rendering later. Called by
    /// `NarrationPurger` before the preparer and cache are purged.
    public func purge(sourceItemIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { sources[id] = nil }
        // #145 edge: a tap setup that may be replayed (`releaseQueueSetup`) must not bring
        // these items back with its tap-time sources or briefing.
        unfinishedSetup = unfinishedSetup?.purging(ids)
        supersededSetup = supersededSetup?.purging(ids)
        // A break already playing that speaks about these items stops now, in this call.
        // The handed-out (pending) or playing break counts: `onAir` is set when it is handed out.
        // The stop is untagged (nil afterTrack), which fails closed for whatever is pending or
        // playing in the adapter.
        // TODO(atlas/interlude-stop-hardening): tag with `live.afterTrack` once the
        // mismatched-tag fix lands, so a stale stop can't cancel an unrelated break.
        if let live = onAir, !live.sources.isDisjoint(with: ids) {
            onAir = nil
            requestStop(afterTrack: live.afterTrack, .sourceRevoked)
        }
        func mentions(_ cue: NarrationCue) -> Bool { cue.sourceItemID.map(ids.contains) ?? false }
        if let b = briefing {
            briefing = NarrationHandoff(cues: b.cues.filter { !mentions($0) },
                                        maxSpokenSeconds: b.maxSpokenSeconds, experienceSeconds: b.experienceSeconds)
        }
        // Sentinel's B1 on #603: a handed-out break's personal lines for these items are not kept
        // for the ledger either. (`breakOutcomes` holds no cue text or audio by construction.)
        if var aired = handedOutPersonal {
            aired.cues.removeAll(where: mentions)
            handedOutPersonal = aired.cues.isEmpty ? nil : aired
        }
        guard let first = breaks.filter({ $0.value.cues.contains(where: mentions) }).keys.min() else { return }
        replan(from: first, keepingThrough: first - 1)
    }

    /// Every personal item: stops a personal break on air, drops personal briefing cues and
    /// re-plans breaks that mention any. Returns the item ids it knew of, for the preparer.
    public func purgeAllPersonal() -> Set<UUID> {
        var ids = Set((briefing?.cues ?? []).compactMap(\.sourceItemID))
        for b in breaks.values { ids.formUnion(b.cues.compactMap(\.sourceItemID)) }
        if let live = onAir, !live.sources.isEmpty {
            ids.formUnion(live.sources)
        }
        ids.formUnion(handedOutPersonal?.cues.compactMap(\.sourceItemID) ?? [])
        // #145 edge: personal items of a tap setup that may still be replayed.
        for setup in [unfinishedSetup, supersededSetup].compactMap({ $0 }) { ids.formUnion(setup.personalItemIDs) }
        purge(sourceItemIDs: ids)
        return ids
    }

    /// A personal cue may be narrated only if its source is known and narratable at `at`.
    private func mayBeNarrated(_ cue: NarrationCue, at: Date) -> Bool {
        guard let id = cue.sourceItemID else { return true }
        return sources[id]?.mayBeNarrated(at: at) ?? false
    }

    public func detach() {
        cancelBackgroundQueueSetup()
        changeTask?.cancel()
        changeTask = nil
    }

    // MARK: Paid voice / 18+ age access

    /// Age, Pro, or paid-voice consent changed. Call it after `PaidVoiceAgeStore.record(isAdult:)`
    /// or `clear()`, and after a consent change. If access is now denied, prepared cloud breaks
    /// are dropped as `.paidVoiceRevoked`. A grant: the playing song's break, if it was prepared
    /// on-device only because the gate denied, is prepared again when at least
    /// `paidVoiceUpgradeLead` remains, so the next boundary can use the cloud voice without a
    /// relaunch (#267). With less time left, the on-device break is kept.
    public func paidVoiceAccessChanged() async {
        let dropped = await preparer.dropCloudVoiceBreaks()
        guard dropped.isEmpty else {
            guard !queueSetupPending else { return }
            let current = playing ?? -1
            replan(from: current + 1, keepingThrough: current)
            return
        }
        await preparePlayingBreakAgainAfterGrant()
    }

    /// The cloud route's timeout plus the boundary margin, so a re-prepare has a fair chance
    /// to finish (`PremiumVoiceRoutes.timeout` is 16 s; plus 4 s is the 20 s lead in #267).
    static let paidVoiceUpgradeLead: Duration = PremiumVoiceRoutes.timeout + .seconds(4)

    /// Snapshot remaining minus elapsed time on `now`. Nil if nothing is playing.
    /// Under-counts while paused (the clock still advances), which is the safe direction.
    private func playingRemainingNow() -> Duration? {
        guard let remaining = playingRemaining, let at = playingRemainingSnapshotAt else { return nil }
        let elapsed = max(0, now().timeIntervalSince(at))
        return remaining - .seconds(elapsed)
    }

    private func notePlayingRemaining(_ remaining: Duration) {
        playingRemaining = remaining
        playingRemainingSnapshotAt = now()
    }

    private func preparePlayingBreakAgainAfterGrant() async {
        guard !queueSetupPending, let k = playing, let remaining = playingRemainingNow(),
              let djBreak = breaks[k],
              let deadline = DJBreakPreparer.deadline(remainingInSong: remaining),
              deadline >= Self.paidVoiceUpgradeLead,
              await preparer.releaseBreakPreparedWhileDenied(afterTrack: k) else { return }
        if await prepareBreak(djBreak, deadline: deadline, onDeviceOnly: false) {
            preparedDayParts[k] = breakDayParts[k]
        }
    }

    // MARK: Station changes

    func stationChanged(_ change: StationConfigurationChange) async {
        if change.invalidatesPreparedBreaks {
            // Commentary off (or the briefing off while a briefing break is out): the break
            // handed out or speaking stops now, before any await, through the same hook a
            // purge uses. The adapter ends it as `.revoked` and the boundary hands back to
            // music (`startNextTrack` -> `playIfStillAllowed`), exactly as for a purge.
            stopOnAirIfSilenced(by: change)
            // Cancel in-flight VOICE renders (no spend after commentary/briefing off). The one
            // exception: the playing song's break, when it is plain music talk (track metadata
            // and presenter lines only, no personal cue) and commentary is still on. A briefing-off
            // or a withdrawal cannot touch it, and dropping it cost the first break on build 22.
            let keptBreak = Self.survivingBreak(playing.flatMap { breaks[$0] }, after: change)
            await preparer.cancelAll(except: keptBreak.map { [$0] } ?? [])
            // Withdrawal / briefing-off handling must run even while tap setup is pending
            // (Sentinel P1). The early return below only skips replan on the previous queue.
            if !change.withdrawnIntegrations.isEmpty {
                pendingWithdrawnIntegrations.formUnion(change.withdrawnIntegrations)
                if supersededSetup != nil { supersededWithdrawn.formUnion(change.withdrawnIntegrations) }
                briefing = nil
                // Same immediate purge ConnectionsModel does via NarrationPurger: drop known
                // sources for the withdrawn integrations (stops an on-air break that mentions them).
                let ids = Set(sources.values
                    .filter { change.withdrawnIntegrations.contains($0.integration) }
                    .map(\.id))
                if !ids.isEmpty {
                    if let purger { await purger.purge(sourceItemIDs: ids) }
                    else {
                        purge(sourceItemIDs: ids)
                        await preparer.purge(sourceItemIDs: ids)
                    }
                }
            } else if !change.active.briefing.enabled {
                briefing = nil
            }
            if queueSetupPending {
                // Let setup finish with the new tracks + current settings (P2). Withdrawal
                // was recorded above; queueStarted strips tap-time snapshots before planning.
                return
            }
            // Commentary or briefing off, or an integration withdrawn: drop everything prepared,
            // including the break for the playing song, then plan the rest with the new settings.
            if !change.withdrawnIntegrations.isEmpty || !change.active.briefing.enabled { briefing = nil }
            // Everything else prepared is dropped and re-planned with the new settings.
            replan(from: (playing ?? -1) + 1, keepingThrough: keptBreak ?? -1)
            return
        }
        replanIfCadenceChanged(after: playing ?? -1)
    }

    /// The boundary of `djBreak` if it may survive an invalidating `change`, else nil.
    /// Fails closed: commentary off drops everything, and a break survives only when every
    /// cue has a known attribution that is track metadata or presenter phrasing (no personal
    /// item, no briefing cue, no missing or unknown attribution).
    nonisolated static func survivingBreak(_ djBreak: DJBreak?, after change: StationConfigurationChange) -> Int? {
        guard let djBreak, change.active.commentary != .off, !djBreak.hasBriefing else { return nil }
        let plain = djBreak.cues.allSatisfy { cue in
            guard cue.sourceItemID == nil, cue.source == nil, !cue.isContent else { return false }
            switch djBreak.attributions[cue.id] {
            case .trackMetadata?, .presenter?: return true
            // A created station's name may be the setting that changed: re-plan it (-Atlas).
            case .personalContext?, .stationName?, nil: return false
            }
        }
        return plain ? djBreak.afterTrack : nil
    }

    /// Stops the handed-out or speaking break when `change` silences it: commentary went to
    /// `.off`, or the briefing went off and that break carries briefing content. Untagged and
    /// `.sourceRevoked`, as in `purge`, so the adapter takes its revoke stop path (halt now,
    /// end `.revoked`, music resumes or the next track loads once). Turning anything on never
    /// reaches here (`invalidatesPreparedBreaks` is only true for reductions).
    private func stopOnAirIfSilenced(by change: StationConfigurationChange) {
        guard let live = onAir else { return }
        let commentaryOff = change.previous.commentary != .off && change.active.commentary == .off
        let briefingOff = change.previous.briefing.enabled && !change.active.briefing.enabled
        guard commentaryOff || (briefingOff && live.includesBriefing) else { return }
        onAir = nil
        requestStop(afterTrack: live.afterTrack, .sourceRevoked)
    }

    private func replanIfCadenceChanged(after k: Int) {
        // A personality change re-plans too, even when its cadence is the same (warm, upbeat
        // and laid-back share one), so the breaks still to come speak in the new tone.
        // #445: so does a new time of day (morning to afternoon), read from the clock now.
        guard station.active.cadence(base: base) != plannedWith
                || station.active.personality != plannedPersonality
                || stationTone() != writer.tone
                || plannedDayPart.map({ $0 != currentDayPart() }) == true else { return }
        replan(from: k + 1, keepingThrough: k)
    }

    /// #445 (-Atlas): the time of day now, from the injected clock. Never cached.
    private func currentDayPart() -> DayPart {
        DayPart(hour: hour?() ?? calendar.component(.hour, from: now()))
    }

    /// #445 (-Atlas): the app came to the foreground or the listener pressed Play after a pause.
    /// If the time of day moved since the plan was written, the breaks after the playing song are
    /// re-planned in the new day part and the show greets again ("Good afternoon"). The playing
    /// song's own break is left alone (it may be rendering); `naturalBoundary` drops it if it was
    /// written for another day part. Same day part, or queue setup still pending: nothing changes.
    public func timeOfDayMayHaveChanged() {
        guard !queueSetupPending, plannedDayPart != nil, currentDayPart() != plannedDayPart else { return }
        writer.greetAgain()
        replanForNewDayPart(keepingThrough: playing ?? -1)
    }

    /// #445: re-plans after `kept`, starting at the first boundary the spacing rule allows after
    /// the last kept break. The suffix's first break may be the show opener; started any earlier
    /// it would be planned too close to the kept break and dropped, and the show would not greet.
    private func replanForNewDayPart(keepingThrough kept: Int) {
        let spacing = station.active.cadence(base: base).minSongsBetweenBreaks
        let first = breaks.keys.filter { $0 <= kept }.max().map { max(kept + 1, $0 + spacing + 1) } ?? kept + 1
        replan(from: first, keepingThrough: kept)
    }

    /// Re-plans breaks after boundary `from - 1`. Breaks at or before `keepingThrough` stay
    /// (they may already be rendering); spacing and briefing placement continue from them.
    private func replan(from first: Int, keepingThrough kept: Int) {
        let cadence = station.active.cadence(base: base)
        plannedWith = cadence
        writer.cadence = cadence
        plannedPersonality = station.active.personality
        writer.setTone(stationTone())
        // Lane 2: breaks past `kept` are planned away before airing; forget them first.
        forgetPlanned(breaks.filter { $0.key > kept }.map(\.value))
        breaks = breaks.filter { $0.key <= kept }
        breakDayParts = breakDayParts.filter { $0.key <= kept }
        // Omissions and cap reports belong to the plan just written. Breaks we are about to replace drop theirs.
        openerTimeOmissions = openerTimeOmissions.filter { $0.key <= kept }
        plannedCapReport.trimmedOptionalLines = plannedCapReport.trimmedOptionalLines.filter { $0.key <= kept }
        plannedCapReport.skippedOverCap.removeAll { $0 > kept }
        plannedCapReport.droppedTimeChecks = plannedCapReport.droppedTimeChecks.filter { $0.key <= kept }
        plannedCapReport.omittedOpenerTimeChecks = plannedCapReport.omittedOpenerTimeChecks.filter { $0.key <= kept }
        plannedBriefingFactSkips = plannedBriefingFactSkips.filter { $0.key <= kept }
        breakOutcomes = breakOutcomes.filter { $0.key <= kept }
        guard first < tracks.count - 1 else { return }
        let lastBreak = breaks.keys.max()
        let spokenBriefing = deliveredBriefing.union(breaks.values.flatMap(\.briefingCueIDs))
        let remainingBriefing = briefing.map {
            NarrationHandoff(cues: $0.cues.filter { !spokenBriefing.contains($0.id) },
                             maxSpokenSeconds: $0.maxSpokenSeconds, experienceSeconds: $0.experienceSeconds)
        }
        // Plan the suffix starting at the song before `first`, then shift indices back.
        let offset = first
        // Lane 2 time checks: the planning clock (spacing, calendar, style) is read once, here.
        // The spoken time is not: the preparer reads its clock when the line renders.
        let clock = DJPlanClock(now: now(), calendar: calendar, style: clockStyle)
        // #445: the time of day is read from the clock for every plan, never kept from queue start.
        let hourNow = hour?() ?? calendar.component(.hour, from: clock.now)
        let dayPart = DayPart(hour: hourNow)
        plannedDayPart = dayPart
        let plan = writer.plan(tracks: Array(tracks[offset...]), briefing: remainingBriefing, hour: hourNow, clock: clock)
        var tooClose: [DJBreak] = []
        defer { forgetPlanned(tooClose) }   // planned, never kept: never airs
        for b in plan.breaks {
            let k = b.afterTrack + offset
            if let lastBreak, k - lastBreak <= cadence.minSongsBetweenBreaks { tooClose.append(b); continue }
            var shifted = DJBreak(afterTrack: k, cues: b.cues, attributions: b.attributions)
            shifted.talkOverCueID = b.talkOverCueID
            shifted.shape = b.shape
            shifted.optionalCueIDs = b.optionalCueIDs   // #320's measured-audio trim order
            shifted.timeCheck = b.timeCheck
            shifted.catalogFactCues = b.catalogFactCues   // #199 provenance
            breaks[k] = shifted
            breakDayParts[k] = dayPart
            if let count = plan.ordinaryCapReport.trimmedOptionalLines[b.afterTrack] {
                plannedCapReport.trimmedOptionalLines[k] = count
            }
            if let drop = plan.ordinaryCapReport.droppedTimeChecks[b.afterTrack] {
                plannedCapReport.droppedTimeChecks[k] = drop
            }
            if let reason = plan.ordinaryCapReport.omittedOpenerTimeChecks[b.afterTrack] {
                openerTimeOmissions[k] = reason
                plannedCapReport.omittedOpenerTimeChecks[k] = reason
            }
            if let skips = plan.briefingFactSkips[b.afterTrack] {
                plannedBriefingFactSkips[k] = skips
            }
        }
        for skipped in plan.ordinaryCapReport.skippedOverCap {
            let k = skipped + offset
            if let lastBreak, k - lastBreak <= cadence.minSongsBetweenBreaks { continue }
            if !plannedCapReport.skippedOverCap.contains(k) {
                plannedCapReport.skippedOverCap.append(k)
            }
        }
        plannedCapReport.skippedOverCap.sort()
    }

    /// Test hook: the `remaining` the last non-held `songStarted` prepared with.
    var testLastSongStartRemaining: Duration?
    /// Test hook: the planned boundaries.
    var plannedBoundaries: [Int] { breaks.keys.sorted() }
    /// Test hook: the planned breaks by boundary (what `replan` wrote).
    var testPlannedBreaks: [Int: DJBreak] { breaks }
    /// Test hook (Sentinel's B1 on #603): what the session keeps per taken break for the cap report.
    var testBreakOutcomes: [Int: DJBreakCapOutcome] { breakOutcomes }
    /// Test hook (Sentinel's B1 on #603): personal cue ids still held for the aired-line ledger.
    var testHandedOutPersonalCueIDs: [UUID] { handedOutPersonal?.cues.map(\.id) ?? [] }
    /// Test hook (#358): why a planned opener left the time out, by boundary.
    var testOpenerTimeOmissions: [Int: DJOpenerTimeCheckOmission] { openerTimeOmissions }
    /// Test hook: the phrase bank the session's writer plans with.
    var testWriterTone: EditorialTone { writer.tone }
    /// Test hook (#401): the extra-line source the session's writer plans with.
    var testWriterExtraLineSource: (any DJBreakExtraLineSource)? { writer.extraLineSource }
    /// Test hook: called after the `start()` observer has handled a station change (any replan
    /// it causes is done), so a test can wait for it instead of racing the change stream.
    var testOnStationChangeHandled: ((StationConfigurationChange) -> Void)?
    /// Test hook: the preparer this session hands breaks to.
    var testPreparer: DJBreakPreparer { preparer }
    /// Test hook: background tap setup has not finished planning.
    var testQueueSetupPending: Bool { queueSetupPending }
    /// Test hook (#116): the song start held until the new queue is planned.
    var testHeldSongStartIndex: Int? { pendingSongStart?.index }
    /// Test hook: ids of the queue `queueStarted` last applied.
    var testQueueTrackIDs: [String] { tracks.map(\.id) }
    /// Test hook: briefing is absent after withdrawal / briefing-off.
    var testBriefingIsNil: Bool { briefing == nil }
    /// Test hook (-Atlas): runs where `songSeeked` resumes after its suspension on the station,
    /// so a test can end the song or drop the queue at exactly that point.
    var testSeekResumed: (@MainActor () async -> Void)?
    /// Test hook (#445, -Atlas): runs where `songSeeked` resumes from `rearm`, standing in for
    /// work (a duplicate song start, a re-plan) that runs on the main actor during that await.
    var testRearmReturned: (@MainActor () async -> Void)?
    /// Test hooks (#445): the day part boundary `k`'s plan, and the render the preparer accepted, were written in.
    func testPlannedDayPart(afterTrack k: Int) -> DayPart? { breakDayParts[k] }
    func testPreparedDayPart(afterTrack k: Int) -> DayPart? { preparedDayParts[k] }
    /// Test hook: personal source item ids still present in the briefing or planned breaks.
    var testPlannedSourceItemIDs: Set<UUID> {
        var ids = Set((briefing?.cues ?? []).compactMap(\.sourceItemID))
        for b in breaks.values { ids.formUnion(b.cues.compactMap(\.sourceItemID)) }
        return ids
    }
    /// Test hook: runs at the start of `queueStarted` so cancel races can be asserted.
    var testBeforeQueueStarted: (@MainActor () async -> Void)?
    #if DEBUG
    /// Test hook: boundaries passed to `forgetPlannedBreaks`, in order.
    /// Absent from Release, so a long session does not keep this list.
    var testForgottenPlannedBreaks: [Int] = []
    #endif
    /// Test hook: runs where `naturalBoundary` is about to apply the station edit.
    /// Nil unless a test is holding that await. The call is debug-only.
    var testBeforeSongBoundary: (@MainActor () async -> Void)?
    /// Test hook: runs where the station intro is about to take the planned break,
    /// after `boundaryInFlight` is set. Nil unless a test is holding that await.
    /// The call is debug-only.
    var testBeforeStationIntroHandOut: (@MainActor () async -> Void)?
    /// Test hook: a natural boundary that takes the prepared break while
    /// `queueReordered` is about to suspend on `cancelAndWait`. The method
    /// re-reads on-air state after that await and does not replace the queue
    /// when the break aired.
    var testReorderBoundaryWon: (@MainActor () async -> Void)?
}

/// #116: a queue setup reserved before `play`. Only the newest one can schedule setup.
public struct QueueSetupReservation: Equatable, Sendable {
    public let generation: Int
}

/// A tap's scheduled queue setup, kept so it can be planned again (#145 edge, -Fry).
struct QueueSetupRequest {
    let tracks: [DJTrack]
    let briefing: NarrationHandoff?
    let sources: [ConnectionItem]
    let stationName: String?
    let stationID: String?
    let reservedStation: StationQueueKey??

    /// Every personal item this setup would bring back: its sources and its briefing's cues.
    var personalItemIDs: Set<UUID> {
        Set(sources.map(\.id)).union((briefing?.cues ?? []).compactMap(\.sourceItemID))
    }

    /// The same setup without `ids` in its sources or briefing.
    func purging(_ ids: Set<UUID>) -> QueueSetupRequest {
        let keptBriefing = briefing.map { b in
            NarrationHandoff(cues: b.cues.filter { !($0.sourceItemID.map(ids.contains) ?? false) },
                             maxSpokenSeconds: b.maxSpokenSeconds, experienceSeconds: b.experienceSeconds)
        }
        return QueueSetupRequest(tracks: tracks, briefing: keptBriefing, sources: sources.filter { !ids.contains($0.id) },
                                 stationName: stationName, stationID: stationID, reservedStation: reservedStation)
    }
}
