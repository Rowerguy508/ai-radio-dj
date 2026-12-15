import Foundation
@preconcurrency import MusicKit
import AVFoundation
import CallKit
import MediaPlayer
import AeroDJCore
import OSLog

/// Native MusicKit adapter. No API secrets in the client — MusicKit framework
/// handles auth. Playback stays managed by MusicKit; no protected-stream mixing.
/// Genuinely playable: authorization, catalog search, queue playback, skip,
/// pause/resume, interruption handling, and natural track-end observation.
@MainActor
final class MusicKitService: ObservableObject {
    /// One app-scoped instance; avoid multiple players fighting over state.
    static let shared = MusicKitService()

    /// The type is not constructed anywhere else. Layouts observe `shared`.
    private init() {}

    enum AuthState: Equatable {
        case unknown
        /// `MusicAuthorization.currentStatus` / request was `.notDetermined`. Shows Allow, not Connecting.
        case notDetermined
        case authorized
        case denied
        case notSubscribed
    }

    @Published private(set) var authState: AuthState = .unknown
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var queue: [Track] = []
    @Published private(set) var lastError: String?
    /// The UI's single source of truth, built by `PlaybackEngine` from the events below.
    @Published private(set) var snapshot = PlaybackSnapshot()
    private var engine = PlaybackEngine()
    /// J-rail Shuffle, Repeat and Previous (-Atlas). The queue stays `queue`.
    private var queueTransport = QueueTransport()

    private let player = ApplicationMusicPlayer.shared
    private var stateMachine = AudioStateMachine()
    private var audioSessionConfigured = false
    private var boundaries = BoundaryInterpreter()
    /// #526 PR A (-Echo): the AirPlay gap route's end watch (Core's `AirPlayGapEndWatch`).
    private var gapEndWatch = AirPlayGapEndWatch()
    private var gapEndWatchTask: Task<Void, Never>?
    private var sessionPolicy = AudioSessionPolicy()
    /// Build 10 P0: ignores only the interruption our own start causes (see the type's doc).
    private var selfStartGate = SelfStartInterruptionGate()
    /// Read-only: whether any call is ringing or connected. Gates `selfStartGate`.
    private let callObserver = CXCallObserver()
    private let callRelay = CallChangeRelay()
    private var deferredStart = DeferredSongStart()
    /// True after the first observer install, including a retry that follows a failed `setActive`.
    private var sessionRegistration = SessionRegistrationGate()
    /// Stops any DJ line that is speaking. Nil is a user pause or skip. A reason is logged.
    var onBreakMustStop: (@MainActor (InterludeStopReason?) -> Void)?
    /// Called with the index of the song the user skipped, so its prepared break is discarded.
    var onSongSkipped: (@MainActor (Int) -> Void)?
    private var queueIndex = 0
    /// #539 follow-up (-Fry; Atlas asked for it): the OnAirly session's Next uses the same
    /// `RemoteNextCommand` rule as `nextTrackCommand` below. Read-only.
    var remoteNextPosition: (queueIndex: Int, queueCount: Int) { (queueIndex, queue.count) }
    /// Index and queue generation of the song `startTrack` actually put in the player.
    /// Nil after a skip load fails or is cut, even if the player still holds the previous song.
    private var loadedTarget: LoadedPlayerTarget?
    /// Queue entry that already reached a natural end. `resumeIfAllowed` must not play it again.
    private var finishedEntryID: String?
    /// True when the current queue entry is the one a natural end already finished.
    var currentEntryAlreadyFinished: Bool {
        let currentID = player.queue.currentEntry?.id
        return currentID != nil && currentID == finishedEntryID
    }
    /// Called when a song really starts, with its catalog duration if MusicKit reports one.
    var onSongStarted: (@MainActor (Int, TimeInterval?) -> Void)?
    /// Song scrubbing (-Atlas): a committed seek moved song `index` to a point with this many
    /// seconds left. The composition root routes it to `DJBreakSession.songSeeked`.
    var onSongSeeked: (@MainActor (Int, TimeInterval) -> Void)?
    /// Called once per boundary. For a natural end, the index is the song that just finished.
    /// The handler must resolve the transition: play a DJ line, or call `skipInterlude()`.
    var onBoundary: (@MainActor (PlaybackBoundary, Int) -> Void)?
    /// Station queue (-Atlas; flagged for Claude, this file's owner). At a natural boundary, after
    /// the break and before the next song loads: `StationQueuePlayer` returns its start when the
    /// station's music settings changed since this queue began and the station's queue is ready.
    /// Nil, or a nil result, loads the next song of this queue exactly as before.
    var stationQueueAtBoundary: (@MainActor (_ finishedIndex: Int) -> (@MainActor () async -> StationHandOffResult)?)?
    /// Station queue (-Atlas; flagged for Claude): Play with nothing queued starts the station's
    /// queue when it is ready. Nil, or a nil result, keeps the existing "nothing to resume" error.
    /// #204: a failed start already raised its banner and the feed staged the songs again, so the
    /// next Play retries; nothing else to do here.
    var stationQueueForIdlePlay: (@MainActor () -> (@MainActor () async -> StationHandOffResult)?)?
    /// #367 (-Atlas): a Skip is leaving song `fromIndex`. `StationQueuePlayer` appends the station's
    /// next songs (`appendStationSongs`) when the Skip lands on the queue's last song or past it,
    /// so the Skip after it still has a next song. Nil, or nothing appended: today's path.
    var stationSongsBeforeSkip: (@MainActor (_ fromIndex: Int) -> Void)?
    /// #304 R1 refill boundary (-Fry): in the background, song `playingIndex` plays and the next song
    /// is the queue's last. The station player appends its next songs (`appendStationSongs`), so the
    /// tail can be queued there too. Without it a suspended app stopped at that boundary.
    var stationSongsBeforeTail: (@MainActor (_ playingIndex: Int) -> Void)?
    /// Station queue (-Atlas; flagged for Claude): a new queue replaced the old one (a tap or a station
    /// hand-off), so `StationQueuePlayer` knows which station the playing queue belongs to.
    var onQueueReplaced: (@MainActor () -> Void)?
    /// J-rail shuffle (-Atlas). The full queue, playing song included, after the tail
    /// was reordered. The DJ session replans the prepared break for the new next song
    /// and does not cut the song that is playing.
    var onQueueReordered: (@MainActor ([DJTrack]) async -> Void)?
    /// The inserted tail was already the current entry when Shuffle or a queue replace
    /// changed what comes next. `playedIndex` is nil when that song is not in `tracks`.
    /// The session drops the unheard break at `finished` and replans. Not a skip.
    var onTailRecovered: (@MainActor (_ finished: Int, _ playedIndex: Int?, _ tracks: [DJTrack], _ duration: TimeInterval?) async -> Void)?
    /// #445 (-Atlas): the listener's Play resumed the queue (in-app, lock screen or Control Center).
    /// `StationQueuePlayer` routes it to `DJBreakSession.timeOfDayMayHaveChanged`, so a pause in the
    /// morning and a Play in the afternoon re-plan the DJ's breaks for the afternoon.
    var onUserResumed: (@MainActor () -> Void)?
    /// #304 R1 (-Atlas): whether boundary `finishedIndex` (the end of that song) has work armed:
    /// a DJ break preparing or ready, a talk-over, a station intro, or a station change. Set by
    /// the composition root. Nil reads as armed, so the player keeps its one song.
    var boundaryWorkArmed: (@MainActor (_ finishedIndex: Int) -> Bool)?
    /// #304 R1 (-Atlas): the app adopted the queued next song (Core `BackgroundQueueTail`).
    /// `boundaryWorkWasArmed` is true only when the app was suspended through the end of song
    /// `finishedIndex` while work was armed for it: that boundary is gone, so its break is dropped.
    var onQueueTailAdopted: (@MainActor (_ finishedIndex: Int, _ boundaryWorkWasArmed: Bool) -> Void)?
    /// #304 R1 (-Atlas): what the player queue holds. One song in the foreground; in the
    /// background, the next station song too when nothing is armed for this boundary.
    private var queueTail = BackgroundQueueTail()
    /// #304 R2 (-Atlas): one foreground retry for a post-break resume that failed in the background.
    private var foregroundRetry = ForegroundResumeRetry()
    /// The last keep reason logged for the queue tail (logged once per change).
    private var lastQueueTailKeep: (index: Int, reason: BackgroundQueueTail.KeepReason)?
    /// #217 (-Atlas): the listener pressed Pause. `StationQueuePlayer` cancels any in-flight
    /// station start so an abandoned tap cannot start playback after an explicit pause.
    var onUserPaused: (@MainActor () -> Void)?
    private var pollTimer: Timer?
    /// Playback timing for device validation. Indices and durations only: no titles or identifiers.
    private let log = Logger(subsystem: "com.aerodj.app", category: "playback")
    /// Keeps the nonisolated monitor alive. The monitor removes its own observers in its deinit.
    /// This class has no deinit: a `@MainActor` deinit is nonisolated and must not touch isolated state.
    private var sessionMonitor: AudioSessionMonitor?
    /// TEMPORARY: waits for MusicKit `.playing` after a start; cancelled on confirm or pause.
    private var playbackConfirmTask: Task<Void, Never>?
    /// #526 S2 (-Echo): DIAG-only sampler for the AirPlay gap `musicPlaying` stamp.
    #if DEBUG || AERODJ_P0_DIAG
    private var airPlayGapMusicPlayingStampTask: Task<Void, Never>?
    #endif
    /// Build 9 P0 (-Atlas): attempt and queue generations. A late result of an older start
    /// (watchdog, throw, refusal) and a stale boundary's `startNextTrack` do nothing.
    private var attempts = PlaybackAttempts()
    /// #444 (-Echo): one skip chain. A second Next while the first load is in flight queues
    /// one more advance and does not start a second `play()`.
    private let skipCoordinator = SkipCoordinator()
    /// The attempt whose confirm reported a timeout or interruption; a late `.playing` clears it.
    private var confirmReportedAttempt: PlaybackAttemptID?
    /// #727 (-Fry): the automatic next-song start in flight and its one retry (`startNextTrack`).
    private var nextStartRun: NextSongStartRun?
    private var nextStartConfirmTask: Task<Void, Never>?
    /// Lock-screen / Control Center commands routed through `resume` / `pause`.
    private var remoteCommandsInstalled = false
    /// App-scoped catalog hits for `MusicSearch.live`. Survives every `PlayerView` body
    /// rebuild so a song-row tap after a re-render still resolves MusicKit `Track`s.
    let searchResults = SearchResultCache()

    var audioState: AudioState { stateMachine.state }
    var mayAutoResume: Bool { sessionPolicy.mayAutoResume }
    /// Route removal or a system interruption is holding playback. A user pause is not this flag.
    var pausedBySystem: Bool { sessionPolicy.pausedBySystem }
    #if AERODJ_P0_DIAG
    /// P0 trace only: the hold state at a start decision. -Fry
    var p0Gates: P0EventTrace.Gates { P0EventTrace.Gates(mayAutoResume: sessionPolicy.mayAutoResume, pausedBySystem: sessionPolicy.pausedBySystem, userWantsPlayback: sessionPolicy.userWantsPlayback) }
    #endif

    /// Read-only playhead for Nova's scrubber. Not published; the view polls.
    var playbackTime: TimeInterval { player.playbackTime }
    /// Catalog duration of the current track, if MusicKit reported one.
    var currentDuration: TimeInterval? { currentTrack?.duration }

    /// Song scrubbing (-Atlas; flagged for Claude, this file's owner): one committed seek within
    /// the current song, called once when the scrubber is released. Blocked (returns false, no
    /// player change) unless `snapshot.canSeek`: never during a DJ break or a load. The target is
    /// clamped to [0, duration - 1 s]. The boundary detector is re-baselined first, so the samples
    /// around the seek cannot read as an end, then the playhead moves, then the DJ session gets
    /// the new time left. Main actor: no poll can run between these steps. A `trackID` that is
    /// no longer the current track makes it a no-op (stale scrub).
    func seek(to seconds: TimeInterval, trackID: String? = nil) -> Bool {
        let decision = SongSeekPolicy.decide(seconds: seconds, duration: currentDuration,
                                             snapshot: snapshot, trackID: trackID)
        logPlayback(PlaybackLog.songSeek(index: queueIndex, decision: decision))
        guard case let .seek(target, remaining) = decision else { return false }
        boundaries.userSeeked(to: target, uptime: ProcessInfo.processInfo.systemUptime)
        player.playbackTime = target
        onSongSeeked?(queueIndex, remaining)
        return true
    }

    /// Request MusicKit authorization. Explicit degraded state on denial.
    /// Call only after a tap that names Apple Music (Allow) or an explicit station open — never at launch.
    func authorize() async {
#if DEBUG
        PlaybackCallLog.shared.recordAuthorize()
#endif
        // Category and observers only. The app never calls setActive(true); MusicKit activates on play().
        let status = await MusicAuthorization.request()
        await apply(status)
    }

    /// Non-prompting status refresh for launch/restore. Never calls `request()`.
    /// Routes through the same `apply` path as `authorize()` so an already-granted
    /// user still gets `configureAudioSession` / `startObserving`.
    func refreshAuthorizationStatus() async {
        await apply(resolvedCurrentStatus())
    }

    /// Shared authorized / denied / notDetermined handling for `authorize()` and
    /// `refreshAuthorizationStatus()`. Does not call `request()`.
    private func apply(_ status: MusicAuthorization.Status) async {
        switch status {
        case .authorized:
            authState = .authorized
            configureAudioSession()
            startObserving()
            await refreshSubscription()
        case .denied, .restricted:
            authState = .denied
        case .notDetermined:
            authState = .notDetermined
        @unknown default:
            authState = .unknown
        }
    }

#if DEBUG
    /// `-AeroDJMusicAuthStatus notDetermined|authorized|denied|restricted`.
    /// Capture with the key unset defaults to `.notDetermined` so restore shows Allow.
    private static let musicAuthStatusKey = "AeroDJMusicAuthStatus"

    private func resolvedCurrentStatus() -> MusicAuthorization.Status {
        if let raw = UserDefaults.standard.string(forKey: Self.musicAuthStatusKey), !raw.isEmpty {
            switch raw {
            case "authorized": return .authorized
            case "denied": return .denied
            case "restricted": return .restricted
            case "notDetermined": return .notDetermined
            default: break
            }
        }
        if UserDefaults.standard.bool(forKey: "AeroDJStudioCapture") {
            return .notDetermined
        }
        return MusicAuthorization.currentStatus
    }
#else
    private func resolvedCurrentStatus() -> MusicAuthorization.Status {
        MusicAuthorization.currentStatus
    }
#endif

    /// Search the Apple Music catalog.
    func search(_ query: String) async throws -> [Track] {
        #if DEBUG
        PlaybackCallLog.shared.recordSearch()
        #endif
        var request = MusicCatalogSearchRequest(term: query, types: [Song.self])
        request.limit = 20
        let response = try await request.response()
        return response.songs.map { Track(song: $0, origin: .catalog) }
    }

    /// Start playing a queue of tracks.
    func play(_ tracks: [Track], station: StationRef? = nil) async throws {
        #if DEBUG
        PlaybackCallLog.shared.recordPlay()
        #endif
        // A new queue is not the song a skip was loading. A scheduled recovery must not replace it.
        skipCoordinator.invalidate(.queueReplaced)
        boundaries.setSkipLoadInFlight(false)
        foregroundRetry.userIntervened()
        sessionPolicy.userPlay()
        // Build 9 P0 (-Atlas): every older start, watchdog and boundary is stale from here.
        let attempt = beginAttempt(userChangedQueue: true)
        guard authState == .authorized else {
            lastError = MusicKitError.notAuthorized.errorDescription ?? "Apple Music authorization required."
            send(.errorRaised(PlaybackError(kind: .notAuthorized, message: lastError ?? "", isRecoverable: false)))
            throw MusicKitError.notAuthorized
        }
        guard !tracks.isEmpty else {
            let message = PlaybackFailureCopy.message(for: .nothingToPlay)
            lastError = message
            send(.errorRaised(PlaybackError(kind: .playbackFailed, message: message, isRecoverable: true)))
            throw MusicKitError.playbackFailed(message: message)
        }
        // A new queue replaces whatever was on air. A DJ line that is speaking, or a break
        // handed out but not yet audible, belongs to the old queue and stops before the queue
        // is replaced, the same as `skip()`. Nil routes to `interlude.stop()`, which cancels
        // a pending play and halts a playing clip.
        onBreakMustStop?(nil)
        // #526: drop a stale AirPlay gap-end watch so it cannot poll after this station switch
        // or tap, if the previous song was in its last 3 s.
        cancelGapEndWatch()
        queue = tracks
        onQueueReplaced?()
        boundaries.userRequestedChange()
        queueIndex = 0
        // The player is about to be replaced by `startTrack`. Adopting the old tail
        // here would fight that load. Just clear a tail the player has already left.
        noteTransportQueueReplaced(startIndex: 0, adoptMovedPlayer: false)
        currentTrack = queue.first
        // Snapshot goes to `.preparing` here; `.playing` only after MusicKit confirms.
        send(.queueStarted(tracks: queue.map(\.info), startIndex: 0, station: station))
        stateMachine.apply(.startMusic)
        armPlaybackConfirmTimeout(for: attempt)
        do {
            try await startTrack(at: 0, autoplay: true, userInitiated: true, attempt: attempt)
            // A newer tap replaced this queue during the await: it owns the screen and the player.
            guard attempts.isCurrent(attempt) else { throw MusicKitError.superseded }
            lastError = nil
            send(.errorCleared)
            await confirmPlaybackAfterStart(attempt)
        } catch MusicKitError.superseded {
            throw MusicKitError.superseded
        } catch {
            // A stale attempt's throw must not cancel, pause or fail the newer one.
            guard attempts.isCurrent(attempt) else { throw MusicKitError.superseded }
            // Leave the track visible but stop claiming playback. The queue does not advance.
            applyStartFailure(.threw(PlaybackErrorCode(error)), attempt: attempt)
            throw error
        }
    }

    /// #454 (-Atlas): a station that started on its first song fills in behind it. Appends `tracks`
    /// to the app queue only while `first` still heads it (no tap, skip-to-new-queue or station
    /// start replaced it); songs already queued are left out. Never touches the player, the playing
    /// song, the attempt or the transport: only the songs after the playing one grow (Up Next).
    /// Only the current song is ever in the MusicKit player, so the next boundary loads from here.
    @discardableResult
    func appendStationSongs(_ tracks: [Track], after first: Track) -> Bool {
        guard !tracks.isEmpty, let head = queue.first, head.id == first.id else { return false }
        let known = Set(queue.map(\.id))
        let fresh = tracks.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return false }
        queue += fresh
        // `send` also re-reads whether Next is enabled (a one-song queue now has a next song).
        send(.queueExtended(tracks: fresh.map(\.info)))
        return true
    }

    /// The user pressed pause. A DJ line that is speaking stops too.
    func pause() {
        // A queued Next or a reload must not call userPlay() over this pause.
        skipCoordinator.invalidate(.userPause)
        boundaries.setSkipLoadInFlight(false)
        foregroundRetry.userIntervened()
        cancelPlaybackConfirmTimeout()
        cancelNextStartConfirm()
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        _ = sessionPolicy.userPause()
        boundaries.pausedByApp(.userPause)
        player.pause()
        isPlaying = false
        send(.userPaused)
        stateMachine.apply(.pause)
        onUserPaused?()
        let duration = queue.indices.contains(queueIndex) ? queue[queueIndex].song?.duration : nil
        let nearEnd = PlaybackObservation(
            entryID: player.queue.currentEntry?.id,
            isPlaying: false,
            position: player.playbackTime,
            duration: duration
        ).isNearEnd()
        logPlayback(PlaybackLog.userPause(index: queueIndex, nearEnd: nearEnd))
        onBreakMustStop?(nil)
    }

    /// The user pressed play.
    func resume() async throws {
        // Station queue (-Atlas; flagged for Claude): an idle Play starts the station when it is ready.
        if queue.isEmpty, let startStation = stationQueueForIdlePlay?() {
            _ = await startStation()
            return
        }
        guard !queue.isEmpty else {
            let message = PlaybackFailureCopy.message(for: .nothingToResume)
            lastError = message
            send(.errorRaised(PlaybackError(kind: .resumeFailed, message: message, isRecoverable: true)))
            throw MusicKitError.playbackFailed(message: message)
        }
        sessionPolicy.userPlay()
        // #444 build 43: read before `stopSkipForPlay`. A song the user's lock-screen Next was
        // meant to leave is not reloaded by this Play.
        let skippedPast = skipCoordinator.skippedPastIndex
        // Play replaces a skip that is still loading. Drop the chain and the skip-load flag now,
        // before this Play's attempt, so the old load cannot recover over it.
        stopSkipForPlay()
        if case .advancePastSkipped = SkippedPastResume.decide(
            resumeTargetDecision(), selectedIndex: queueIndex, skippedPast: skippedPast, queueCount: queue.count) {
            logPlayback(PlaybackLog.resumeDecision("advancePastSkipped", index: queueIndex))
            // The user's explicit Play takes the Next they already pressed: the skip path, so the
            // skipped song's break is dropped and the next song loads. No hold is active (userPlay
            // above). The transport leaves the surfaced pause for `.preparing`; the load confirms it.
            send(.userResumed)
            // #445: this Play also ends a pause, which may have lasted hours. The day part is
            // re-read before the next song starts: the new song's start re-plans in the new day
            // part but does not greet, so after it a morning pause would never say "Good afternoon".
            onUserResumed?()
            installSkipGate()
            await startSkip(skipCoordinator.requestAdvance())
            return
        }
        // Re-arms the confirm for a new attempt; the rule is the same as for a tap: the deadline
        // reports and never pauses, and a late `.playing` confirms this attempt.
        let attempt = beginAttempt(userChangedQueue: false)
        armPlaybackConfirmTimeout(for: attempt)
        do {
            switch try await playResume(attempt: attempt, userInitiated: true) {
            case .played:
                guard attempts.isCurrent(attempt) else { return }
                send(.userResumed)
                stateMachine.apply(.resume)
                onUserResumed?()
                reportDeferredSongStart()
                await confirmPlaybackAfterStart(attempt)
            case .refused:
                guard attempts.isCurrent(attempt) else { return }
                cancelPlaybackConfirmTimeout()
                // Never left a preparing state without a hold: we only send userResumed after
                // the gate passes. If a prior prepare left us preparing, restore the hold.
                send(.playbackStartRefused)
            case .failedClosed:
                return
            }
        } catch {
            guard attempts.isCurrent(attempt) else { return }
            cancelPlaybackConfirmTimeout()
            send(.playbackStartRefused)
            let message = Self.playbackFailureMessage(error, attempt: attempt)
            lastError = message
            send(.errorRaised(PlaybackError(kind: .resumeFailed, message: message, isRecoverable: true)))
            throw error
        }
    }

    /// Build 9 P0 (-Atlas; Sentinel): Stop on a start past its 8 s confirm deadline. Re-decided here
    /// with `TransportTapPolicy` on the service's own snapshot. A user pause (`userWantsPlayback`
    /// false, watchdog cancelled) that also ends the attempt: a late `.playing` for it does not
    /// confirm, and the poll / `playIfStillAllowed` gates pause MusicKit if it starts anyway.
    func cancelTimedOutStart() {
        switch TransportTapPolicy.decide(transport: snapshot.transport, startTimedOut: snapshot.startTimedOut) {
        case .ignore:
            return
        case .play:
            return
        case .pause:
            // Confirmed between render and tap: Stop still means stop.
            pause()
            return
        case .cancelStart:
            break
        }
        attempts.userCancelledCurrent()
        confirmReportedAttempt = nil
        pause()
        // The deadline banner described the start the user just stopped.
        lastError = nil
        send(.errorCleared)
    }

    /// Pauses the player for a DJ break. Not a user action: the user's intent is unchanged.
    func pausePlayerForBreak() {
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        boundaries.pausedByApp()
        player.pause()
        isPlaying = false
    }

    /// Starts music again after a DJ break or an interruption, only if the user still
    /// wants playback and the system is not holding it paused.
    func resumeIfAllowed() async {
        // #304 R2 (-Atlas): the resume right after a DJ break; if it throws in the background, it is
        // retried once in the foreground.
        let afterBreak = foregroundRetry.takeBreakResume()
        // #444: a skip already owns the player (it stopped the break and is loading the next
        // song). Automatic resume stays out of that skip. Explicit and remote Play cancel it
        // in `stopSkipForPlay` and clear the skip-load flag immediately.
        if skipCoordinator.isInFlight { return }
        let currentID = player.queue.currentEntry?.id
        let action = NarrationResumePolicy.musicAfterBreak(
            entryAlreadyFinished: currentID != nil && currentID == finishedEntryID,
            mayAutoResume: sessionPolicy.mayAutoResume,
            queueHasEntry: currentID != nil
        )
        guard action == .resumeCurrentEntry else {
            return
        }
        // Build 9 P0 (-Atlas): a break's follow-up resume while a tap's start is preparing belongs
        // to the old show. The start in flight owns the player; superseding it would re-run play().
        guard PlaybackAttempts.breakResumeMayStart(transport: snapshot.transport) else {
            return
        }
        let attempt = beginAttempt(userChangedQueue: false)
        do {
            armPlaybackConfirmTimeout(for: attempt)
            switch try await playResume(attempt: attempt, userInitiated: false) {
            case .played:
                guard attempts.isCurrent(attempt) else { return }
                send(.userResumed)
                // A song loaded during the break (paused) starts now; its break is planned here.
                reportDeferredSongStart()
                await confirmPlaybackAfterStart(attempt)
            case .refused:
                guard attempts.isCurrent(attempt) else { return }
                cancelPlaybackConfirmTimeout()
                send(.playbackStartRefused)
            case .failedClosed:
                return
            }
        } catch {
            guard attempts.isCurrent(attempt) else { return }
            cancelPlaybackConfirmTimeout()
            send(.playbackStartRefused)
            reportError(Self.playbackFailureMessage(error, attempt: attempt))
            // #304 R2 (-Atlas): the error stays visible either way; a background post-break failure
            // also arms one retry for the foreground, and a failed retry arms nothing.
            _ = foregroundRetry.resumeFailed(attempt: attempt, generation: attempts.queueGeneration,
                                             afterBreak: afterBreak)
        }
    }

    // MARK: - J-rail Shuffle, Repeat, Previous

    /// Upcoming entries, in the order `entries` names. First match on track id and
    /// whether a song is attached. Anything left over stays at the end.
    private func tracks(matching entries: [QueueTransport.Entry], in tracks: [Track]) -> [Track] {
        var remaining = tracks
        var ordered: [Track] = []
        ordered.reserveCapacity(tracks.count)
        for entry in entries {
            if let index = remaining.firstIndex(where: {
                $0.id == entry.trackID && ($0.song != nil) == entry.hasSong
            }) {
                ordered.append(remaining.remove(at: index))
            }
        }
        ordered.append(contentsOf: remaining)
        return ordered
    }

    private func queueTransportEntries(_ tracks: [Track]) -> [QueueTransport.Entry] {
        tracks.map { QueueTransport.Entry(trackID: $0.id, hasSong: $0.song != nil) }
    }

    private func freshTransportSeed() -> UInt64 {
        var generator = SystemRandomNumberGenerator()
        return generator.next()
    }

    /// The queue in the order it will play, after a shuffle-on start or a restore.
    func djTracksInPlayOrder() -> [DJTrack] {
        queue.map { DJTrack(id: $0.id, title: $0.title, artist: $0.artistName, origin: $0.origin) }
    }

    /// A replaced queue drops the old restore order. Shuffle, when on, reshuffles the new tail.
    /// `adoptMovedPlayer` is false only for a fresh `play()`, which replaces the player next.
    @discardableResult
    private func noteTransportQueueReplaced(startIndex: Int, adoptMovedPlayer: Bool = false) -> Bool {
        let head = queue.isEmpty ? 0 : min((queue.indices.contains(startIndex) ? startIndex : 0) + 1, queue.count)
        let upcoming = Array(queue.dropFirst(head))
        let ordered = queueTransport.noteQueueReplaced(upcoming: queueTransportEntries(upcoming),
                                                       seed: freshTransportSeed())
        if queueTransport.shuffleEnabled {
            queue = Array(queue.prefix(head)) + tracks(matching: ordered, in: upcoming)
        }
        return trimInsertedTailIfNextSongChanged(adoptMovedPlayer: adoptMovedPlayer)
    }

    /// Shuffle. The current entry stays. The tail is rewritten, a stale inserted
    /// song is removed, then the DJ replans from the order that will play.
    func toggleShuffle() async {
        let head = min(queueIndex + 1, queue.count)
        let upcoming = Array(queue.dropFirst(head))
        let ordered = queueTransport.toggleShuffle(upcoming: queueTransportEntries(upcoming),
                                                   seed: freshTransportSeed())
        let tail = tracks(matching: ordered, in: upcoming)
        queue = Array(queue.prefix(head)) + tail
        let adopted = trimInsertedTailIfNextSongChanged(adoptMovedPlayer: true)
        send(.shuffleSet(queueTransport.shuffleEnabled))
        send(.upcomingReordered(tail.map(\.info)))
        // Recovery already replanned from the song that is playing. A second
        // reorder while the session still had the old index would prepare it again.
        if !adopted {
            await onQueueReordered?(djTracksInPlayOrder())
        }
    }

    /// The MusicKit tail, when there is one, is the next song from before this reorder.
    /// If the player is still on the song the tail was queued behind and the next song
    /// changed, remove the tail. If the player has already moved onto that tail, adopt
    /// the song that is playing instead of trimming (the tail is the current entry, so
    /// a trim removes nothing). With no tail, the player is unchanged.
    /// True when the moved-on path adopted and replanned.
    @discardableResult
    private func trimInsertedTailIfNextSongChanged(adoptMovedPlayer: Bool) -> Bool {
        guard let pending = queueTail.pending else { return false }
        // A nil current entry is unknown, not "moved on". Leave the tail for the next poll.
        guard player.queue.currentEntry != nil else { return false }
        let playerEntryID = player.queue.currentEntry?.id
        let stillOnHead = playerEntryID == pending.headEntryID
        if stillOnHead || !adoptMovedPlayer {
            if !stillOnHead {
                queueTail.clear()
                return false
            }
            let nextIndex = queueIndex + 1
            let nextID = queue.indices.contains(nextIndex) ? queue[nextIndex].song?.id.rawValue : nil
            guard let reason = BackgroundQueueTail.trimForNextSongChange(
                insertedSongID: pending.nextSongID, nextSongID: nextID) else { return false }
            trimQueueTail(reason)
            return false
        }
        let playedSongID = player.queue.currentEntry.flatMap(Self.songID(of:))
        applyTailRecovery(finished: pending.afterIndex, playedSongID: playedSongID)
        return true
    }

    /// Repeat. Off, then all, then one, then off.
    func cycleRepeat() {
        let mode = queueTransport.cycleRepeat()
        send(.repeatModeSet(mode))
    }

    /// Previous. Past 3 seconds, seek to the start when the song can be seeked.
    /// Otherwise load the nearest earlier playable entry. No wrap, and no new break.
    /// The queue's Previous decision. The J-rail layout is what turns it into enabled or not.
    func previousDecision() -> QueueTransport.PreviousDecision {
        queueTransport.previous(queue: queueTransportEntries(queue), index: queueIndex,
                                position: playbackTime, canSeek: snapshot.canSeek)
    }

    func previous() async {
        let decision = queueTransport.previous(queue: queueTransportEntries(queue), index: queueIndex,
                                              position: playbackTime, canSeek: snapshot.canSeek)
        switch decision {
        case .restartCurrent:
            _ = seek(to: 0, trackID: currentTrack?.id)
        case let .play(index):
            await loadTransportIndex(index, userInitiated: true, dropBreakForSongLeft: true)
        case .blocked, .unavailable:
            break
        }
    }

    /// Repeat one reloads the entry that just ended. Repeat all at the end wraps.
    /// Both skip the prepared break. Repeat off, and repeat all with a later index, do not.
    private func transportOwnsNaturalEnd(finishedIndex: Int) -> Bool {
        switch queueTransport.naturalEnd(queue: queueTransportEntries(queue), index: finishedIndex) {
        case .existingBoundary:
            return false
        case .reloadCurrent:
            Task { @MainActor in
                await self.loadTransportIndex(finishedIndex, userInitiated: false, dropBreakForSongLeft: false)
            }
            return true
        case let .wrap(index):
            Task { @MainActor in
                await self.loadTransportIndex(index, userInitiated: false, dropBreakForSongLeft: true)
            }
            return true
        }
    }

    private static func finishedIndex(_ step: BoundaryStep) -> Int {
        switch step {
        case let .advancedEntry(finishedIndex, _),
             let .plannedHandoff(finishedIndex, _, _),
             let .stopped(finishedIndex, _):
            return finishedIndex
        }
    }

    /// Load `index` the way `skip()` loads the next index: no new DJ break.
    private func loadTransportIndex(_ index: Int, userInitiated: Bool, dropBreakForSongLeft: Bool) async {
        guard queue.indices.contains(index) else { return }
        if userInitiated {
            boundaries.userRequestedChange()
            sessionPolicy.userPlay()
        }
        let attempt = beginAttempt(userChangedQueue: userInitiated)
        let generation = attempts.queueGeneration
        onBreakMustStop?(nil)
        if dropBreakForSongLeft {
            onSongSkipped?(queueIndex)
        }
        queueIndex = index
        currentTrack = queue[index]
        send(.userSkipped(nextIndex: index))
        guard queue[index].song != nil else {
            noteLoadedTargetStale()
            return
        }
        if userInitiated {
            _ = await loadSkippedSong(at: index, attempt: attempt, generation: generation)
            return
        }
        do {
            try await startTrack(at: index, autoplay: true, userInitiated: false, attempt: attempt)
        } catch MusicKitError.superseded {
            return
        } catch {
            guard attempts.isCurrent(attempt) else { return }
            applyStartFailure(.threw(PlaybackErrorCode(error)), attempt: attempt)
        }
    }

    /// A user skip is not a natural boundary: no DJ break is triggered by it.
    ///
    /// #444 (-Echo): a second explicit Next while this one is awaiting `play()` stores one more
    /// advance (a third stores nothing). A MusicKit clear of the song being loaded recovers that
    /// song; it does not mint another Next. Pause, route loss, and an interruption invalidate the
    /// chain so a stored advance or a reload cannot clear that hold.
    func skip() async throws {
        installSkipGate()
        boundaries.noteUserSkip()
        await startSkip(skipCoordinator.requestAdvance())
    }

    /// Runs the chain for a Next the coordinator accepted (`requestAdvance` or `noteCutAsNext`).
    private func startSkip(_ intake: SkipCoordinator.Intake) async {
        switch intake {
        case .queueOneMore, .ignore, .beginWhenIdle:
            // `.beginWhenIdle`: this Next is a new command after a cancelled chain. That chain
            // starts it when it exits. Starting another chain here would no-op on `chainRunning`.
            return
        case .begin:
            break
        }
        boundaries.setSkipLoadInFlight(true)
        await runSkipChain(first: .advance)
        if !isPlaying { boundaries.setSkipLoadInFlight(false) }
    }

    private func installSkipGate() {
        guard skipCoordinator.stepGate == nil else { return }
        skipCoordinator.stepGate = { [weak self] in
            guard let self else { return (false, true) }
            return (self.sessionPolicy.userWantsPlayback, self.sessionPolicy.pausedBySystem)
        }
    }

    private func runSkipChain(first: SkipJob = .advance) async {
        let surface: @MainActor (SkipTerminalFailure) -> Void = { [weak self] failure in
            self?.surfaceSkipFailure(failure, reason: SkipSurfaceReason(failure))
        }
        let resume: @MainActor () async -> Void = { [weak self] in
            await self?.resumeIfAllowed()
        }
        let body: @MainActor (SkipJob) async -> SkipLoadResult = { [weak self] job in
            guard let self else { return .cancelled }
            let result = await self.oneSkip(job)
            self.logPlayback(PlaybackLog.skipStep(job: job, target: self.queueIndex, result: result))
            return result
        }
        if first == .reload {
            await skipCoordinator.runRecovery(surface: surface, resume: resume, body)
        } else {
            await skipCoordinator.runChain(surface: surface, resume: resume, body)
        }
    }

    /// One step of `skip()`. `.advance` is an explicit Next: it may call `userPlay()`.
    /// `.reload` loads the song already selected and must not clear a system hold.
    private func oneSkip(_ job: SkipJob) async -> SkipLoadResult {
        guard skipCoordinator.admits(job) else { return .cancelled }
        switch job {
        case .advance:
            // `.beginWhenIdle` enters here, after pause, route loss, or interruption cleared the
            // flag. Without it, a lock-screen clear of this load is `noProgressEnd` and the chain
            // reports `.playing` on an empty queue.
            boundaries.setSkipLoadInFlight(true)
            boundaries.userRequestedChange()
            sessionPolicy.userPlay()
            // A skip replaces what plays: an older start or a pending boundary's next song is stale.
            let attempt = beginAttempt(userChangedQueue: true)
            let generation = attempts.queueGeneration
            // The skipped song's break, speaking or prepared, belongs to that song and must not play.
            onBreakMustStop?(nil)
            onSongSkipped?(queueIndex)
            // #367: before the end check, so a Skip from the last song continues the station.
            stationSongsBeforeSkip?(queueIndex)
            // Repeat all on the last entry wraps. Repeat off and repeat one keep today's Next.
            let next: Int
            switch queueTransport.userNext(queue: queueTransportEntries(queue), index: queueIndex) {
            case .existingSkip, .endOfQueue:
                next = queueIndex + 1
            case let .wrap(index):
                next = index
            }
            guard queue.indices.contains(next) else {
                boundaries.setSkipLoadInFlight(false)
                noteLoadedTargetStale()
                #if DEBUG || AERODJ_P0_DIAG
                cancelAirPlayGapMusicPlayingStamp()
                #endif
                player.stop()
                isPlaying = false
                send(.queueFinished)
                stateMachine.apply(.stop)
                return .queueStopped
            }
            // Commit the target before the load can throw, so a failure stays on this song
            // instead of reloading the one the snapshot already left.
            queueIndex = next
            skipCoordinator.noteSelected(index: next)
            currentTrack = queue[next]
            send(.userSkipped(nextIndex: next))
            if queue[next].song == nil {
                boundaries.setSkipLoadInFlight(false)
                noteLoadedTargetStale()
                return .failed(.songUnavailable, target: next)
            }
            let result = await loadSkippedSong(at: next, attempt: attempt, generation: generation)
            guard attempts.ownsLoad(attempt: attempt, generation: generation) else { return .cancelled }
            switch result {
            case .cancelled, .failed, .queueStopped:
                boundaries.setSkipLoadInFlight(false)
                noteLoadedTargetStale()
            case .loadCut:
                noteLoadedTargetStale()
            case .playing:
                break
            }
            return result
        case .reload:
            guard skipCoordinator.admits(job) else { return .cancelled }
            boundaries.userRequestedChange()
            let attempt = beginAttempt(userChangedQueue: false)
            let generation = attempts.queueGeneration
            // Stop a line that started while the load was failing. Do not cut the song we are
            // reloading: `onSongSkipped` would drop the break `songStarted` just planned for it.
            // Do not call `userPlay()`: that would clear a route or interruption hold.
            onBreakMustStop?(nil)
            guard queue.indices.contains(queueIndex) else {
                boundaries.setSkipLoadInFlight(false)
                noteLoadedTargetStale()
                return .queueStopped
            }
            boundaries.setSkipLoadInFlight(true)
            if queue[queueIndex].song == nil {
                noteLoadedTargetStale()
                return .failed(.songUnavailable, target: queueIndex)
            }
            let result = await loadSkippedSong(at: queueIndex, attempt: attempt, generation: generation)
            guard attempts.ownsLoad(attempt: attempt, generation: generation) else { return .cancelled }
            if case .playing = result {
            } else {
                boundaries.setSkipLoadInFlight(false)
                noteLoadedTargetStale()
            }
            return result
        }
    }

    /// `startTrack` for a skip step. A superseded attempt or a hold that landed during the await
    /// stops the chain. A throw is a terminal failure of this target, not a silent pause and not
    /// a jump to another song.
    private func loadSkippedSong(at index: Int, attempt: PlaybackAttemptID, generation: Int) async -> SkipLoadResult {
        let raw: SkipLoadResult
        do {
            try await startTrack(at: index, autoplay: true, userInitiated: true, attempt: attempt)
            if !sessionPolicy.userWantsPlayback || sessionPolicy.pausedBySystem {
                raw = .cancelled
            } else {
                raw = isPlaying ? .playing : .loadCut(target: index)
            }
        } catch MusicKitError.superseded {
            raw = .cancelled
        } catch {
            let message = Self.playbackFailureMessage(error, attempt: attempt)
            if message == PlaybackFailureCopy.message(for: .songUnavailable) {
                raw = .failed(.songUnavailable, target: index)
            } else {
                raw = .failed(.couldNotStart, target: index)
            }
        }
        // A throw is `.failed` only for the attempt that is still loading. A newer Play is `.cancelled`.
        return SkipStepOutcome.admit(raw, attempt: attempt, generation: generation, attempts: attempts)
    }

    /// Explicit and remote Play. An in-flight skip is over: its follow-up and its load flag stop now.
    /// #453: this includes a chain that is ending and awaiting its owed resume, so a Next stored
    /// there does not advance past the song this Play started.
    private func stopSkipForPlay() {
        guard skipCoordinator.hasPendingSkipWork else { return }
        skipCoordinator.invalidate(.userPlay)
        boundaries.setSkipLoadInFlight(false)
    }

    /// Recoverable banner and honest paused transport for a skip that cannot start. The queue
    /// index is left on the song that failed.
    ///
    /// The flag is cleared on every exit, including the early returns. This runs synchronously
    /// on the main actor, before `runChain` drops `isInFlight` and before any newer `skip()` can
    /// set the flag, so the clear cannot belong to a newer chain. Gating it on `!isInFlight`
    /// would miss the in-chain failure, which is reported while the chain is still active.
    private func surfaceSkipFailure(_ failure: SkipTerminalFailure, reason: SkipSurfaceReason) {
        defer { boundaries.setSkipLoadInFlight(false) }
        logPlayback(PlaybackLog.skipSurface(reason: reason, index: queueIndex))
        noteLoadedTargetStale()
        // The MusicKit queue may still be the song we left. Stop it so that song is not audible
        // under the new index, and so the next poll cannot treat it as the song that failed.
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        player.pause()
        isPlaying = false
        boundaries.pausedByApp(.userPause)
        if sessionPolicy.userWantsPlayback {
            _ = sessionPolicy.userPause()
        }
        guard let attempt = attempts.current else { return }
        let effect = SkipFailureSurface.effect(failure, attempt: attempt, current: attempts.current)
        guard effect != .none else { return }
        if effect.cancelsConfirm { cancelPlaybackConfirmTimeout() }
        if let message = effect.message { lastError = message }
        isPlaying = false
        for event in effect.events { send(event) }
    }

    /// Loads one song into the player. Only the current song is queued, so it ends on its own and
    /// the next one starts only through `startNextTrack` or a user action. #304 R1: in the
    /// background the next station song may be queued behind it (`queueNextSongIfAllowed`); this
    /// load replaces that tail too.
    /// With `autoplay` false (the user paused during a break) the song waits, loaded and paused.
    /// `attempt` is the start this load belongs to. After the await, a superseded attempt throws
    /// `MusicKitError.superseded` and changes nothing: no UI event, no song-start report.
    func startTrack(at index: Int, autoplay: Bool, userInitiated: Bool = false,
                    attempt: PlaybackAttemptID) async throws {
        guard queue.indices.contains(index) else {
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.startTrack(.notQueued, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
            #endif
            return
        }
        guard let song = queue[index].song else {
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.startTrack(.songUnavailable, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
            #endif
            throw MusicKitError.playbackFailed(message: PlaybackFailureCopy.message(for: .songUnavailable))
        }
        queueIndex = index
        currentTrack = queue[index]
        updateRemoteNextEnabled()
        // Build 9 P0: every queue load is the app's own change. Without this, loading the
        // next song (`startNextTrack`) while MusicKit still reported `.playing` could read as
        // a natural end of the entry just replaced, and advance again: the auto-skip chain.
        boundaries.userRequestedChange()
        player.queue = ApplicationMusicPlayer.Queue(for: [song])
        // #304 R1: a new one-song queue. A tail queued behind the previous song went with it.
        queueTail.queueReplaced()
        finishedEntryID = nil
        noteLoadedTarget(index)
        guard autoplay else {
            isPlaying = false
            armDeferredStart(index)
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.startTrack(.autoplayOff, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
            #endif
            return
        }
        guard sessionPolicy.mayAutoResume else {
            // Keep #88 deferral for natural-boundary / auto starts. Only user-initiated
            // starts (search play, skip, explicit resume path) raise an error.
            isPlaying = false
            armDeferredStart(index)
            switch HeldStartPolicy.action(userInitiated: userInitiated) {
            case .deferSilently:
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.startTrack(.deferredSilently, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
                #endif
                return
            case .deferAndReport:
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.startTrack(.deferAndReport, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
                #endif
                throw LoadedButDeferredStart.onHold
            }
        }
        let generation = attempts.queueGeneration
        do {
            let started = try await playIfStillAllowed(attempt: attempt)
            guard attempts.ownsLoad(attempt: attempt, generation: generation) else { throw MusicKitError.superseded }
            guard started else {
                armDeferredStart(index)
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.startTrack(.refused, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
                #endif
                // Honest UI: not playing. The queue does not advance.
                applyStartFailure(.refused(pausedBySystem: sessionPolicy.pausedBySystem), attempt: attempt)
                return
            }
            // #444 (-Atlas): our own play() returned for this song. If a lock-screen Next clears it
            // before the 1 s poll has seen it, the detector reports that clear as a skip-load cut.
            boundaries.noteOwnPlayReturned()
        } catch MusicKitError.superseded {
            throw MusicKitError.superseded
        } catch {
            if attempts.ownsLoad(attempt: attempt, generation: generation) { noteLoadedTargetStale() }
            throw error
        }
        deferredStart.clear()
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.startTrack(.started, index: index, queueCount: queue.count, userInitiated: userInitiated, gates: p0Gates)
        #endif
        #if DEBUG || AERODJ_P0_DIAG
        // After nextPlay is recorded: stamp `.playing` now if MusicKit already shows it,
        // otherwise keep reading the real status until it does, without waiting for beginPoll.
        armAirPlayGapMusicPlayingStamp(for: attempt)
        #endif
        noteSongStarted(index: index, duration: song.duration)
    }

    /// Starts the song after `index` when the break for `index` is over.
    /// Build 9 P0 (-Atlas, race found by Fry's review too): the boundary task in `PlayerView`
    /// calls this after awaiting the break. The poll armed it with the queue generation before
    /// that await; a tap or skip since then makes it stale, and it loads nothing. Without this,
    /// a tap during the break (or during `naturalBoundary`) was replaced by song 2 of the new queue.
    func startNextTrack(after index: Int) async {
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.startNextTrack(.called, after: index, queueCount: queue.count, gates: p0Gates)
        #endif
        guard attempts.takeNext(after: index) else {
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.startNextTrack(.takeNext(false), after: index, queueCount: queue.count, gates: p0Gates)
            #endif
            return
        }
        releaseSongEndHoldIfAllowed(finished: index)
        // Station queue (-Atlas; flagged for Claude): a station change that applied at this boundary
        // replaces the queue here, through the same path as a tap. Otherwise nothing changes.
        let next = index + 1
        var fellBackToOldQueue = false
        if let startStation = stationQueueAtBoundary?(index) {
            // #204 (-Atlas): a failed station start used to return here with the new queue unplayed
            // and the old one gone. Now, if nothing newer happened since (Core's generation check),
            // the old queue comes back and its next song loads below, exactly as without a station.
            let oldQueue = queue
            let generationBefore = attempts.queueGeneration
            let result = await startStation()
            guard StationHandOffFallback.loadsOldQueueNext(
                result: result, generationBefore: generationBefore, generationNow: attempts.queueGeneration,
                next: next, oldQueueCount: oldQueue.count) else { return }
            logPlayback(PlaybackLog.stationHandOffFallback(next: next))
            // The app queue is replaced (the failed hand-off already ended the previous song's
            // watch in the usual case; cancel anyway so a stale watch cannot poll this restore).
            cancelGapEndWatch()
            queue = oldQueue
            // The old queue is coming back and its next song loads below. The default
            // leaves adoptMovedPlayer false, so a tail the player has already left is not adopted.
            let adoptedMovedTail = noteTransportQueueReplaced(startIndex: next)
            send(.queueStarted(tracks: queue.map(\.info), startIndex: next, station: snapshot.station))
            if !adoptedMovedTail {
                await onQueueReordered?(djTracksInPlayOrder())
            }
            fellBackToOldQueue = true
        }
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.startNextTrack(.indexOK(queue.indices.contains(next)), after: index, queueCount: queue.count, gates: p0Gates)
        #endif
        guard queue.indices.contains(next) else { return }
        nextStartRun = NextSongStartRun(target: next, generation: attempts.queueGeneration)
        await runNextStart(fellBackToOldQueue: fellBackToOldQueue, resumingAfter: nil)
    }

    /// #302 (-Atlas) / #727 (-Fry): starts `nextStartRun.target`, and on a thrown start advances
    /// once to the next song without a new intro (at most one retry, shared with a watchdog
    /// timeout). Entries with no song or no track id are skipped before that retry is spent.
    /// When every remaining entry is empty, the run ends the queue and does not retry.
    /// `resumingAfter`: the timed-out attempt when the next-start watchdog retries; the retry only
    /// runs if nothing newer started and no tap or skip replaced the queue since.
    private func runNextStart(fellBackToOldQueue: Bool, resumingAfter: PlaybackAttemptID?) async {
        if let resumingAfter, let run = nextStartRun,
           !attempts.ownsLoad(attempt: resumingAfter, generation: run.generation) {
            return
        }
        while var run = nextStartRun, !run.isFinished {
            // A cancelled boundary task must not start a later song or spend the retry.
            if Task.isCancelled { return }
            let slots = queue.map { NextPlayableTarget.Slot(trackID: $0.id, hasSong: $0.song != nil) }
            let before = run.target
            switch run.skipUnresolvableEntries(in: slots) {
            case .endOfQueue:
                nextStartRun = run
                currentTrack = nil
                isPlaying = false
                stateMachine.apply(.stop)
                send(.queueFinished)
                return
            case let .start(playable):
                if playable != before {
                    send(.naturalBoundary(nextIndex: playable))
                }
                nextStartRun = run
            }
            if Task.isCancelled { return }
            let target = run.target
            let attempt = beginAttempt(userChangedQueue: false)
            run.began(attempt)
            nextStartRun = run
            do {
                try await startTrack(at: target, autoplay: true, attempt: attempt)
                // #367 (-Fry): this song is MusicKit's last entry. One lock-screen Next that cuts
                // it in its first 2 s is the user's Next, not a failed start.
                if isPlaying, attempts.isCurrent(attempt) { boundaries.noteNextTrackPlayReturned() }
                if fellBackToOldQueue, attempts.isCurrent(attempt) {
                    // The old queue plays on: the failed hand-off's banner no longer applies. A held
                    // (deferred) load leaves `.preparing` honestly, like a refused start.
                    if isPlaying {
                        lastError = nil
                        send(.errorCleared)
                    } else {
                        send(.playbackStartRefused)
                    }
                }
                // #727 (-Fry): `play()` returned for this song (not held, not refused).
                if attempts.isCurrent(attempt), deferredStart.index == nil {
                    armNextStartConfirm(for: attempt, fellBack: fellBackToOldQueue)
                }
                return
            } catch is CancellationError {
                return
            } catch MusicKitError.superseded {
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.startTrack(.superseded, index: target, queueCount: queue.count, userInitiated: false, gates: p0Gates)
                #endif
                return
            } catch {
                if Task.isCancelled { return }
                let code = PlaybackErrorCode(error)
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.startTrack(.error(code), index: target, queueCount: queue.count, userInitiated: false, gates: p0Gates)
                #endif
                guard var failedRun = nextStartRun else { return }
                let recovery = failedRun.failed(.threw(code), attempt: attempt,
                                                attemptIsCurrent: attempts.ownsLoad(attempt: attempt, generation: failedRun.generation),
                                                queueCount: queue.count)
                nextStartRun = failedRun
                switch recovery {
                case .ignore:
                    return
                case .retry(let retryIndex):
                    // #302 (-Atlas): advance once to k+2 without a new intro (at most one retry).
                    send(.naturalBoundary(nextIndex: retryIndex))
                case .stop(let banner):
                    reportError(banner)
                    return
                }
            }
        }
    }

    /// #727 (-Fry): the next-song start arms no #109 confirm (transport stays `.playing` across a
    /// natural boundary), so a `play()` that returned but never reached `.playing` left music
    /// stopped with nothing reported. This watches that one attempt with the same watchdog. While
    /// transport is `.playing` or `.preparing` the start is still owed; a user pause stops it.
    private func armNextStartConfirm(for attempt: PlaybackAttemptID, fellBack: Bool) {
        cancelNextStartConfirm()
        nextStartConfirmTask = Task { @MainActor [weak self] in
            var watchdog = PlaybackConfirmWatchdog(attempt: attempt)
            while !watchdog.isFinished {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                let status = MusicKitService.confirmStatus(self.player.state.playbackStatus)
                let owed = (self.snapshot.transport == .playing || self.snapshot.transport == .preparing)
                    && !self.isBreakActive
                switch watchdog.observe(status: status,
                                        transportIsPreparing: owed,
                                        currentAttempt: self.attempts.current) {
                case .confirmed:
                    self.nextStartRun?.confirmed(attempt)
                    self.confirmStart(attempt)
                    return
                case .stopWaiting, .superseded, .failInterrupted:
                    // An interruption is the session policy's to handle, never a reason to skip a song.
                    return
                case .reportTimeoutKeepPlayer:
                    if self.nextStartTimedOut(attempt, fellBack: fellBack) { return }
                    self.reportConfirmProblem(.confirmDeadline(last: status), attempt: attempt)
                case .keepWaiting:
                    continue
                }
            }
        }
    }

    /// #727 (-Fry): the next-song start timed out. Same policy as a thrown start: true when it
    /// advanced once to the song after (no new intro); false to keep today's slow-start report.
    private func nextStartTimedOut(_ attempt: PlaybackAttemptID, fellBack: Bool) -> Bool {
        guard var run = nextStartRun else { return false }
        let failedIndex = run.target
        let recovery = run.failed(.confirmTimedOut, attempt: attempt,
                                  attemptIsCurrent: attempts.ownsLoad(attempt: attempt, generation: run.generation),
                                  queueCount: queue.count)
        nextStartRun = run
        guard let advance = NextSongStartRun.advanceEvent(for: recovery) else { return false }
        // As `skip()`: the stalled song's break (speaking or prepared) and talk-over must not survive.
        onBreakMustStop?(nil)
        onSongSkipped?(failedIndex)
        send(advance)
        Task { @MainActor [weak self] in
            await self?.runNextStart(fellBackToOldQueue: fellBack, resumingAfter: attempt)
        }
        return true
    }

    /// #302 (-Atlas): ID of `queue[index + 1]` when it has no MusicKit `Song` and cannot play.
    /// Used before handing out a break so the DJ never announces an unplayable next song.
    func unplayableNextTrackID(after index: Int) -> String? {
        let next = index + 1
        guard queue.indices.contains(next), queue[next].song == nil else { return nil }
        return queue[next].id
    }

    /// Called when a spoken interlude is ready: transition -> voice.
    func beginInterlude() {
        stateMachine.apply(.interludeReady)
    }

    /// Called when the spoken interlude ends: voice -> music.
    func endInterlude() {
        stateMachine.apply(.interludeEnded)
    }

    /// The UI's dismiss action for a recoverable error. Playback is not affected.
    func dismissError() {
        lastError = nil
        send(.errorCleared)
    }

    /// Surfaces a non-fatal error in the player UI without interrupting playback.
    func reportError(_ message: String) {
        lastError = message
        send(.errorRaised(PlaybackError(kind: .resumeFailed, message: message, isRecoverable: true)))
    }

    /// DJ break lifecycle, reported by the interlude adapter.
    func djStarted(_ line: String) { send(.djStarted(line: line)) }
    func djFinished() { send(.djFinished) }
    func djCancelled() { send(.djCancelled) }

    /// A failed DJ line. The show continues; the UI shows a recoverable error.
    func reportSpeechError(_ message: String) {
        lastError = message
        send(.djFailed(message: message))
    }

    private func send(_ event: PlaybackEvent) {
        snapshot = engine.apply(event)
        updateRemoteNextEnabled()
    }

    /// P0 lock-screen skip (-Echo): Next is enabled only while the app's queue has a next song.
    private func updateRemoteNextEnabled() {
        guard remoteCommandsInstalled else { return }
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled =
            RemoteNextCommand.isEnabled(queueIndex: queueIndex, queueCount: queue.count)
    }

    /// Called when a boundary has no DJ line: transition -> music, so playback never sticks.
    func skipInterlude() {
        stateMachine.apply(.noInterlude)
    }

    // MARK: - #304 R1: the next song behind the playing one while in the background

    /// #304 R1 (-Atlas): the app went to the background. When Core's `BackgroundQueueTail` allows
    /// it, the next station song is queued behind the playing one, so MusicKit advances on its own
    /// if iOS suspends the app (and its 1 Hz poll) before the song ends. Each background poll asks
    /// again, so a song that starts there (or is still settling) gets its tail too.
    func sceneEnteredBackground() {
        queueTail.sceneEnteredBackground()
        foregroundRetry.sceneEnteredBackground()
        queueNextSongIfAllowed(headPlaying: player.state.playbackStatus == .playing,
                               headPosition: player.playbackTime)
    }

    /// #304 R1 (-Atlas): back in the foreground. One poll now: it adopts the next song if MusicKit
    /// already moved to it, and otherwise trims the tail so the player holds one song again.
    func sceneBecameActive() {
        queueTail.sceneBecameActive()
        lastQueueTailKeep = nil
        retryFailedBreakResumeIfArmed()
        guard pollTimer != nil else { return }
        pollPlaybackPosition()
    }

    /// #304 R2 (-Atlas): a post-break resume threw while the app was in the background. Back in the
    /// foreground it runs once more, only if no newer start, queue change or pause happened since.
    private func retryFailedBreakResumeIfArmed() {
        guard foregroundRetry.sceneBecameActive(current: attempts.current, generation: attempts.queueGeneration,
                                                mayAutoResume: sessionPolicy.mayAutoResume) == .retryResume else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.resumeIfAllowed()
            self.foregroundRetry.retryReturned()
        }
    }

    /// #304 R1 (-Atlas): boundary work was just armed for song `finishedIndex`: a DJ break began
    /// preparing or is ready (PlayerView's DJ state stream), or a talk-over claimed the boundary
    /// and is about to duck (TalkoverCoordinator). The queued tail is trimmed now, before any duck
    /// or voice; the poll's trim stays as the backstop.
    func boundaryWorkWasArmed(afterTrack finishedIndex: Int) {
        guard case let .trim(reason) = queueTail.workArmed(afterIndex: finishedIndex,
                                                             entryID: player.queue.currentEntry?.id) else { return }
        trimQueueTail(reason)
    }

    /// Armed when a break is running, or the composition root reports work for that boundary.
    private func boundaryIsArmed(_ finishedIndex: Int) -> Bool {
        isBreakActive || (boundaryWorkArmed?(finishedIndex) ?? true)
    }

    private func queueNextSongIfAllowed(headPlaying: Bool, headPosition: TimeInterval?) {
        let index = queueIndex
        let loaded = loadedTarget.flatMap { $0.generation == attempts.queueGeneration ? $0.index : nil }
        let widen = {
            self.queueTail.widen(queueIndex: index, queueCount: self.queue.count,
                                 loadedIndex: self.skipCoordinator.hasPendingSkipWork ? nil : loaded,
                                 headPlaying: headPlaying, headPosition: headPosition,
                                 boundaryWorkArmed: self.boundaryIsArmed(index))
        }
        var decision = widen()
        if decision == .keepOneSong(.refillBoundary),
           queueTail.mayAskForFill(afterIndex: index, generation: attempts.queueGeneration,
                                   uptime: ProcessInfo.processInfo.systemUptime) {
            // #304 R1 refill boundary (-Fry): the station's next songs go behind the queue first, so
            // the next song is no longer the last; then the tail policy is asked again. Nothing
            // appended (not a station queue, not built yet): one song, as before.
            let count = queue.count
            stationSongsBeforeTail?(index)
            if queue.count > count { decision = widen() }
        }
        guard case let .queueNext(afterIndex, nextIndex) = decision else {
            if case let .keepOneSong(reason) = decision { noteQueueTailKept(index: index, reason: reason) }
            return
        }
        // A transient current entry makes MusicKit insert at the head of the queue, not behind it.
        guard let song = queue[nextIndex].song, let head = player.queue.currentEntry, !head.isTransient else {
            noteQueueTailKept(index: index, reason: .notLoaded)
            return
        }
        lastQueueTailKeep = nil
        let generation = attempts.queueGeneration
        let songID = song.id.rawValue
        // Recorded before the await, so a poll during the insert already knows the tail (and no
        // second insert starts).
        queueTail.noteQueued(afterIndex: afterIndex, generation: generation, headEntryID: head.id, nextSongID: songID)
        Task { @MainActor [weak self] in
            await self?.insertQueueTail(song, afterIndex: afterIndex, nextIndex: nextIndex, generation: generation)
        }
    }

    private func insertQueueTail(_ song: Song, afterIndex: Int, nextIndex: Int, generation: Int) async {
        let songID = song.id.rawValue
        do {
            try await player.queue.insert(song, position: .tail)
        } catch {
            if queueTail.pending?.generation == generation, queueTail.pending?.afterIndex == afterIndex {
                queueTail.clear()
            }
            logPlaybackError("queueTailInsert", error)
            logPlayback(PlaybackLog.queueTailInsertFailed(after: afterIndex))
            return
        }
        guard queueTail.pending?.generation == generation, queueTail.pending?.afterIndex == afterIndex,
              attempts.queueGeneration == generation, queueIndex == afterIndex else {
            // A new queue load, a trim or an adoption happened during the await. If the insert
            // landed behind a newer song, remove it: only entries after the current one are touched.
            if queueTail.pending?.nextSongID != songID { removeEntriesAfterCurrent(songID: songID) }
            return
        }
        logPlayback(PlaybackLog.queueTailQueued(after: afterIndex, next: nextIndex))
    }

    /// The keep reason is logged once per change, not on every background poll.
    private func noteQueueTailKept(index: Int, reason: BackgroundQueueTail.KeepReason) {
        guard reason != .foreground, reason != .alreadyQueued else { return }
        if let last = lastQueueTailKeep, last.index == index, last.reason == reason { return }
        lastQueueTailKeep = (index, reason)
        logPlayback(PlaybackLog.queueTailKept(index: index, reason: reason))
    }

    private func queueTailStep(_ observation: PlaybackObservation) -> BackgroundQueueTail.Step {
        let tail = queueTail.pending
        let appNextSongID = tail.flatMap { pending in
            queue.indices.contains(pending.nextIndex) ? queue[pending.nextIndex].song?.id.rawValue : nil
        }
        let entrySongID = tail == nil ? nil : player.queue.currentEntry.flatMap(Self.songID(of:))
        return queueTail.observe(entryID: observation.entryID, entrySongID: entrySongID,
                                 queueIndex: queueIndex, generation: attempts.queueGeneration,
                                 appNextSongID: appNextSongID,
                                 boundaryWorkArmed: tail.map { boundaryIsArmed($0.afterIndex) } ?? false,
                                 uptime: observation.uptime)
    }

    /// Still on the playing song: the player goes back to holding it alone.
    private func trimQueueTail(_ reason: BackgroundQueueTail.TrimReason) {
        guard let tail = queueTail.pending else { return }
        removeEntriesAfterCurrent(songID: tail.nextSongID)
        queueTail.trimmed()
        logPlayback(PlaybackLog.queueTailTrimmed(after: tail.afterIndex, reason: reason))
    }

    /// MusicKit moved to the queued song on its own: song `next` is playing. The app's own
    /// change (the detector is told first), with no break, no skip and no natural-end boundary.
    private func adoptQueueTail(finished: Int, next: Int, woke: Bool) {
        let nextSongID = queue.indices.contains(next) ? queue[next].song?.id.rawValue : nil
        let playedSongID = player.queue.currentEntry.flatMap(Self.songID(of:))
        guard BackgroundQueueTail.songActuallyPlayed(nextSongID: nextSongID, playedSongID: playedSongID) else {
            applyTailRecovery(finished: finished, playedSongID: playedSongID)
            return
        }
        let armed = boundaryIsArmed(finished)
        boundaries.userRequestedChange()
        // #444 (-Fry): a second lock-screen Next that cuts this song in its first 2 s is a Next.
        boundaries.noteQueueTailAdopted()
        finishedEntryID = nil
        queueIndex = next
        currentTrack = queue[next]
        noteLoadedTarget(next)
        send(.naturalBoundary(nextIndex: next))
        // The state machine passes the boundary with no interlude, as a break-less boundary does.
        stateMachine.apply(.trackEnded)
        stateMachine.apply(.noInterlude)
        logPlayback(PlaybackLog.queueTailAdopted(finished: finished, next: next, woke: woke))
        onQueueTailAdopted?(finished, woke && armed)
        noteSongStarted(index: next, duration: queue[next].song?.duration)
    }

    /// One path for "the player has already left the song the tail was queued behind",
    /// used by `adoptQueueTail` and by Shuffle / queue replace. `.unknown` returns
    /// first and leaves the tail alone. Every other branch clears `pending`. Does not
    /// call `songCut` or pause: the listener is already hearing this audio. Reloading
    /// `queue[next]` is not used for the same reason.
    private func applyTailRecovery(finished: Int, playedSongID: String?) {
        // Reloading `queue[next]` is not used: that is a skip, and it would cut audio already playing.
        let ids = queue.map { $0.song?.id.rawValue }
        switch BackgroundQueueTail.recover(playerStillOnHead: false, queueSongIDs: ids,
                                           playedSongID: playedSongID, finishedIndex: finished) {
        case .unknown:
            return
        case .trim:
            queueTail.clear()
            boundaries.userRequestedChange()
            return
        case let .adopt(index):
            queueTail.clear()
            boundaries.userRequestedChange()
            guard queue.indices.contains(index) else { return }
            queueIndex = index
            currentTrack = queue[index]
            noteLoadedTarget(index)
            finishedEntryID = nil
            send(.naturalBoundary(nextIndex: index))
            stateMachine.apply(.trackEnded)
            stateMachine.apply(.noInterlude)
            logPlayback(PlaybackLog.queueTailAdoptedPlayed(index: index))
            let tracks = djTracksInPlayOrder()
            let duration = queue[index].song?.duration
            Task { @MainActor [weak self] in
                await self?.onTailRecovered?(finished, index, tracks, duration)
            }
        case let .offQueue(realNext):
            queueTail.clear()
            boundaries.userRequestedChange()
            finishedEntryID = nil
            logPlayback(PlaybackLog.queueTailOffQueue(finished: finished, realNext: realNext))
            let tracks = djTracksInPlayOrder()
            Task { @MainActor [weak self] in
                await self?.onTailRecovered?(finished, nil, tracks, nil)
            }
        }
    }

    /// MusicKit moved to the queued song while the app was awake, but that boundary has work armed
    /// (or the app's next song changed). Stop the queued song and run the normal boundary: the break,
    /// then `startNextTrack`, which loads the next song alone, as today.
    private func handBackQueueTail(finished: Int, headEntryID: String, tailEntryID: String?) {
        logPlayback(PlaybackLog.queueTailHandedBack(finished: finished))
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        // The entry change is the app's; the detector must not judge it again.
        boundaries.userRequestedChange()
        boundaries.pausedByApp()
        player.pause()
        isPlaying = false
        if transportOwnsNaturalEnd(finishedIndex: finished) { return }
        // The stopped queued entry must not be resumed after the break (`resumeIfAllowed`):
        // `startNextTrack` loads that song again, alone, from its start.
        finishedEntryID = tailEntryID
        attempts.armNext(after: finished)
        send(.naturalBoundary(nextIndex: finished + 1))
        stateMachine.apply(.trackEnded)
        onBoundary?(.naturalEnd(finishedEntryID: headEntryID), finished)
    }

    /// Removes the entries after the player's current one whose song is `songID`, in place on the
    /// live queue, highest index first. Fry's #617 condition: the queue is never reassigned (a
    /// reset restarts or gaps the playing song), and the current entry and everything before it
    /// are never touched.
    private func removeEntriesAfterCurrent(songID: String) {
        let entries = player.queue.entries
        guard let current = player.queue.currentEntry,
              let at = entries.firstIndex(where: { $0.id == current.id }) else { return }
        let doomed = entries.indices.filter { index in
            guard index > at else { return false }
            let entry = entries[index]
            if case let .song(song)? = entry.item { return song.id.rawValue == songID }
            if let song = entry.transientItem as? Song { return song.id.rawValue == songID }
            return false
        }
        for index in doomed.reversed() {
            player.queue.entries.remove(at: index)
        }
    }

    /// The catalog song of a queue entry, also while the entry is still transient.
    private static func songID(of entry: ApplicationMusicPlayer.Queue.Entry) -> String? {
        if case let .song(song)? = entry.item { return song.id.rawValue }
        if let song = entry.transientItem as? Song { return song.id.rawValue }
        return nil
    }

    // MARK: - Track-boundary observation

    /// Poll the player once a second. The boundary detector turns queue-entry
    /// changes into natural boundaries, each reported once. Pauses, calls and
    /// resumes never change the entry, so they cannot trigger a DJ break.
    private func startObserving() {
        guard pollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollPlaybackPosition()
            }
        }
        // Fire on the run loop common modes so it works during scrolling/drag.
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func noteFinishedEntry(_ step: BoundaryStep) {
        releaseSongEndHoldIfAllowed(finished: step.finishedIndex)
        let boundary: PlaybackBoundary
        switch step {
        case let .advancedEntry(_, value), let .plannedHandoff(_, _, value), let .stopped(_, value):
            boundary = value
        }
        switch boundary {
        case let .naturalEnd(id), let .queueFinished(id):
            finishedEntryID = id
        }
    }

    /// One read of the player for the boundary detector (and the AirPlay gap end watch).
    private func playbackObservation() -> PlaybackObservation {
        // Position and duration let the detector see a finish even if the queue keeps its last entry.
        let currentDuration = queue.indices.contains(queueIndex) ? queue[queueIndex].song?.duration : nil
        return PlaybackObservation(
            entryID: player.queue.currentEntry?.id,
            isPlaying: player.state.playbackStatus == .playing,
            position: player.playbackTime,
            duration: currentDuration,
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }

    /// #526 PR A (-Echo): drop a stale AirPlay gap-end watch. Called when the app queue is
    /// replaced (`play`, or the failed station hand-off restore) so a watch armed in a song's
    /// last 3 s cannot fire `pollPlaybackPosition` after a station switch. Disarm first, then
    /// cancel: an in-flight `step` then returns `.stop` and does not poll.
    private func cancelGapEndWatch() {
        gapEndWatch.disarm()
        gapEndWatchTask?.cancel()
        gapEndWatchTask = nil
    }

    /// #526 PR A (-Echo): AirPlay gap route only. In the song's last seconds, read the player at
    /// 10 Hz and run the regular poll below as soon as MusicKit shows an unambiguous end (Core's
    /// `AirPlayGapEndWatch`). It only calls `pollPlaybackPosition`; it never pauses, plays or
    /// touches the session. Any other route, or the #525 kill switch off: never armed.
    private func updateGapEndWatch(_ observation: PlaybackObservation) {
        let armed = gapEndWatch.regularSample(observation,
                                              airPlayGapRoute: !DJLongFormRouteState.shared.talkoverAllowed)
        guard armed else {
            gapEndWatchTask?.cancel()
            gapEndWatchTask = nil
            return
        }
        guard gapEndWatchTask == nil else { return }
        let nanos = UInt64(AirPlayGapEndWatch.watchPollSeconds * 1_000_000_000)
        gapEndWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanos)
                guard let self, !Task.isCancelled else { return }
                switch self.gapEndWatch.step(self.playbackObservation()) {
                case .keepWatching:
                    continue
                case .stop:
                    self.gapEndWatch.disarm()
                    self.gapEndWatchTask = nil
                    return
                case .pollNow:
                    self.gapEndWatch.disarm()
                    self.gapEndWatchTask = nil
                    self.logPlayback("airPlayGapEndWatch pollNow")
                    self.pollPlaybackPosition()
                    return
                }
            }
        }
    }

    private func pollPlaybackPosition() {
        var observation = playbackObservation()
        updateGapEndWatch(observation)
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.beginPoll(observation, before: P0DetectorState(boundaries), queueIndex: queueIndex, queueCount: queue.count)
        #endif
        if observation.isPlaying {
            // Lock-screen / Control Center can start ApplicationMusicPlayer without our
            // playIfStillAllowed gate (build 8 bypass). Re-apply the same hold rule.
            let remote = RemotePlayGate.admit(
                mayAutoResume: sessionPolicy.mayAutoResume,
                userWantsPlayback: sessionPolicy.userWantsPlayback)
            if remote == .pauseBecauseHeld {
                #if AERODJ_P0_DIAG
                P0EventTraceHost.shared.remoteGatePause(queueIndex: queueIndex, queueCount: queue.count, gates: p0Gates)
                #endif
                player.pause()
                isPlaying = false
                if snapshot.transport == .preparing {
                    send(.playbackStartRefused)
                }
                return
            }
            if let attempt = attempts.current,
               PlaybackConfirmPolicy.pollConfirms(position: observation.position,
                                                  transportIsPreparing: snapshot.transport == .preparing,
                                                  reportedThisAttempt: confirmReportedAttempt == attempt) {
                // `.preparing` belongs to the current attempt; a late `.playing` after a reported
                // timeout confirms it and clears that error. #587 (-Fry): the skip path's stall report
                // leaves transport `.playing`, so a reported attempt confirms here too, once.
                confirmStart(attempt)
            }
        }
        // #304 R1 (-Atlas): before the detector, so a song MusicKit advanced to from the queued
        // tail is the app's own change: never a natural end, a remote skip or a skip-load cut.
        switch queueTailStep(observation) {
        case .unchanged, .forget:
            if queueTail.phase == .background, queueTail.pending == nil {
                queueNextSongIfAllowed(headPlaying: observation.isPlaying, headPosition: observation.position)
            }
        case let .trim(reason):
            trimQueueTail(reason)
        case let .adopt(finishedIndex, nextIndex, woke):
            adoptQueueTail(finished: finishedIndex, next: nextIndex, woke: woke)
            // The detector baselines on the adopted song, with that song's duration.
            observation = playbackObservation()
        case let .handBack(finishedIndex, headEntryID):
            handBackQueueTail(finished: finishedIndex, headEntryID: headEntryID, tailEntryID: observation.entryID)
            return
        }
        let interpreted = boundaries.interpret(observation, queueIndex: queueIndex, queueCount: queue.count)
        if boundaries.takeSkipLoadProgress() {
            // Real playback progress. This target may be recovered again after a later skip.
            skipCoordinator.noteProgress()
        }
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.endPoll(interpreted, after: P0DetectorState(boundaries))
        #endif
        guard let step = interpreted else {
            isPlaying = observation.isPlaying
            if boundaries.takeRemoteSkip() {
                // P0 lock-screen skip (-Echo): MusicKit ended the one-song queue mid-song with no
                // cause the app knows of (its own lock-screen Next). Same path as the in-app Skip:
                // no break about the cut song, its prepared break dropped, the next song loads.
                logPlayback("remoteSkip index=\(queueIndex)")
                Task { @MainActor [weak self] in _ = try? await self?.skip() }
                return
            }
            let cut = boundaries.pendingSkipLoadCut
            if boundaries.takeSkipLoadCut(), let cut {
                // #444 build 43 (-Atlas): a clear or rewind of the song a skip loaded. After our own
                // `play()` returned it is the user's lock-screen Next; only while that `play()` is
                // awaiting is it the ambiguous cut #446 recovers. Never `userPlay()` over a hold.
                noteSkipLoadCut(cut)
                return
            }
            if boundaries.takeNoProgressEnd() {
                // #444: the skip chain owns this load. A no-progress re-id is not a failed tap,
                // and pausing it leaves the player stuck. The load cut path handles a real Next.
                if skipCoordinator.isInFlight { return }
                surfaceNoProgressEnd(stillPlaying: observation.isPlaying)
            }
            if boundaries.takeSkipStartStalled(), let attempt = attempts.current {
                // #586 (-Fry): the capped rewind cut's target stayed at 0:00 past #109's deadline.
                // The skip path arms no confirm watchdog, so report it here the same way.
                reportConfirmProblem(.confirmDeadline(last: .paused), attempt: attempt)
            }
            return
        }
        isPlaying = observation.isPlaying
        noteFinishedEntry(step)
        if transportOwnsNaturalEnd(finishedIndex: Self.finishedIndex(step)) { return }
        switch step {
        case let .advancedEntry(finishedIndex, _), let .plannedHandoff(finishedIndex, _, _):
            // Captured before PlayerView's boundary task awaits the break. Re-checked in startNextTrack.
            attempts.armNext(after: finishedIndex)
        case .stopped:
            break
        }
        switch step {
        case let .advancedEntry(finishedIndex, boundary):
            log.notice("boundary naturalEnd finished=\(finishedIndex, privacy: .public)")
            send(.naturalBoundary(nextIndex: finishedIndex + 1))
            queueIndex += 1
            currentTrack = queue.indices.contains(queueIndex) ? queue[queueIndex] : nil
            stateMachine.apply(.trackEnded)
            onBoundary?(boundary, finishedIndex)
        case let .plannedHandoff(finishedIndex, nextIndex, boundary):
            // One song is loaded at a time, so this end is the end of song `queueIndex`.
            // The break runs now; the next song is loaded after it (startNextTrack).
            let signal: QueueEndSignal = observation.entryID == nil ? .entryCleared : .position
            logPlayback(PlaybackLog.queueEnd(finished: finishedIndex, signal: signal))
            send(.naturalBoundary(nextIndex: nextIndex))
            stateMachine.apply(.trackEnded)
            onBoundary?(boundary, finishedIndex)
        case let .stopped(finishedIndex, boundary):
            logPlayback(PlaybackLog.stationFinished(finished: finishedIndex))
            currentTrack = nil
            stateMachine.apply(.stop)
            send(.queueFinished)
            onBoundary?(boundary, finishedIndex)
        }
    }

    /// #444: MusicKit cleared or rewound the song a skip loaded. `SkipLoadCutRoute` decides:
    /// ignored under a hold, the user's Next once our `play()` returned, or the ambiguous cut of our
    /// own awaiting `play()`, which recovers that song once. Past the budget, a song seen playing
    /// advances; only one never seen playing surfaces the error.
    private func noteSkipLoadCut(_ cut: SkipLoadCut) {
        installSkipGate()
        let awaitingPlay = selfStartGate.isAwaitingPlay(attempts.current)
        let route = SkipLoadCutRoute.decide(awaitingOwnPlay: awaitingPlay,
                                            userWantsPlayback: sessionPolicy.userWantsPlayback,
                                            pausedBySystem: sessionPolicy.pausedBySystem)
        let index = queueIndex
        let chainInFlight = skipCoordinator.isInFlight
        func logCut(_ disposition: String) {
            logPlayback(PlaybackLog.skipLoadCut(
                index: index, generation: attempts.queueGeneration, shape: cut.shape,
                chainInFlight: chainInFlight, awaitingPlay: awaitingPlay,
                recoveries: skipCoordinator.recoveriesSpent, disposition: disposition))
        }
        switch route {
        case .ignoreHeld:
            // The hold stays: no user Play, no load, nothing starts.
            logCut("ignoredHeld")
            noteLoadedTargetStale()
            return
        case .advance:
            logCut("advance")
            noteLoadedTargetStale()
            // Same path as an explicit Next: `oneSkip(.advance)` drops the cut song's break. The
            // intake is taken now, so a chain that is running sees the cut during its step.
            let intake = skipCoordinator.noteCutAsNext(from: index)
            Task { @MainActor [weak self] in await self?.startSkip(intake) }
            return
        case .reloadSameSong:
            break
        }
        noteLoadedTargetStale()
        let disposition = skipCoordinator.noteLoadCut(target: index)
        switch disposition {
        case .folded:
            logCut("folded")
            return
        case .recover:
            logCut("recover")
            boundaries.setSkipLoadInFlight(true)
            let generation = attempts.queueGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runSkipChain(first: .reload)
                // The recovery's attempt is created inside the chain. A replaced queue bumps
                // generation, and that newer load owns the flag.
                guard self.attempts.queueGeneration == generation else { return }
                if !self.isPlaying { self.boundaries.setSkipLoadInFlight(false) }
            }
        case .exhausted:
            guard !SkipLoadCutRoute.exhaustedIsAdvance(cut) else {
                // The song played, so it is playable: this cut is a Next, not a failure.
                logCut("exhaustedAdvance")
                let intake = skipCoordinator.noteCutAsNext(from: index)
                Task { @MainActor [weak self] in await self?.startSkip(intake) }
                return
            }
            logCut("exhausted")
            surfaceSkipFailure(.couldNotStart, reason: .exhausted)
        }
    }

    /// Build 9 P0: the entry changed or cleared before it played 2 s. That is a failed or
    /// replaced start, never a natural end: no break runs and the queue does not advance.
    /// When MusicKit is still playing (it re-identified the entry), nothing is shown.
    private func surfaceNoProgressEnd(stillPlaying: Bool) {
        guard !stillPlaying, let attempt = attempts.current else { return }
        applyStartFailure(.noProgressEnd, attempt: attempt)
    }

    /// Build 9 P0 (-Atlas): the one place a failed start changes state, via `StartFailurePolicy`.
    /// It never pauses the player, never advances `queueIndex`, never sends a boundary, and does
    /// nothing at all for a superseded attempt.
    private func applyStartFailure(_ failure: StartFailure, attempt: PlaybackAttemptID) {
        let effect = StartFailurePolicy.effect(failure, attempt: attempt, current: attempts.current)
        guard effect != .none else {
            return
        }
        applyDeferredInterruptions(selfStartGate.startFailed(attempt))
        if effect.cancelsConfirm { cancelPlaybackConfirmTimeout() }
        if let message = effect.message { lastError = message }
        isPlaying = false
        for event in effect.events { send(event) }
    }

    /// The current attempt reached `.playing` (watchdog or poll). Clears a reported timeout.
    private func confirmStart(_ attempt: PlaybackAttemptID) {
        guard attempts.isCurrent(attempt) else { return }
        // MusicKit is playing: a deferred .began was our own start's, so it is discarded. -Atlas
        #if DEBUG || AERODJ_P0_DIAG
        stampAirPlayGapMusicPlayingIfReady(attempt: attempt)
        #endif
        selfStartGate.startConfirmed(attempt)
        send(.playbackConfirmed)
        isPlaying = true
        cancelPlaybackConfirmTimeout()
        // #304 R2 (-Atlas): the foreground retry played; the failure it retried no longer applies.
        let retryConfirmed = foregroundRetry.confirmed(attempt)
        if confirmReportedAttempt == attempt {
            confirmReportedAttempt = nil
            lastError = nil
            send(.errorCleared)
        } else if retryConfirmed {
            lastError = nil
            send(.errorCleared)
        }
    }

    // MARK: #526 S2 (-Echo): DIAG-only musicPlaying stamp (Atlas reviews this hunk)

#if DEBUG || AERODJ_P0_DIAG
    /// Stamps MusicKit `.playing` as soon as the real status is visible, before and
    /// independently of `beginPoll`. Synchronous; at most once per start (first stamp
    /// wins). No playback, session or confirm change, and no async work. Bails when
    /// `attempt` is no longer current, so a pause and resume cannot stamp the resume.
    private func stampAirPlayGapMusicPlayingIfReady(attempt: PlaybackAttemptID) {
        switch AirPlayGapMusicPlayingSampler.step(
            isCurrent: attempts.isCurrent(attempt),
            playbackIsPlaying: player.state.playbackStatus == .playing
        ) {
        case .cancel:
            cancelAirPlayGapMusicPlayingStamp()
        case .wait:
            return
        case .stamp:
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.talkover { trace, t in
                _ = trace.airPlayGapHandoffMark(.musicPlaying, at: t)
            }
            #endif
            cancelAirPlayGapMusicPlayingStamp()
        }
    }

    /// Called after `startTrack(.started)` records `nextPlay`. Captures this start's
    /// attempt and, if MusicKit is not yet `.playing`, keeps reading the same status
    /// until it is, or for at most two seconds, so the gap path does not wait for
    /// the 1 s playback poll. The task is cancelled and replaced on the next start,
    /// and cancelled on pause or stop. Each sample bails if the attempt is no
    /// longer current. It never calls `confirmStart`, never touches the session,
    /// and is compiled out of Release.
    private func armAirPlayGapMusicPlayingStamp(for attempt: PlaybackAttemptID) {
        cancelAirPlayGapMusicPlayingStamp()
        stampAirPlayGapMusicPlayingIfReady(attempt: attempt)
        guard AirPlayGapMusicPlayingSampler.step(
            isCurrent: attempts.isCurrent(attempt),
            playbackIsPlaying: player.state.playbackStatus == .playing
        ) == .wait else { return }
        #if AERODJ_P0_DIAG
        airPlayGapMusicPlayingStampTask = Task { @MainActor [weak self] in
            let nanos: UInt64 = 50_000_000
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: nanos)
                guard let self, !Task.isCancelled else { return }
                switch AirPlayGapMusicPlayingSampler.step(
                    isCurrent: self.attempts.isCurrent(attempt),
                    playbackIsPlaying: self.player.state.playbackStatus == .playing
                ) {
                case .cancel:
                    self.cancelAirPlayGapMusicPlayingStamp()
                    return
                case .wait:
                    continue
                case .stamp:
                    self.stampAirPlayGapMusicPlayingIfReady(attempt: attempt)
                    return
                }
            }
        }
        #endif
    }

    private func cancelAirPlayGapMusicPlayingStamp() {
        airPlayGapMusicPlayingStampTask?.cancel()
        airPlayGapMusicPlayingStampTask = nil
    }
#endif

    private func beginAttempt(userChangedQueue: Bool) -> PlaybackAttemptID {
        if userChangedQueue { attempts.userChangedQueue() }
        cancelNextStartConfirm()
        let attempt = attempts.beginStart()
        foregroundRetry.attemptBegan(attempt)
        selfStartGate.startBegan(attempt)
        confirmReportedAttempt = nil
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        return attempt
    }

    // MARK: - Interruptions & route changes

    /// Phone call or route change. The policy decides; this only performs the directive.
    private func applySession(_ notice: AudioSessionNotice) async {
        let breakActive = isBreakActive
        let callActive = callActiveNow
        let gate = selfStartGate.decide(notice, at: ProcessInfo.processInfo.systemUptime,
                                        current: attempts.current, callActive: callActive,
                                        breakActive: breakActive)
        #if AERODJ_P0_DIAG
        P0EventTraceHost.shared.sessionNotice(notice, gate: gate)
        #endif
        switch gate {
        case .deferSelfStart:
            return
        case .ignorePairedEnd:
            return
        case .apply:
            break
        }
        await applySessionUngated(notice)
    }

    private var callActiveNow: Bool { callObserver.calls.contains { !$0.hasEnded } }

    /// Build 18 P0 (-Fry): at a natural end (before the break and song 2) and again in
    /// `startNextTrack`, Core's `SongEndHold` decides whether an interruption that began at the
    /// song's end may keep holding playback. A call or another app's audio keeps the hold, and a
    /// never-ended interruption is released only after MusicKit itself finished the queue (#149).
    private func releaseSongEndHoldIfAllowed(finished: Int) {
        let session = AVAudioSession.sharedInstance()
        guard sessionPolicy.naturalEndReached(
            interruptionBeganNearEnd: boundaries.interruptionBeganNearEnd,
            queueFinishedSinceInterruption: boundaries.queueFinishedSinceInterruption,
            otherAudioPlaying: session.isOtherAudioPlaying,
            secondaryHint: session.secondaryAudioShouldBeSilencedHint,
            callActive: callActiveNow) else { return }
        logPlayback(PlaybackLog.songEndHoldReleased(index: finished))
    }

    /// Deferred interruptions that the start's failure, its 8 s report or a call now applies,
    /// in arrival order. Orion P1 (-Atlas): no unstructured replay. Every notice updates the
    /// policy and performs its suspend here, synchronously, while the origin attempt is still
    /// current. Only a resume awaits, and its ticket re-checks the attempt, calls and the policy
    /// when it runs, so attempt A's notices can never pause or resume attempt B.
    private func applyDeferredInterruptions(_ notices: [AudioSessionNotice]) {
        guard !notices.isEmpty else { return }
        let replay = DeferredInterruptionReplay.run(notices, origin: attempts.current,
                                                    policy: &sessionPolicy, breakIsActive: isBreakActive)
        for step in replay.steps { performSessionStep(step.notice, step.directive) }
        guard let ticket = replay.resume else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard ticket.mayResume(current: self.attempts.current, callActive: self.callActiveNow,
                                   policy: self.sessionPolicy) else {
                return
            }
            // No await between the check above and the new attempt inside resumeIfAllowed.
            await self.resumeIfAllowed()
        }
    }

    /// A call started or changed while a `.began` is deferred: apply it now.
    private func callsChanged() {
        guard selfStartGate.hasDeferred, callActiveNow else { return }
        applyDeferredInterruptions(selfStartGate.flush())
    }

    private func applySessionUngated(_ notice: AudioSessionNotice) async {
        let directive = sessionPolicy.handle(notice, breakIsActive: isBreakActive)
        switch notice {
        case .interruptionBegan:
            // The in-flight load may finish; its follow-up and any reload must not clear this hold.
            skipCoordinator.invalidate(.interruptionBegan)
            boundaries.setSkipLoadInFlight(false)
        case let .interruptionEnded(shouldResume):
            // If a chain is still in flight, it resumes once when it exits. The permission is not dropped.
            skipCoordinator.noteInterruptionEnded(shouldResume: shouldResume,
                                                 mayAutoResume: sessionPolicy.mayAutoResume)
        case .routeChanged(.oldDeviceUnavailable):
            skipCoordinator.invalidate(.routeRemoved)
            boundaries.setSkipLoadInFlight(false)
        case .routeChanged(.other):
            break
        }
        performSessionStep(notice, directive)
        if directive == .resumeIfPermitted, !skipCoordinator.isInFlight {
            await resumeIfAllowed()
        }
    }

    /// The synchronous part of one notice: logging, boundary bookkeeping and any suspend.
    /// `.resumeIfPermitted` is left to the caller (live path awaits it; replay uses a ticket).
    private func performSessionStep(_ notice: AudioSessionNotice, _ directive: AudioSessionDirective) {
        let breakActive = isBreakActive
        let stopReason: InterludeStopReason?
        switch notice {
        case .interruptionBegan:
            logPlayback(PlaybackLog.interruptionBegan())
            boundaries.pausedByApp(.systemInterruption)
            stopReason = .interruption
        case let .interruptionEnded(shouldResume):
            logPlayback(PlaybackLog.interruptionEnded(shouldResume: shouldResume, breakActive: breakActive))
            stopReason = nil
        case .routeChanged(.oldDeviceUnavailable):
            logPlayback(PlaybackLog.routeRemoved())
            boundaries.pausedByApp(.routeLoss)
            stopReason = .routeRemoved
        case .routeChanged(.other):
            stopReason = nil
        }
        guard directive == .suspendPlayback else { return }
        pausePlayerForBreak()
        switch notice {
        case .interruptionBegan:
            send(.interruptionPaused)
        case .routeChanged(.oldDeviceUnavailable):
            send(.routePaused)
        case .interruptionEnded, .routeChanged(.other):
            send(.userPaused)
        }
        onBreakMustStop?(stopReason)
    }

    /// Applies the state-machine and playback events for a break that just ended.
    /// The caller starts music only when `decision.resumeMusic` is true. `deactivate` false: a
    /// media services reset already released this break (#195), so no late `setActive(false)`.
    func completeNarration(_ decision: NarrationResumeDecision, deactivate: Bool = true) {
        if deactivate { releaseSessionAfterBreak() }
        foregroundRetry.breakEnded(resumesMusic: decision.resumeMusic)
        if let event = decision.audioEvent {
            stateMachine.apply(event)
        }
        switch decision.playbackEvent {
        case .finished:
            send(.djFinished)
        case .cancelled:
            send(.djCancelled)
        case .failed:
            send(.djFailed(message: "The DJ line could not play."))
        }
    }

    private var isBreakActive: Bool {
        stateMachine.state == .transition || stateMachine.state == .voice
    }

    /// Detect whether the user has an active Apple Music subscription.
    private func refreshSubscription() async {
        let subscription = try? await MusicSubscription.current
        if let canPlayCatalog = subscription?.canPlayCatalogContent, !canPlayCatalog {
            authState = .notSubscribed
        }
    }

    // MARK: - Audio session

    /// Configure playback category + background audio so music keeps playing
    /// when the app is backgrounded or the screen locks. Also registers
    /// interruption + route-change handlers.
    private func configureAudioSession() {
        if !audioSessionConfigured {
            // Category only. Setting it does not stop other audio; activation waits for playback.
            do {
                let options: AVAudioSession.CategoryOptions = AppAudioSessionConfig.mixesWithOthers ? [.mixWithOthers] : []
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: options)
                audioSessionConfigured = true
            } catch {
                // Non-fatal: retried on the next call.
                logPlaybackError("setCategory", error)
            }
        }
        // Observers are registered once, whether or not the category was set.
        guard sessionRegistration.registerIfNeeded() else { return }
        installSessionMonitor()
        installRemoteCommands()
        callRelay.onChange = { [weak self] in self?.callsChanged() }
        callObserver.setDelegate(callRelay, queue: nil)
    }

    /// Plays the song already in the player, or loads the selected index when that is not what is loaded.
    /// A selected song with nothing playable fails closed and never calls `play()` on the previous one.
    private enum ResumePlayback {
        case played
        case refused
        case failedClosed
    }

    /// The `LoadedTargetPolicy` decision for the selected song, on the service's own state.
    private func resumeTargetDecision() -> ResumeTargetDecision {
        let playable = queue.indices.contains(queueIndex) && queue[queueIndex].song != nil
        return LoadedTargetPolicy.decide(
            loaded: loadedTarget,
            selectedIndex: queueIndex,
            generation: attempts.queueGeneration,
            selectedIsPlayable: playable
        )
    }

    private func playResume(attempt: PlaybackAttemptID, userInitiated: Bool) async throws -> ResumePlayback {
        let decision = resumeTargetDecision()
        logPlayback(PlaybackLog.resumeDecision(decision.logToken, index: queueIndex))
        switch decision {
        case .failClosed:
            reportResumeTargetFailure(attempt)
            return .failedClosed
        case .reloadSelected:
            try await startTrack(at: queueIndex, autoplay: true, userInitiated: userInitiated, attempt: attempt)
            return isPlaying ? .played : .refused
        case .playLoaded:
            return try await playIfStillAllowed(attempt: attempt) ? .played : .refused
        }
    }

    /// The selected song cannot be played, and the player may still hold the previous one.
    private func reportResumeTargetFailure(_ attempt: PlaybackAttemptID) {
        cancelPlaybackConfirmTimeout()
        #if DEBUG || AERODJ_P0_DIAG
        cancelAirPlayGapMusicPlayingStamp()
        #endif
        player.pause()
        isPlaying = false
        let failure: SkipTerminalFailure = (queue.indices.contains(queueIndex) && queue[queueIndex].song == nil)
            ? .songUnavailable : .couldNotStart
        let effect = SkipFailureSurface.effect(failure, attempt: attempt, current: attempts.current)
        let message = effect.message ?? PlaybackFailureCopy.fallback
        lastError = message
        send(.errorRaised(PlaybackError(kind: .resumeFailed, message: message, isRecoverable: true)))
        send(.userPaused)
    }

    private func noteLoadedTarget(_ index: Int) {
        loadedTarget = LoadedPlayerTarget(index: index, generation: attempts.queueGeneration)
    }

    private func noteLoadedTargetStale() {
        loadedTarget = nil
    }

    /// `prepareToPlay()`, then `play()` (MusicKit activates the session). After `play()` returns, a hold that
    /// landed during the await pauses again and does not count as a resume.
    /// #143 (-Atlas): `attempt` is the start that called this. Core's `AttemptPlaySequence` checks it
    /// still owns the shared player after `prepareToPlay()` (before `play()`) and after `play()`
    /// (before any pause or `isPlaying` change). A newer attempt's queue is never played, paused or
    /// marked by an older one: the stale attempt throws `MusicKitError.superseded`.
    private func playIfStillAllowed(attempt: PlaybackAttemptID) async throws -> Bool {
        // #525 (-Atlas), Fry's launch-probe conditions: once per launch, switch on only, never
        // `setActive`, and synchronous on the main actor here, before `prepareToPlay()` and our first
        // `play()`, so it cannot race MusicKit's start. Writes a DIAG row of raw port types. Killed or
        // already probed this launch: touches nothing.
        DJRouteSession.probeBeforeSong()
        try activateAudioSessionForPlayback()
        let outcome = try await AttemptPlaySequence.run(
            attempt: attempt,
            current: { attempts.current },
            prepare: {
                do {
                    try await player.prepareToPlay()
                } catch {
                    logPlaybackError("prepareToPlay", error)
                    throw error
                }
            },
            willPlay: { selfStartGate.playCalled(attempt, at: ProcessInfo.processInfo.systemUptime) },
            play: {
                do {
                    try await player.play()
                } catch {
                    // #444: this attempt's `play()` is no longer awaiting, so a later cut is a Next.
                    selfStartGate.playThrew(attempt)
                    logPlaybackError("player.play", error)
                    throw error
                }
            },
            didPlay: { selfStartGate.playReturned(attempt, at: ProcessInfo.processInfo.systemUptime) },
            gates: { (sessionPolicy.mayAutoResume, sessionPolicy.userWantsPlayback) },
            pause: { player.pause() })
        switch outcome {
        case .superseded:
            throw MusicKitError.superseded
        case .pausedBecauseHeld:
            isPlaying = false
            return false
        case .playing:
            isPlaying = true
            return true
        }
    }

    /// Activates the session right before playback starts, so launching the app does not stop
    /// the user's other audio. Runs on every play, because the system can deactivate the session.
    private func activateAudioSessionForPlayback() throws {
        guard AudioSessionActivation.shouldActivate(during: .playback) else {
            // Build 10 P0: ApplicationMusicPlayer activates the session; ours stays inactive.
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            logPlaybackError("setActive", error)
            throw error
        }
    }

    /// The DJ clip's `AVAudioPlayer.play()` activated the app session. Release it before music
    /// resumes or the next song loads, so it never competes with `ApplicationMusicPlayer`.
    private func releaseSessionAfterBreak() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            logPlaybackError("setActiveFalse", error)
        }
    }

    /// Notifications are yielded in arrival order into one stream, and a single main-actor loop
    /// handles them, so a rapid began/ended or route-removal sequence runs in the order it happened.
    private func installSessionMonitor() {
        let monitor = AudioSessionMonitor()
        sessionMonitor = monitor
        let events = monitor.events
        Task { @MainActor [weak self] in
            for await notice in events {
                if Task.isCancelled { break }
                await self?.applySession(notice)
            }
        }
    }

    /// The song that was loaded paused has now started. Reported once.
    private func reportDeferredSongStart() {
        guard let index = deferredStart.take(), queue.indices.contains(index) else { return }
        noteSongStarted(index: index, duration: queue[index].song?.duration)
    }

    func logBreakSkipped(after track: Int, reason: DJBreakSkipReason) {
        logPlayback(PlaybackLog.breakSkipped(after: track, reason: reason))
    }

    private func armDeferredStart(_ index: Int) {
        deferredStart.arm(index)
        logPlayback(PlaybackLog.songDeferred(index: index))
    }

    /// `gate` is a fixed call-site name. Logs the attempt count and the NSError domain and code
    /// only: no type name, localizedDescription, debugDescription, userInfo or underlying chain.
    private func logPlaybackError(_ gate: StaticString, _ error: Error) {
        let code = PlaybackErrorCode(error)
        let attempt = attempts.current?.number ?? 0
        log.error("\(String(describing: gate), privacy: .public) failed attempt=\(attempt, privacy: .public) domain=\(code.domain, privacy: .public) code=\(code.code, privacy: .public)")
    }

    /// The banner for a start that threw (#133). Core's `PlaybackFailureCopy.bannerMessage` picks
    /// it: carried copy, the superseded copy, or the fixed fallback, never the error's own text.
    static func playbackFailureMessage(_ error: Error, attempt: PlaybackAttemptID) -> String {
        PlaybackFailureCopy.bannerMessage(for: ThrownPlaybackFailure(error))
    }

    /// Route lock-screen / Control Center play through `resume()` (userPlay + playIfStillAllowed)
    /// and pause through `pause()`, so remote commands cannot bypass the hold gate. Scrubbing
    /// goes through `seek(to:trackID:)` for the same reason.
    private func installRemoteCommands() {
        guard !remoteCommandsInstalled else { return }
        // #539 follow-up (-Fry; Atlas's OK needed): on iOS 27 the OnAirly NowPlaying session owns
        // these commands with the same gates. Apple: don't mix it with MPRemoteCommandCenter.
        guard OnAirlyNowPlayingPolicy.installsMediaPlayerRemoteCommands(usesSession: OnAirlyNowPlaying.usesSession) else { return }
        remoteCommandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in
                // Explicit user intent: clears system holds the same way in-app Play does.
                _ = try? await self.resume()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in
                self.pause()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in
                if self.isPlaying || self.snapshot.transport == .playing
                    || self.snapshot.transport == .preparing {
                    self.pause()
                } else {
                    _ = try? await self.resume()
                }
            }
            return .success
        }
        // P0 lock-screen skip (-Echo; MusicKitService handed off by Orion for this PR): Next runs
        // the in-app `skip()`. The app's MusicKit queue holds one song, so a Next the system
        // handles itself only ends playback; the poll's remote-skip check covers that case.
        // Previous has no app path and stays disabled.
        center.previousTrackCommand.isEnabled = false
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            guard Thread.isMainThread else {
                // Off-main delivery (not expected): the queue cannot be read here, so the
                // decision is made after the hop. The command reports success either way.
                Task { @MainActor in
                    self.logPlayback(PlaybackLog.remoteNextCommand(index: self.queueIndex))
                    guard RemoteNextCommand.decide(queueIndex: self.queueIndex,
                                                   queueCount: self.queue.count) == .skip else { return }
                    _ = try? await self.skip()
                }
                return .success
            }
            return MainActor.assumeIsolated {
                // #444 diagnostic: does the system ever call this target with ApplicationMusicPlayer?
                self.logPlayback(PlaybackLog.remoteNextCommand(index: self.queueIndex))
                switch RemoteNextCommand.decide(queueIndex: self.queueIndex, queueCount: self.queue.count) {
                case .skip:
                    Task { @MainActor in _ = try? await self.skip() }
                    return .success
                case .noNextSong:
                    return .noActionableNowPlayingItem
                }
            }
        }
        updateRemoteNextEnabled()
        // Seek follow-up (-Atlas; flagged for Claude): a lock-screen / Control Center scrub goes
        // through the in-app `seek(to:trackID:)`, so it has the same gates (blocked during a DJ
        // break or a load, clamped, detector re-baselined, DJ session told). On the main thread
        // the track is pinned when the command arrives, and a blocked seek reports failure.
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let position = event.positionTime
            guard Thread.isMainThread else {
                // Off-main delivery (not expected): the track cannot be read here, so this
                // seek is untargeted. Every other gate still applies after the hop.
                Task { @MainActor in _ = self.seek(to: position) }
                return .success
            }
            return MainActor.assumeIsolated {
                self.seek(to: position, trackID: self.snapshot.nowPlaying?.id) ? .success : .commandFailed
            }
        }
    }

    /// #109's confirm for one attempt, fully through `PlaybackConfirmWatchdog` /
    /// `PlaybackConfirmPolicy` (pure, tested in AeroDJCore). It never pauses the player: the 8 s
    /// deadline and `.interrupted` only report, and a late `.playing` confirms the same attempt.
    /// A newer attempt (tap, resume, skip) supersedes it, and it then touches nothing.
    private func armPlaybackConfirmTimeout(for attempt: PlaybackAttemptID) {
        cancelPlaybackConfirmTimeout()
        playbackConfirmTask = Task { @MainActor [weak self] in
            var watchdog = PlaybackConfirmWatchdog(attempt: attempt)
            while !watchdog.isFinished {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                let status = MusicKitService.confirmStatus(self.player.state.playbackStatus)
                switch watchdog.observe(status: status,
                                        transportIsPreparing: self.snapshot.transport == .preparing,
                                        currentAttempt: self.attempts.current) {
                case .confirmed:
                    self.confirmStart(attempt)
                    return
                case .stopWaiting, .superseded:
                    return
                case .reportTimeoutKeepPlayer:
                    self.reportConfirmProblem(.confirmDeadline(last: status), attempt: attempt)
                case .failInterrupted:
                    self.reportConfirmProblem(.confirmInterrupted, attempt: attempt)
                case .keepWaiting:
                    continue
                }
            }
        }
    }

    private static func confirmStatus(_ status: MusicKit.MusicPlayer.PlaybackStatus) -> ConfirmStatus {
        switch status {
        case .playing: .playing
        case .paused: .paused
        case .stopped: .stopped
        case .interrupted: .interrupted
        case .seekingForward, .seekingBackward: .seeking
        @unknown default: .paused
        }
    }

    /// #727 (-Fry): only a new attempt or a user pause ends the next-song watch. Not part of
    /// `cancelPlaybackConfirmTimeout`, which `applyStartFailure` also calls.
    private func cancelNextStartConfirm() {
        nextStartConfirmTask?.cancel()
        nextStartConfirmTask = nil
    }

    private func cancelPlaybackConfirmTimeout() {
        playbackConfirmTask?.cancel()
        playbackConfirmTask = nil
    }

    private func confirmPlaybackAfterStart(_ attempt: PlaybackAttemptID) async {
        if player.state.playbackStatus == .playing {
            confirmStart(attempt)
            return
        }
        // Timeout task already armed by the caller; nothing more to do here.
    }

    /// The confirm deadline passed, or MusicKit said `.interrupted`. Report only: no
    /// `player.pause()` (Fry: a stream buffering past 8 s on cellular must not be killed), no
    /// boundary, no advance. Transport stays `.preparing`, so the UI never claims `.playing`.
    private func reportConfirmProblem(_ failure: StartFailure, attempt: PlaybackAttemptID) {
        guard attempts.isCurrent(attempt) else { return }
        applyDeferredInterruptions(selfStartGate.startFailed(attempt))
        confirmReportedAttempt = attempt
        applyStartFailure(failure, attempt: attempt)
    }

    private func logPlayback(_ line: String) {
        log.notice("\(line, privacy: .public)")
    }

    private func noteSongStarted(index: Int, duration: TimeInterval?) {
        log.notice("song started index=\(index, privacy: .public) durationSeconds=\(duration ?? -1, privacy: .public)")
        // Song scrubbing: the song is on air as music. A catalog song in a one-song
        // ApplicationMusicPlayer queue is seekable; MusicKit has no per-item flag to read.
        send(.songStarted(duration: duration, seekable: true))
        onSongStarted?(index, duration)
    }
}

/// Owns the audio-session observers off the main actor.
///
/// `MusicKitService` is `@MainActor`, and its deinit is nonisolated, so it cannot remove
/// main-actor tokens without a data race. This object is not actor-isolated: its own deinit
/// removes the observers and finishes the stream, which ends the consumer loop.
private final class AudioSessionMonitor: NSObject {
    private let log = Logger(subsystem: "com.aerodj.app", category: "playback")
    private let eventsStream = FinishingStream<AudioSessionNotice>()
    var events: AsyncStream<AudioSessionNotice> { eventsStream.stream }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // `eventsStream` deinit finishes the stream after this body returns.
    }

    @objc
    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw),
              type == .began || type == .ended else { return }
        let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        if type == .began {
            // Build 18 P0 (Atlas): the reason key as an enum token only.
            let reason = AudioInterruptionReason(rawReason: note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
            log.notice("\(PlaybackLog.interruptionBegan(reason: reason), privacy: .public)")
        }
        eventsStream.yield(.interruption(began: type == .began, shouldResume: shouldResume))
    }

    @objc
    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        eventsStream.yield(.routeChange(deviceRemoved: reason == .oldDeviceUnavailable))
    }
}


/// App-scoped bridge from UI `TrackInfo` rows back to MusicKit `Track`s. Owned by
/// `MusicKitService` so `MusicSearch.live` may be rebuilt on every body without wiping hits.
@MainActor
final class SearchResultCache {
    private var byID: [String: Track] = [:]
    private var ordered: [Track] = []

    func store(_ list: [Track]) {
        ordered = list
        byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Prefer the ordered slice captured at search time when the UI still shows that search;
    /// otherwise look up by id. Never returns an empty list — throws a play error.
    func resolve(results: [TrackInfo], startIndex: Int) throws -> [Track] {
        switch PlayTapResolver.resolveIDs(
            allResultIDs: results.map(\.id),
            startIndex: startIndex,
            orderedIDs: ordered.map(\.id),
            available: Set(byID.keys)
        ) {
        case .failure(.startIndexOutOfRange):
            throw MusicKitError.playbackFailed(
                message: PlaybackFailureCopy.message(for: .resultsExpired))
        case .failure(.tracksUnavailable):
            throw MusicKitError.playbackFailed(
                message: PlaybackFailureCopy.message(for: .resultsExpired))
        case .success(let ids):
            if ordered.map(\.id) == results.map(\.id), results.indices.contains(startIndex) {
                return Array(ordered[startIndex...])
            }
            let tracks = ids.compactMap { byID[$0] }
            guard !tracks.isEmpty else {
                throw MusicKitError.playbackFailed(
                    message: PlaybackFailureCopy.message(for: .resultsExpired))
            }
            return tracks
        }
    }
}

enum MusicKitError: LocalizedError {
    case notAuthorized
    case playbackFailed(message: String)
    /// A newer tap, resume or skip replaced this start. Not an error to show.
    case superseded

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            "Apple Music authorization required."
        case let .playbackFailed(message):
            message
        case .superseded:
            PlaybackFailureCopy.message(for: .superseded)
        }
    }
}

/// App-facing track model. Domain types live in AeroDJCore; this bridges MusicKit.
struct Track: Identifiable, Hashable {
    let id: String
    let title: String
    let artistName: String
    let artworkURL: URL?
    let duration: TimeInterval?
    let song: Song?
    /// Catalog, library or unknown (Sentinel). Only `.catalog` may be named by an off-device
    /// voice; `.unknown` is treated as personal. No default: every builder decides.
    let origin: TrackOrigin

    init(song: Song, origin: TrackOrigin) {
        self.id = song.id.rawValue
        self.title = song.title
        self.artistName = song.artistName
        self.artworkURL = song.artwork?.url(width: 300, height: 300)
        self.duration = song.duration
        self.song = song
        self.origin = origin
    }
}

extension Track {
    /// The UI-facing view of a track. The UI never sees `Song`.
    var info: TrackInfo {
        TrackInfo(id: id, title: title, artistName: artistName, artworkURL: artworkURL)
    }
}

/// Forwards CallKit call changes (read-only) to `MusicKitService` on the main actor. -Atlas
final class CallChangeRelay: NSObject, CXCallObserverDelegate {
    var onChange: (@MainActor @Sendable () -> Void)?

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let handler = onChange
        Task { @MainActor in handler?() }
    }
}
