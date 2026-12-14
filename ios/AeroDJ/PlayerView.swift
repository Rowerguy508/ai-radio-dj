import SwiftUI
import AeroDJCore

/// Player shell. MusicKit playback is managed by the framework; this view
/// reflects state and forwards user actions. No protected-stream mixing.
///
/// The UI is `PlayingScreen` (Listen on the closed Duo, the two-zone Studio when open). It
/// binds to the app-scoped session's `snapshot`, `studio` (tuner, Connections, DJ state)
/// and real actions. The session speech-stop hook is armed in `AppDependencies`, not here.
/// Playback callbacks are bound once on the split root (`PlaybackSessionBinder`), not on
/// this pane, so a fold or rotation cannot run them again.
struct PlayerView: View {
    let station: Station
    /// The app-scoped `MusicKitService.shared`. Observed, not owned and not wrapped in `StateObject`.
    @ObservedObject private var music: MusicKitService
    @ObservedObject private var interlude: InterludePlaybackAdapter
    let djSession: DJBreakSession
    let studio: StudioPresentationModel
    let isTestStation: Bool
    /// Stations the Duo dial can open, and the list's open action.
    var stationStops: [DuoStationSwitch.Stop] = []
    var onOpenStation: ((String) async -> Void)? = nil

    /// `music` and `interlude` are the app-scoped players from `AppDependencies`. Never new ones.
    init(station: Station, music: MusicKitService, interlude: InterludePlaybackAdapter,
         djSession: DJBreakSession, studio: StudioPresentationModel, isTestStation: Bool,
         stationStops: [DuoStationSwitch.Stop] = [],
         onOpenStation: ((String) async -> Void)? = nil) {
        precondition(music === MusicKitService.shared, "MusicKitService.shared is the only player")
        self.station = station
        self.music = music
        self.djSession = djSession
        self.studio = studio
        self.isTestStation = isTestStation
        self.interlude = interlude
        self.stationStops = stationStops
        self.onOpenStation = onOpenStation
    }

    var body: some View {
        PlayingScreen(station: stationRef,
                      access: access,
                      snapshot: music.snapshot,
                      actions: .live(music),
                      search: .live(music, station: stationRef, djSession: djSession, briefing: djSession.briefingProvider(studio: studio)),
                      studio: studio,
                      isTestStation: isTestStation,
                      timeSource: .live,
                      stationStops: stationStops,
                      onOpenStation: onOpenStation)
        #if AERODJ_P0_DIAG
        .safeAreaInset(edge: .bottom) { P0EventTracePanel().frame(height: 450).padding(.horizontal, 8) }
        #endif
        .navigationTitle(station.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .modifier(SongRatingToastHost()) // Station ratings' Undo toast; nothing without a controller (-Nova)
        // #401 (-Fry): while a weather or local-news line plays, its provider's mark and link.
        .overlay(alignment: .topTrailing) {
            if let mark = interlude.attributionMark {
                FactAttributionBadge(mark: mark).padding(.top, 8).padding(.trailing, 12)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: interlude.attributionMark)
        // Fry #110: Tune Save/Discard waits on real transport. Callbacks + auth refresh stay
        // on PlaybackSessionBinder (once-only); do not authorize() here.
        .task { await reportPlaybackActivity(music.snapshot) }
        .onChange(of: music.snapshot) { _, snap in
            Task { await reportPlaybackActivity(snap) }
        }
    }

    /// Real transport only (not a UI playing flag). `.stopped` → idle apply; playing,
    /// paused mid-song (incl. system hold), and unknown future cases (e.g. `.preparing`
    /// from Atlas #109) → holding so Save stays pending. See `StationPlaybackActivity.init(transport:)`.
    private func reportPlaybackActivity(_ snap: PlaybackSnapshot) async {
        await studio.station.setPlaybackActivity(StationPlaybackActivity(transport: snap.transport))
    }

    private var stationRef: StationRef { StationRef(id: station.id.uuidString, name: station.name) }

    private var access: PlaybackAccess {
        switch music.authState {
        case .unknown: .checking
        case .notDetermined: .needsAuthorization
        case .authorized: .authorized
        case .denied: .denied
        case .notSubscribed: .subscriptionRequired
        }
    }
}

/// Arms the one shared player once per process. A later layout change does not re-enter,
/// so it cannot search or play again. It never requests Apple Music permission — that
/// follows a tap on Allow or an explicit station open, never launch/restore. It does refresh
/// the non-prompting `MusicAuthorization.currentStatus` so a previously granted user still
/// reaches `configureAudioSession` / `startObserving`, and `.notDetermined` shows Allow.
@MainActor
enum PlaybackSessionBinder {
    private static var didBind = false

    static func bind(_ dependencies: AppDependencies) async {
        guard !didBind else { return }
        didBind = true
        let music = dependencies.playback
        precondition(music === MusicKitService.shared, "MusicKitService.shared is the only player")
        let interlude = dependencies.interlude
        let djSession = dependencies.djSession
        let talkover = dependencies.talkover
        let stationQueue = dependencies.stationQueue
        music.onBoundary = { @MainActor [interlude, music, djSession, talkover, stationQueue] boundary, finishedIndex in
            #if AERODJ_P0_DIAG
            P0EventTraceHost.shared.onBoundary(boundary, finishedIndex: finishedIndex)
            #endif
            guard case .naturalEnd = boundary else { return }
            let airing = StationIntroAirGate.mustTakeIntro(airStationIntroIsSet: stationQueue?.airStationIntro != nil)
            let alreadySpoken = talkover.claimsBoundary(finishedIndex) || interlude.isSpeaking
            let airIntro = StationIntroAirGate.airsIntro(airStationIntroIsSet: airing, boundaryAlreadySpoken: alreadySpoken)
            // DJ talk-over (-Fry, flagged; docs/dj-talkover.md): the talk-over already took this
            // boundary's break (and handed out a gap fallback synchronously). It returns at the
            // plan's play cue; the next song starts exactly as below.
            if talkover.claimsBoundary(finishedIndex) {
                Task { @MainActor in
                    if airing { _ = await stationQueue?.stationIntroAtBoundary() }
                    if !airIntro { djSession.dropStagedStationIntro() }
                    await talkover.boundary(finishedIndex)
                    await music.startNextTrack(after: finishedIndex)
                }
                return
            }
            // Hand the break out before this closure awaits anything. The window was the
            // `Task` below awaiting `naturalBoundary` while `PendingPlayStop` was still idle:
            // an unplug or interruption in that await was ignored, then `handOut` plus `play`
            // could start the break on the speaker. A second `handOut` would clear the held stop.
            interlude.handOut(afterTrack: finishedIndex)
            // A break is only ever played at a natural end. Anything late, missing or failed is
            // skipped, and the next song is not delayed.
            Task { @MainActor in
                /// The handed-out break never started. Report `.failed` so DJ state leaves `.ready`,
                /// and leave the boundary transition so music can continue.
                @MainActor func reportUnplayed(_ reason: HandedOutBreakSkip) {
                    let report = HandedOutBreakReport.skipped(
                        reason, afterTrack: finishedIndex, mayAutoResume: music.mayAutoResume)
                    if case .playbackFailed(let k) = report.event {
                        djSession.playbackFailed(afterTrack: k)
                    }
                    music.logBreakSkipped(after: finishedIndex, reason: PlaybackLog.handedOutReason(reason))
                    if report.resume.audioEvent != nil {
                        music.skipInterlude()
                    }
                }
                // The break (or its skip) comes first; the next song is loaded only after it.
                if airing { _ = await stationQueue?.stationIntroAtBoundary() }
                if !airIntro { djSession.dropStagedStationIntro() }
                if interlude.isSpeaking {
                    #if AERODJ_P0_DIAG
                    P0EventTraceHost.shared.naturalBoundary(.interludeSpeaking, afterTrack: finishedIndex)
                    #endif
                    interlude.abandonHandOut()
                    music.skipInterlude()
                } else if let prepared = await djSession.naturalBoundary(afterTrack: finishedIndex, airStationIntro: airIntro) {
                    #if AERODJ_P0_DIAG
                    P0EventTraceHost.shared.naturalBoundary(.breakPrepared, afterTrack: finishedIndex)
                    #endif
                    switch BreakHandoffPolicy.decide(
                        prepared: prepared,
                        unplayableNextTrackID: music.unplayableNextTrackID(after: finishedIndex)
                    ) {
                    case let .play(breakToPlay):
                        let line = breakToPlay.cues.map(\.text).joined(separator: " ")
                        let clips = breakToPlay.clips.map(\.audio.data)
                        // Empty line or no clips: the break was handed out and will not play.
                        guard !line.isEmpty, !clips.isEmpty else {
                            interlude.abandonHandOut()
                            reportUnplayed(.emptyLine)
                            break
                        }
                        interlude.stageAttributionMarks(FactAttributionMark.marks(for: breakToPlay), afterTrack: finishedIndex)
                        await interlude.play(clips: clips, line: line, afterTrack: finishedIndex,
                                            resumeLines: BreakResumeLine.lines(for: breakToPlay),
                                            ratingLines: StationRatingBreakLine.lines(for: breakToPlay),
                                            cueIDs: breakToPlay.clips.map(\.cueID))
                    case .continueMusic:
                        // Close the early hand-out. A later stop must see idle, not a break
                        // that will never play.
                        interlude.abandonHandOut()
                        reportUnplayed(.emptyLine)
                    }
                } else {
                    #if AERODJ_P0_DIAG
                    let skip = djSession.lastNoBreak
                    P0EventTraceHost.shared.naturalBoundary(.noBreak(skip?.reason, cadencePlanned: skip?.cadencePlanned ?? false),
                                                            afterTrack: finishedIndex)
                    #endif
                    // No prepared break. Same close-out: the hand-out is over.
                    interlude.abandonHandOut()
                    // #304: a no-duration song's skip was logged once at song start.
                    if let reason = PlaybackLog.boundarySkipToLog(djSession.lastNoBreak) {
                        music.logBreakSkipped(after: finishedIndex, reason: reason)
                    }
                    music.skipInterlude()
                }
                await music.startNextTrack(after: finishedIndex)
            }
        }
        // A song really started: the DJ session plans its break with the catalog duration.
        // Without a usable duration nothing is planned, so the DJ stays quiet rather than guessing,
        // and logs the skip so the silent boundary is visible in release logs (#304 R3).
        music.onSongStarted = { [djSession, talkover, weak music] index, duration in
            talkover.songStarted(index: index, duration: duration)
            if let skip = PlaybackLog.songStartSkipReason(duration: duration) {
                music?.logBreakSkipped(after: index, reason: skip)
                Task { await djSession.songStartedWithoutDuration(index: index) }
                return
            }
            guard let duration else { return }
            Task { await djSession.songStarted(index: index, remaining: .seconds(duration)) }
        }
        music.onBreakMustStop = { [interlude] reason in
            if let reason {
                interlude.stopCurrentInterlude(reason: reason)
            } else {
                interlude.stop()
            }
        }
        // A skip cuts the skipped song's break, so a prepared break for it is never played.
        music.onSongSkipped = { [djSession, talkover] index in
            talkover.songSkipped(index: index)
            Task { await djSession.songCut(afterTrack: index) }
        }
        // Shuffle reordered the tail. Replan the prepared break for the new next song.
        // This does not cut the song that is playing.
        music.onQueueReordered = { [djSession] tracks in
            await djSession.queueReordered(tracks)
        }
        // The tail was already playing when Shuffle or a replace ran. Drop the unheard
        // break and replan from the song that is actually on. Not a skip (`songCut`).
        music.onTailRecovered = { [djSession] finished, playedIndex, tracks, duration in
            let remaining: Duration = duration.map { .seconds($0) } ?? .seconds(180)
            await djSession.recoverPlayedTail(finished: finished, playedIndex: playedIndex,
                                              tracks: tracks, remaining: remaining)
        }
        // #304 R1 (-Atlas): what is armed for song k's boundary. While nothing is, the player may also
        // hold the next station song in the background, so a suspended app still advances (Core
        // `BackgroundQueueTail`). Read-only checks: asked on background polls and while a song is queued.
        let dj = dependencies.dj
        music.boundaryWorkArmed = { @MainActor [dj, interlude, talkover, stationQueue] k in
            BackgroundQueueTail.boundaryWorkArmed(afterTrack: k, dj: dj.state,
                                                  interludeSpeaking: interlude.isSpeaking,
                                                  talkoverOwnsBoundary: talkover.ownsBoundary(k),
                                                  stationWorkPending: stationQueue?.boundaryWorkPending ?? false)
        }
        // A break that starts preparing or becomes ready arms its boundary: trim the queued next
        // song now (event-driven), not on the next poll. The poll's trim stays as the backstop.
        Task { @MainActor [dj, music] in
            for await state in dj.updates() {
                switch state {
                case let .preparing(k, _), let .ready(k, _, _): music.boundaryWorkWasArmed(afterTrack: k)
                case .idle, .speaking, .unavailable: break
                }
            }
        }
        // The app was suspended through song k's end and MusicKit played the queued next song: a
        // break armed for k is dropped (that boundary is gone), never played over the next song.
        music.onQueueTailAdopted = { @MainActor [djSession] finishedIndex, workWasArmed in
            guard workWasArmed else { return }
            Task { await djSession.songCut(afterTrack: finishedIndex) }
        }
        // Only real audio events reach the DJ session; nothing is synthesized from the plan.
        interlude.onPlayback = { [djSession] event in
            switch event {
            case .started(let k): djSession.playbackStarted(afterTrack: k)
            case .finished(let k): djSession.playbackFinished(afterTrack: k)
            // A revoke stops On Air without a voice failure; lines it cut are not counted as aired.
            case .revoked(let k): djSession.playbackRevoked(afterTrack: k)
            // #332 P1: only a line that played to its end counts toward the repeat limit.
            case .lineFinished(let k, let cueID): djSession.lineFinished(afterTrack: k, cueID: cueID)
            // #332 B1: before any line, so an early `.finished` (stale/withdrawn resume) counts nothing.
            case .reportsLines(let k): djSession.breakReportsLines(afterTrack: k)
            case .failed(let k): djSession.playbackFailed(afterTrack: k)
            }
        }
        talkover.start()
        // Non-prompting status only. Launch and selection restore must not call request().
        await music.refreshAuthorizationStatus()
    }
}

#Preview {
    let dependencies = AppDependencies.make()
    NavigationStack {
        PlayerView(station: Station(id: UUID(), name: "Morning Calm", description: nil),
                   music: dependencies.playback, interlude: dependencies.interlude,
                   djSession: dependencies.djSession, studio: dependencies.studio,
                   isTestStation: dependencies.mode == .testStation)
    }
}
