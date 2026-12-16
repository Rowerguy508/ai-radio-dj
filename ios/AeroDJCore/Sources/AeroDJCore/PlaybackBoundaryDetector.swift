import Foundation

/// One observation of the player: which queue entry is current, and whether
/// playback is running. Fed from MusicKit state on a timer and on change.
/// `position` and `duration` are optional; without them only entry changes count as ends.
public struct PlaybackObservation: Equatable, Sendable {
    /// Identity of the current queue entry, nil when the queue is empty.
    public let entryID: String?
    public let isPlaying: Bool
    /// Seconds into the current entry, when the player reports it.
    public let position: TimeInterval?
    /// Catalog duration of the current entry, when known.
    public let duration: TimeInterval?
    /// Monotonic seconds when the sample was taken (`systemUptime`), when the caller has it.
    /// Used only to accumulate the entry's elapsed play time across slow or late polls.
    public let uptime: TimeInterval?

    public init(entryID: String?, isPlaying: Bool, position: TimeInterval? = nil, duration: TimeInterval? = nil,
                uptime: TimeInterval? = nil) {
        self.entryID = entryID
        self.isPlaying = isPlaying
        self.position = position
        self.duration = duration
        self.uptime = uptime
    }

    /// Playback is within `tolerance` seconds of the entry's end. The default is the detector's
    /// end window, so the two cannot drift apart (Fry, #159 review).
    public func isNearEnd(tolerance: TimeInterval = PlaybackBoundaryDetector.endWindowSeconds) -> Bool {
        guard let position, let duration, duration > 0 else { return false }
        return position >= duration - tolerance
    }
}

/// #444 (-Atlas): how MusicKit ended the song a skip was loading.
public enum SkipLoadCutShape: String, Equatable, Sendable {
    /// The one-song queue was emptied.
    case clear
    /// The queue kept the entry and the playhead went back to the start.
    case rewind
}

/// #444 (-Atlas): one cut of a skip's load, as the poll saw it. The caller decides whether it is
/// MusicKit's own Next (`SkipLoadCutRoute`) or the ambiguous cut of our own `play()`.
public struct SkipLoadCut: Equatable, Sendable {
    public let shape: SkipLoadCutShape
    /// The cut song was observed playing at least once before it was cut.
    public let targetSeenPlaying: Bool

    public init(shape: SkipLoadCutShape, targetSeenPlaying: Bool) {
        self.shape = shape
        self.targetSeenPlaying = targetSeenPlaying
    }
}

/// A boundary between queue items that the app should react to.
public enum PlaybackBoundary: Equatable, Sendable {
    /// The previous entry finished on its own and the queue moved to the next one.
    case naturalEnd(finishedEntryID: String)
    /// The last entry finished on its own and nothing is queued.
    case queueFinished(lastEntryID: String)
}

/// Reports natural track boundaries exactly once each.
///
/// Signal: the current queue entry *changes identity* while playback was
/// running, and the app did not ask for the change. Pauses, phone-call
/// interruptions and resumes never change the entry, so they never fire.
/// The app calls `userRequestedChange()` before any skip or queue replacement,
/// so those changes are not mistaken for natural ends.
///
/// Second signal, for a queue that keeps its last entry after it ends: playback stops
/// within 1.5 s of the entry's duration on the same entry. That reports `queueFinished`
/// once, so the app takes the same path as a cleared queue.
public struct PlaybackBoundaryDetector: Sendable {
    private var entryID: String?
    private var wasPlaying = false
    private var userChangePending = false
    /// The entry whose end was already reported by position, so it is not reported twice.
    private var endedEntryID: String?
    /// Furthest position seen for `entryID`, when the player reported one. The furthest, not
    /// the last, so a playhead reset at the very end cannot hide a song that really played.
    private var lastPosition: TimeInterval?
    /// Build 9 P0 (-Atlas): an entry that changed or cleared before it played this far is a
    /// failed or replaced start, not a natural end. Only applies when a position was reported.
    public static let minimumProgressForNaturalEnd: TimeInterval = 2.0
    /// Set when a change or clear was refused for lack of progress. Read with `takeNoProgressEnd()`.
    private var noProgressEndPending = false
    /// P0 lock-screen skip (-Echo): set when MusicKit itself ended this entry mid-song (queue
    /// cleared, or kept and rewound to the start) with no cause the app knows of. Read with
    /// `takeRemoteSkip()`. The app's queue holds one song, so a lock-screen Next has this shape.
    private var remoteSkipPending = false
    /// #444 (-Echo): a skip is loading the next song and that song has not played past the
    /// failed-start window yet. A clear or rewind in this window is MusicKit's Next cutting the
    /// load, not a failed start (`noProgressEnd` pauses and leaves the queue empty).
    private var skipLoadOpen = false
    /// #367 (-Fry): that window is open for a song `startNextTrack` started, not a skip's load.
    /// There a stop inside the window is a cut only if the playhead went back (MusicKit's rewind):
    /// a lock-screen or headphone pause MusicKit handles itself keeps its playhead and stays a pause.
    private var nextTrackWindow = false
    /// Set for that cut, with its shape. Read with `takeSkipLoadCut()`. Never a natural end and
    /// never `noProgressEnd`.
    private var skipLoadCutPending: SkipLoadCut?
    /// Set when the load played past the failed-start window. Read with `takeSkipLoadProgress()`.
    private var skipLoadProgressPending = false
    /// #444 (-Atlas): no sample with an entry has been seen since the app's last change
    /// (`userRequestedChange`). The poll runs once a second, so a song a skip just loaded can be
    /// cleared by the next lock-screen Next before any poll has seen it.
    private var changeUnobserved = false
    /// #444 (-Atlas): our own `play()` for the skip's song returned (`noteOwnPlayReturned`), and no
    /// poll has seen that song yet. An empty queue now is MusicKit's Next cutting that song.
    private var ownPlayReturnedUnobserved = false
    /// #444 (-Fry): our own `play()` for the skip's song returned, and no sample since has shown it
    /// playing. A song that then stays paused at 0:00 for longer than the start-confirm deadline is
    /// MusicKit's other Next shape (the one-song queue kept and rewound), which no other check can
    /// see before a playing sample.
    private var ownPlayReturnedNotSeenPlaying = false
    /// The first stopped-at-start sample of that song after our `play()` returned: its entry and uptime.
    private var stoppedAtStartAfterOwnPlay: (entry: String, uptime: TimeInterval)?
    /// #585 review (Echo, Atlas): a slow start looks the same as a rewind for a while. After our
    /// `play()` returns, MusicKit can report the song paused at 0:00 for seconds while it buffers
    /// (cellular, AirPlay, the #526 lag). So the stall has to outlast #109's start-confirm deadline
    /// (`PlaybackConfirmPolicy.deadlineSeconds`, 8 s), the app's existing line between a slow start
    /// and a failed one. A shorter stall that then plays is a slow start and nothing happens.
    static let rewoundBeforePlayingStallSeconds: TimeInterval = PlaybackConfirmPolicy.deadlineSeconds
    /// #585 review (Atlas): one rewind-derived cut, then none until a song is seen playing (or a
    /// clear or mid-song stop proves a real Next). If every song stalls at 0:00, this gives at most the
    /// one advance a real second press would and then stops instead of walking down the queue. Known
    /// gap (#586): the skip path arms no start-confirm watchdog, so a next song that also stalls after
    /// the capped cut was never reported. The watch below reports it once instead.
    private var rewindCutSpent = false
    /// #586 (-Fry): our own `play()` for a skip's song returned while the cap was spent, and no
    /// sample since has shown it playing. That song is watched for a start that never begins
    /// instead of for the rewind shape, so the cap and this report never both fire for one load.
    private var cappedLoadAwaitingStart = false
    /// The first stopped-at-start sample of that song after our `play()` returned: entry and uptime.
    private var cappedLoadStoppedAtStart: (entry: String, uptime: TimeInterval)?
    /// Set once when that song outlasted the start-confirm deadline. Read with `takeSkipStartStalled()`.
    private var skipStartStalledPending = false

    // Build 18 P0 (-Fry): sticky per-entry facts that a system interruption cannot clear.
    /// Share of the catalog duration that counts as "this entry played through".
    public static let playedThroughFraction: Double = 0.9
    /// The raw last sample of this entry was `.playing`. Only samples change it, never a notice.
    private var lastSampleWasPlaying = false
    /// This entry was observed playing at least once.
    private var observedPlaying = false
    /// Accumulated play time of this entry, from sample uptimes (covers slow or late polls).
    private var elapsedPlay: TimeInterval = 0
    private var lastSampleUptime: TimeInterval?
    /// Seek follow-up (-Atlas): play time stopped accruing at a stop or pause inside a seek's
    /// settle window. `lastSampleWasPlaying` is kept there (so the next stop after the window is
    /// still judged as the first stop after playing), but the stopped time is not play time.
    /// Cleared by the next sample that is judged normally.
    private var playClockStopped = false
    private var lastSamplePosition: TimeInterval?
    /// Last known catalog duration of this entry.
    private var lastDuration: TimeInterval?
    /// A user pause or a route loss holds this entry until it is observed playing again.
    /// While set, no stop of this entry is a natural end.
    private var heldByUserOrRoute = false
    /// A system interruption began while this entry was in its end window, or after its end
    /// was reported. Read by the hold decision at the boundary (`interruptionBeganNearEnd`).
    public private(set) var interruptionBeganNearEnd = false
    /// The last boundary reported has not been followed by a new load yet.
    private var endReportedSinceLoad = false
    /// A system interruption arrived after the last playing sample. If the next sample shows
    /// the end, the interruption began inside the end window (between that sample and the end).
    private var interruptionSinceLastPlayingSample = false
    /// #149 (-Atlas): MusicKit's own queue-finish transition for this entry was observed after
    /// the last system interruption began, with no playing sample in between: the queue cleared,
    /// the entry changed, or the playhead was rewound to the start after the entry played through.
    /// A pause cannot produce those shapes, so this is the one MusicKit signal that a never-ended
    /// interruption at song end may be released on. A stop near the end is not enough: an
    /// interruption that pauses the song in its last 1.5 s has that shape too. Cleared by every
    /// new interruption, so it is always evidence about the latest one.
    public private(set) var queueFinishedSinceInterruption = false

    // Song scrubbing (-Atlas): a user seek is an explicit event, so only `userSeeked` resets
    // per-entry facts. No sample-shape heuristic does (build 18 regressed on one).
    /// Seconds after a seek during which stopped samples, and every reported position, are
    /// ignored: MusicKit can report the pre-seek position or a transient stop while it seeks.
    public static let seekSettleSeconds: TimeInterval = 1.5
    /// The last committed user seek on this entry. Cleared by a new entry or an empty queue.
    private var seekBaseline: SeekBaseline?

    private struct SeekBaseline: Sendable {
        let target: TimeInterval
        /// Uptime when settling ends. Nil when the seek had no uptime: settling then ends at
        /// the first playing sample after the seek.
        let settleUntil: TimeInterval?
        var settled = false
        /// Real play time accumulated since the seek (sample uptimes, same as `elapsedPlay`).
        var playSinceSeek: TimeInterval = 0

        func isSettling(at uptime: TimeInterval?) -> Bool {
            guard !settled else { return false }
            guard let settleUntil, let uptime else { return true }
            return uptime < settleUntil
        }
    }

    public init() {}

    /// The user committed a seek within the current entry to `target` seconds, at monotonic
    /// `uptime`. Call it right before the player's playhead is set.
    ///
    /// Rules (Orion/Nova API, owner ask "We also need scrubbing for songs"):
    /// - A seek target never counts as played through by itself. From here, `playedThrough`
    ///   comes only from real play: accumulated play time past 90%, or real play since the seek
    ///   that carried the playhead into the end window. A forward seek past 90% sets nothing.
    /// - A seek back is a replay: accumulated play time and the furthest position restart from
    ///   the target, so a pause after it can never read as the rewound end shape.
    /// - For `seekSettleSeconds`, stopped samples and positions are ignored (stale or transient).
    /// - The stopped-at-end shape is untouched, so a song seeked near its end still ends once.
    public mutating func userSeeked(to target: TimeInterval, uptime: TimeInterval?) {
        guard entryID != nil else { return }
        let playhead = lastSamplePosition ?? lastPosition ?? 0
        if target < playhead {
            elapsedPlay = 0
        }
        lastPosition = target
        lastSamplePosition = target
        if let uptime { lastSampleUptime = uptime }
        interruptionBeganNearEnd = false
        queueFinishedSinceInterruption = false
        seekBaseline = SeekBaseline(target: target, settleUntil: uptime.map { $0 + Self.seekSettleSeconds })
    }

    /// Call before the app itself changes what plays (skip, new queue).
    public mutating func userRequestedChange() {
        userChangePending = true
        changeUnobserved = true
        ownPlayReturnedUnobserved = false
        ownPlayReturnedNotSeenPlaying = false
        stoppedAtStartAfterOwnPlay = nil
        cappedLoadAwaitingStart = false
        cappedLoadStoppedAtStart = nil
        skipStartStalledPending = false
        endedEntryID = nil
        interruptionBeganNearEnd = false
        queueFinishedSinceInterruption = false
        endReportedSinceLoad = false
    }

    /// #444 (Atlas): a user skip (the app's Next intake) is a new press, so the one-rewind-cut cap
    /// resets with it. Not called for the advance a rewind-derived cut itself causes.
    public mutating func noteUserSkip() {
        rewindCutSpent = false
    }

    /// #444 (-Echo): the app's skip is loading a song that has not yet played past the failed-start
    /// window. While this is set, a mid-song clear or rewind of that load is `takeSkipLoadCut()`,
    /// not a failed start and not a second natural end. Cleared by the caller, or here once a
    /// playing sample passes the window (the load stuck: a later Next is an ordinary remote skip).
    public mutating func setSkipLoadInFlight(_ inFlight: Bool) {
        skipLoadOpen = inFlight
        nextTrackWindow = false
    }

    /// True while `setSkipLoadInFlight(true)` has not been cleared by progress or the caller.
    public var isSkipLoadInFlight: Bool { skipLoadOpen }

    /// #367 (-Fry): `startNextTrack` loaded the next song after a natural end and our own `play()`
    /// for it returned. Call it right after that `play()`, outside any skip.
    ///
    /// That song is the player's last entry (its own tail is queued only after #617's settle), so a
    /// single lock-screen Next in its first 2 s cuts it the way it cuts a skip's load: cleared, or
    /// kept and rewound to 0:00. No skip load was open, so the clear was `noProgressEnd` (a failed
    /// start: pause) and the rewind was nothing at all. This gives the song the skip load's window:
    /// such a cut is `takeSkipLoadCut()`, and with no `play()` of ours awaiting, the app takes it as
    /// the user's Next. It closes once the song plays past 2 s; a pause, route loss or
    /// interruption still wins.
    public mutating func noteNextTrackPlayReturned() {
        skipLoadOpen = true
        nextTrackWindow = true
        ownPlayReturnedUnobserved = changeUnobserved
    }

    /// #444 (-Atlas): the app's own `play()` for the song it just loaded returned and the song
    /// started. Call it after that `play()` returns. While a skip load is open and no poll has
    /// seen the new entry yet, a later empty queue is a cut of that song (`takeSkipLoadCut()`):
    /// before this, the detector still held the previous song (or nothing), so that clear
    /// reported no cut, no remote skip and no failed start, and the player sat empty.
    public mutating func noteOwnPlayReturned() {
        ownPlayReturnedUnobserved = skipLoadOpen && changeUnobserved
        // #444 (-Fry): the same for MusicKit's rewind shape, whether or not a poll already saw the
        // song at 0:00 while it loaded. Judged by `confirmsRewoundBeforePlaying`.
        ownPlayReturnedNotSeenPlaying = skipLoadOpen && !rewindCutSpent
        stoppedAtStartAfterOwnPlay = nil
        // #586 (-Fry): with the cap spent the rewind shape is not taken, so watch the start instead.
        cappedLoadAwaitingStart = skipLoadOpen && rewindCutSpent
        cappedLoadStoppedAtStart = nil
    }

    /// #444 (-Fry): MusicKit moved to the tail song the app queued behind the playing one (#304 R1),
    /// and the app adopted it. Call right after `userRequestedChange()`, before the sample is judged.
    ///
    /// Locked, a lock-screen Next with the tail queued is exactly this move, and the adopted song is
    /// then the player's last entry: a second Next cuts it the way it cuts a skip's load (cleared,
    /// or kept and rewound to 0:00). Without this, a clear in its first 2 s was `noProgressEnd`
    /// (a failed start: pause) and a rewind was nothing at all (the player sat paused on the song
    /// the user had just skipped). So the adopted song gets the skip load's window: a cut in its
    /// first 2 s is `takeSkipLoadCut()`, and no `play()` of ours is awaiting, so the app takes it as
    /// the user's Next. The same window closes on its own once the song plays past 2 s, and a user
    /// pause, route loss or interruption still wins. A song not seen playing yet gets #585's rewind
    /// watch (past the start-confirm deadline, once).
    public mutating func noteQueueTailAdopted() {
        skipLoadOpen = true
        ownPlayReturnedNotSeenPlaying = !rewindCutSpent
        stoppedAtStartAfterOwnPlay = nil
    }

    /// #586 (-Fry): true once when this sample shows the capped load's song still stopped at 0:00
    /// `rewoundBeforePlayingStallSeconds` (#109's deadline) after the first such sample, under the
    /// same conditions as `confirmsRewoundBeforePlaying`. Any playing sample, hold, interruption,
    /// unknown position or uptime, progress, or closed load ends the watch without a report.
    private mutating func confirmsCappedLoadNeverStarted(_ observation: PlaybackObservation, entry: String) -> Bool {
        guard cappedLoadAwaitingStart else { return false }
        let minimum = Self.minimumProgress(duration: observation.duration ?? lastDuration)
        guard skipLoadOpen, !observation.isPlaying, let position = observation.position, position < minimum,
              let now = observation.uptime, !heldByUserOrRoute, !interruptionSinceLastPlayingSample else {
            cappedLoadAwaitingStart = false
            cappedLoadStoppedAtStart = nil
            return false
        }
        if let first = cappedLoadStoppedAtStart, first.entry == entry {
            guard now - first.uptime >= Self.rewoundBeforePlayingStallSeconds else { return false }
            cappedLoadAwaitingStart = false
            cappedLoadStoppedAtStart = nil
            return true
        }
        cappedLoadStoppedAtStart = (entry, now)
        return false
    }

    /// #444 (-Fry): true once when this sample confirms that the skip's song, whose own `play()`
    /// returned, was rewound to 0:00 and left paused before any poll saw it playing: stopped-at-start
    /// samples of the same entry spanning at least `rewoundBeforePlayingStallSeconds`, with the skip
    /// load still open and no user pause, route loss, interruption, or newer app change. Any
    /// playing sample, hold, unknown position or uptime, or progress past the failed-start window
    /// ends the watch. Read the facts before this sample (a new entry resets the hold flags).
    private mutating func confirmsRewoundBeforePlaying(_ observation: PlaybackObservation, entry: String) -> Bool {
        guard ownPlayReturnedNotSeenPlaying else { return false }
        let minimum = Self.minimumProgress(duration: observation.duration ?? lastDuration)
        guard skipLoadOpen, !observation.isPlaying, let position = observation.position, position < minimum,
              let now = observation.uptime, !heldByUserOrRoute, !interruptionSinceLastPlayingSample else {
            ownPlayReturnedNotSeenPlaying = false
            stoppedAtStartAfterOwnPlay = nil
            return false
        }
        if let first = stoppedAtStartAfterOwnPlay, first.entry == entry {
            // Still inside the slow-start allowance: keep waiting, decide nothing.
            guard now - first.uptime >= Self.rewoundBeforePlayingStallSeconds else { return false }
            ownPlayReturnedNotSeenPlaying = false
            stoppedAtStartAfterOwnPlay = nil
            rewindCutSpent = true
            return true
        }
        stoppedAtStartAfterOwnPlay = (entry, now)
        return false
    }

    /// Why playback stopped. A natural end has no cause.
    public enum HoldCause: Equatable, Sendable {
        case userPause
        case systemInterruption
        case routeLoss
    }

    /// A pause the app made with no stated cause. Treated as a user pause: never a finish.
    public mutating func pausedByApp() {
        pausedByApp(.userPause)
    }

    /// A user pause and a route loss are never a finish, even in the last seconds of the song.
    /// Build 18 P0 (-Fry): a system interruption is not a user decision. It clears `wasPlaying`
    /// as before, but it cannot clear the entry's sticky played-through facts, so a stop that
    /// has the shape of an end (at the end, or rewound to 0 after the song played through) is
    /// still reported, once. A mid-song interruption never has that shape, so it stays a pause.
    public mutating func pausedByApp(_ cause: HoldCause) {
        wasPlaying = false
        switch cause {
        case .userPause, .routeLoss:
            heldByUserOrRoute = true
            // Seek follow-up (-Atlas): a pause inside a seek's settle window stops play time
            // there. The stopped samples after it are ignored until the window ends, so without
            // this the first one after the window would count the whole pause as play.
            if let seek = seekBaseline, !seek.settled { playClockStopped = true }
        case .systemInterruption:
            interruptionSinceLastPlayingSample = true
            queueFinishedSinceInterruption = false
            if endReportedSinceLoad || playedThrough || furthestIsNearEnd {
                interruptionBeganNearEnd = true
            }
        }
    }

    /// True once after a change or clear was refused because the entry never progressed.
    /// The app surfaces that as a failed start and does not advance the queue.
    public mutating func takeNoProgressEnd() -> Bool {
        defer { noProgressEndPending = false }
        return noProgressEndPending
    }

    /// P0 lock-screen skip (-Echo): true once after MusicKit ended the current entry mid-song with
    /// no app-requested change, no user pause or route loss, and no interruption since the last
    /// playing sample. The app treats it as a user skip: no break, the next song loads. Never set
    /// when the duration or a position is unknown, near the end, or after the song played through,
    /// so a natural end (even one that happened while the app was suspended) keeps its break.
    public mutating func takeRemoteSkip() -> Bool {
        if remoteSkipPending { rewindCutSpent = false }
        defer { remoteSkipPending = false }
        return remoteSkipPending
    }

    /// #444 (-Echo): true once after the song a skip is loading was cleared or rewound before it
    /// played past the failed-start window, with no user pause, route loss, or interruption.
    /// The caller reloads that song, or folds the cut into the one queued follow-up skip.
    /// It does not pause and it does not report a natural end.
    public mutating func takeSkipLoadCut() -> Bool {
        // A clear, or a stop after the song was seen playing, is a real Next: the cap starts over.
        if let cut = skipLoadCutPending, cut.shape == .clear || cut.targetSeenPlaying { rewindCutSpent = false }
        defer { skipLoadCutPending = nil }
        return skipLoadCutPending != nil
    }

    /// #586 (-Fry): true once when the song a skip loaded while the one-rewind-cut cap was spent (in
    /// practice the capped cut's own target) stayed stopped at 0:00 past #109's start-confirm
    /// deadline after our `play()` returned, with the load still open and no hold, interruption or
    /// newer app change. The skip path arms no start-confirm watchdog, so this is its deadline: the
    /// app reports it as #109's `reportTimeoutKeepPlayer` (banner, transport kept out of `.playing`,
    /// the player never paused, a late `.playing` still confirms). Never a cut, never a failed
    /// start, never an advance. Only one report per load; a playing sample ends the watch.
    public mutating func takeSkipStartStalled() -> Bool {
        defer { skipStartStalledPending = false }
        return skipStartStalledPending
    }

    /// #444 (-Atlas): the cut `takeSkipLoadCut()` will report, with its shape and whether the cut
    /// song was seen playing. Read it before taking the cut. Nil when no cut is pending.
    public var pendingSkipLoadCut: SkipLoadCut? { skipLoadCutPending }

    /// True once when the skip's song played past the failed-start window. The recovery budget resets.
    public mutating func takeSkipLoadProgress() -> Bool {
        defer { skipLoadProgressPending = false }
        return skipLoadProgressPending
    }

    /// A clear or rewind of the song being loaded, before it has played. Not a user pause.
    private var skipLoadWasCut: Bool {
        skipLoadOpen && !userChangePending && !heldByUserOrRoute && !interruptionSinceLastPlayingSample
    }

    /// The entry stopped mid-song and nothing the app knows of explains it. `now` is the uptime
    /// of the sample that shows the end; the time since the last sample counts as play, so an end
    /// that may have come naturally during a long gap (suspension) is never a skip.
    /// Both callers already require no user pause or route loss and no app-requested change.
    private func endedMidSongWithoutCause(now: TimeInterval?) -> Bool {
        guard observedPlaying, lastSampleWasPlaying, !interruptionSinceLastPlayingSample, endedEntryID != entryID,
              let duration = lastDuration, duration > 0, let furthest = lastPosition,
              let now, let then = lastSampleUptime, now >= then else { return false }
        guard !(playedThrough || reachedEndWithoutSeek || furthestIsNearEnd) else { return false }
        let couldHaveReached = max(furthest, lastSamplePosition ?? furthest) + (now - then)
        return couldHaveReached < duration - Self.endWindowSeconds
    }

    /// The entry that is going away played less than the minimum, by a reported position.
    private var finishingEntryNeverProgressed: Bool {
        // A seek is only offered for a song that started and was confirmed playing.
        guard seekBaseline == nil, let furthest = lastPosition else { return false }
        return furthest < Self.minimumProgress(duration: lastDuration)
    }

    /// Build 21 P0 (-Atlas): the progress that separates a failed or replaced start from a real
    /// one, and a rewound playhead from a stop mid-song. 2 s, but never past the start of the
    /// end window: a 2.4 s track polled once a second can end with its furthest sample at 1.6 s,
    /// which is already inside its end window, so a fixed 2 s called that real play a failed
    /// start. Unchanged (2 s) for any entry of 3.5 s or more, or with no known duration.
    static func minimumProgress(duration: TimeInterval?) -> TimeInterval {
        guard let duration, duration > 0 else { return minimumProgressForNaturalEnd }
        return min(minimumProgressForNaturalEnd, max(0, duration - endWindowSeconds))
    }

    /// Build 21 P0 (-Atlas): this entry was observed playing and its furthest reported position
    /// reached the end window, with no user seek on it. For an entry of 15 s or more that already
    /// implies `playedThrough` (the window is under 10% of it); it only matters for a short entry
    /// whose 1 s polls cannot land past 90%. After a seek the furthest position is never trusted
    /// (#156: only real play since the seek counts), so this is false then.
    private var reachedEndWithoutSeek: Bool {
        seekBaseline == nil && observedPlaying && furthestIsNearEnd
    }

    /// Sticky: this entry was observed playing, and either its furthest position or its
    /// accumulated play time passed 90% of its duration.
    var playedThrough: Bool {
        guard observedPlaying, let duration = lastDuration, duration > 0 else { return false }
        let threshold = duration * Self.playedThroughFraction
        if let seek = seekBaseline {
            // After a seek: real play only. Never the seek target or the furthest position.
            if elapsedPlay >= threshold { return true }
            return seek.playSinceSeek > 0
                && seek.target + seek.playSinceSeek >= duration - Self.endWindowSeconds
        }
        return (lastPosition ?? 0) >= threshold || elapsedPlay >= threshold
    }

    /// Test hook (seek follow-up): accumulated play time of the current entry.
    var testElapsedPlay: TimeInterval { elapsedPlay }

    /// The end window: a stop this close to the end is at the end. `PlaybackObservation.isNearEnd()`
    /// defaults to it.
    public static let endWindowSeconds: TimeInterval = 1.5

    private var furthestIsNearEnd: Bool {
        PlaybackObservation(entryID: entryID, isPlaying: false, position: lastPosition,
                            duration: lastDuration).isNearEnd()
    }

    /// The stop may be a natural end of the entry going away (cleared or changed).
    private var departingEntryMayHaveEnded: Bool {
        !heldByUserOrRoute && (wasPlaying || playedThrough)
    }

    private mutating func resetEntryFacts(_ observation: PlaybackObservation) {
        lastPosition = observation.position
        lastDuration = observation.duration
        observedPlaying = observation.isPlaying
        elapsedPlay = 0
        lastSampleUptime = observation.uptime
        lastSamplePosition = observation.position
        lastSampleWasPlaying = observation.isPlaying
        heldByUserOrRoute = false
        interruptionBeganNearEnd = false
        interruptionSinceLastPlayingSample = false
        queueFinishedSinceInterruption = false
        seekBaseline = nil
        playClockStopped = false
    }

    /// #149: the departing or current entry played through (or, for a short entry, reached its end
    /// window), and an interruption arrived since its last playing sample, with no user pause or
    /// route loss and no app-requested change. With a MusicKit finish shape that is the evidence.
    private var interruptedEntryPlayedThrough: Bool {
        interruptionSinceLastPlayingSample && !heldByUserOrRoute && !userChangePending
            && (playedThrough || reachedEndWithoutSeek)
    }

    /// An end is being reported. An interruption since the last playing sample began at the end.
    private mutating func noteEndReported() {
        endReportedSinceLoad = true
        if interruptionSinceLastPlayingSample { interruptionBeganNearEnd = true }
    }

    /// Adds the play time between the previous sample and this one, when the previous sample
    /// was playing. Capped by what was left of the song, so a long gap (suspension) cannot
    /// count more than the song could have played. Nothing while `playClockStopped`.
    /// `takePosition` false keeps the last sample position (a settle-window stop's is untrusted).
    private mutating func accumulate(_ observation: PlaybackObservation, takePosition: Bool = true) {
        defer {
            lastSampleUptime = observation.uptime ?? lastSampleUptime
            if takePosition { lastSamplePosition = observation.position ?? lastSamplePosition }
        }
        guard lastSampleWasPlaying, !playClockStopped, let now = observation.uptime,
              let then = lastSampleUptime, now > then else { return }
        var gap = now - then
        if let duration = lastDuration, let from = lastSamplePosition {
            gap = min(gap, max(0, duration - from))
        }
        elapsedPlay += gap
        seekBaseline?.playSinceSeek += gap
    }

    public mutating func consume(_ observation: PlaybackObservation) -> PlaybackBoundary? {
        var settlingStop = false
        defer { if !settlingStop { wasPlaying = observation.isPlaying } }
        guard let current = observation.entryID else {
            // #444 (-Atlas): the song our skip loaded and started was cleared before any poll saw
            // it. The detector's entry is still the song before it (or none), so none of the
            // checks below can see this cut. Report it as a clear of a song not seen playing.
            if ownPlayReturnedUnobserved, skipLoadOpen, !observation.isPlaying,
               !heldByUserOrRoute, !interruptionSinceLastPlayingSample {
                ownPlayReturnedUnobserved = false
                entryID = nil
                lastPosition = nil
                lastSampleWasPlaying = false
                observedPlaying = false
                seekBaseline = nil
                userChangePending = false
                skipLoadCutPending = SkipLoadCut(shape: .clear, targetSeenPlaying: false)
                return nil
            }
            // #444 (-Fry): a clear is not the rewind shape; the clear checks here decide it.
            ownPlayReturnedNotSeenPlaying = false
            stoppedAtStartAfterOwnPlay = nil
            cappedLoadAwaitingStart = false
            cappedLoadStoppedAtStart = nil
            // Queue emptied. A natural finish of the last item is a boundary.
            let finished = entryID
            if finished != nil, interruptedEntryPlayedThrough { queueFinishedSinceInterruption = true }
            let neverProgressed = finishingEntryNeverProgressed
            let mayHaveEnded = departingEntryMayHaveEnded && endedEntryID != finished
            let remoteSkip = finished != nil && !neverProgressed
                && endedMidSongWithoutCause(now: observation.uptime)
            let loadCut = finished != nil && skipLoadWasCut
            let cut = SkipLoadCut(shape: .clear, targetSeenPlaying: observedPlaying)
            entryID = nil
            lastPosition = nil
            lastSampleWasPlaying = false
            observedPlaying = false
            seekBaseline = nil
            defer { userChangePending = false }
            if let finished, mayHaveEnded, !userChangePending {
                guard !neverProgressed else {
                    // #444: the song this skip just queued never got going because Next cut it.
                    // Pausing here is the stuck player (the MusicKit queue is already empty).
                    if loadCut { skipLoadCutPending = cut } else { noProgressEndPending = true }
                    return nil
                }
                guard !remoteSkip else {
                    remoteSkipPending = true
                    return nil
                }
                noteEndReported()
                skipLoadOpen = false
                return .queueFinished(lastEntryID: finished)
            }
            if loadCut { skipLoadCutPending = cut }
            return nil
        }
        changeUnobserved = false
        ownPlayReturnedUnobserved = false
        // #444 (-Fry): judged before the entry bookkeeping below resets this entry's hold flags.
        let rewoundBeforePlaying = confirmsRewoundBeforePlaying(observation, entry: current)
        let cappedLoadNeverStarted = confirmsCappedLoadNeverStarted(observation, entry: current)
        // #585 review: a song really played, so a later stall may again be a rewound Next.
        if observation.isPlaying { rewindCutSpent = false }
        guard let previous = entryID else {
            // First entry of a queue: nothing finished yet.
            entryID = current
            resetEntryFacts(observation)
            userChangePending = false
            return nil
        }
        guard current == previous else {
            // Entry changed. Consume the app's pending request whether or not it was ours.
            let appRequested = userChangePending
            let neverProgressed = finishingEntryNeverProgressed
            let mayHaveEnded = departingEntryMayHaveEnded && endedEntryID != previous
            let interruptedAtEnd = interruptionSinceLastPlayingSample
            let finishedUnderInterruption = interruptedEntryPlayedThrough
            userChangePending = false
            entryID = current
            endedEntryID = nil
            resetEntryFacts(observation)
            if finishedUnderInterruption { queueFinishedSinceInterruption = true }
            // A change while paused cannot be a natural advance, so it is not reported.
            guard mayHaveEnded, !appRequested else { return nil }
            guard !neverProgressed else {
                noProgressEndPending = true
                return nil
            }
            endReportedSinceLoad = true
            if interruptedAtEnd { interruptionBeganNearEnd = true }
            return .naturalEnd(finishedEntryID: previous)
        }
        if rewoundBeforePlaying {
            // #444 (-Fry): MusicKit's lock-screen Next kept the skip's one-song queue and rewound it
            // to 0:00 before any poll saw it play. Not a failed start and not a natural end: the
            // caller routes it like any other cut (after our `play()` returned, it is a Next).
            skipLoadCutPending = SkipLoadCut(shape: .rewind, targetSeenPlaying: false)
        }
        if cappedLoadNeverStarted {
            // #586 (-Fry): the capped cut's target never started. Report it, decide nothing else.
            skipStartStalledPending = true
        }
        if let duration = observation.duration { lastDuration = duration }
        /// #149: the previous sample's playhead, before this sample updates it.
        let previousSamplePosition = lastSamplePosition
        // Inside a seek's settle window: a stopped sample is transient and changes nothing (the
        // next stop after the window is still judged as the first stop after playing), and no
        // reported position is trusted. A playing sample there still counts as play time.
        let settling = seekBaseline?.isSettling(at: observation.uptime) ?? false
        if settling, !observation.isPlaying {
            settlingStop = true
            // Seek follow-up (-Atlas): play up to this stop counts, the stopped time after it
            // does not, even though the stop itself is ignored.
            accumulate(observation, takePosition: false)
            playClockStopped = true
            return nil
        }
        if seekBaseline != nil, !settling { seekBaseline?.settled = true }
        // P0 lock-screen skip (-Echo): judged on the facts before this sample, like the clear path.
        let rewoundMidSong = !observation.isPlaying
            && (observation.position ?? .infinity) < Self.minimumProgress(duration: lastDuration)
            && (previousSamplePosition ?? 0) >= Self.minimumProgress(duration: lastDuration)
            && endedMidSongWithoutCause(now: observation.uptime)
        // #444: the load's song was seen playing and then stopped before the failed-start window.
        // A rewind from past that window is the ordinary remote skip above (`rewoundMidSong`).
        let skipLoadCut = skipLoadWasCut && !observation.isPlaying && lastSampleWasPlaying
            && (observation.position ?? .infinity) < Self.minimumProgress(duration: lastDuration)
            && (!nextTrackWindow || (observation.position ?? .infinity) < (previousSamplePosition ?? 0))
        accumulate(observation)
        if settling, seekBaseline?.settleUntil == nil { seekBaseline?.settled = true }
        let firstStopAfterPlaying = lastSampleWasPlaying && !observation.isPlaying
        lastSampleWasPlaying = observation.isPlaying
        playClockStopped = false
        if observation.isPlaying {
            observedPlaying = true
            // A playing sample while settling may be stale: it cannot release a user hold.
            if !settling { heldByUserOrRoute = false }
            interruptionSinceLastPlayingSample = false
            // #444: once this load has played past the failed-start window, a later stop is a
            // normal remote skip or a natural end, not a cut of the load.
            let minimum = Self.minimumProgress(duration: observation.duration ?? lastDuration)
            if skipLoadOpen, (observation.position ?? 0) >= minimum {
                skipLoadOpen = false
                nextTrackWindow = false
                skipLoadProgressPending = true
            }
        }
        if !settling, let position = observation.position {
            if observation.isPlaying, let furthest = lastPosition, position < furthest,
               position >= Self.minimumProgressForNaturalEnd {
                // Still playing well past a rewind: a real restart, so the old furthest is gone.
                lastPosition = position
                elapsedPlay = 0
                interruptionBeganNearEnd = false
            } else {
                lastPosition = max(lastPosition ?? position, position)
            }
        }
        // #149: MusicKit rewound this entry to its start after it played through, after the latest
        // interruption began. Only the transition counts (the previous sample was not already at
        // the start), so an entry left sitting at 0:00 is not fresh evidence for a new
        // interruption. Not only the first stop, so a rewind after a reported stop at the end counts.
        let minimum = Self.minimumProgress(duration: lastDuration)
        if !settling, !observation.isPlaying, interruptedEntryPlayedThrough, let position = observation.position,
           position < minimum, (previousSamplePosition ?? .infinity) >= minimum {
            queueFinishedSinceInterruption = true
        }
        // Same entry: playback stopped at its end, and the queue kept the entry.
        // Build 18 P0 (-Fry): judged on the first stopped sample after a playing one, from
        // sticky facts, not from `wasPlaying` (an interruption at the end clears that). Two
        // shapes are an end: the stop is at the end, or the playhead is back at 0 after the
        // entry played through (MusicKit rewinds a finished one-song queue).
        guard firstStopAfterPlaying, !heldByUserOrRoute, !userChangePending,
              endedEntryID != current else { return nil }
        let stoppedAtEnd = observation.isNearEnd()
        // Build 21 P0 (-Atlas): a short entry (2.4 s, polled at 1 s) reaches its end window but
        // not 90% before MusicKit rewinds it, so the furthest position in the end window counts
        // too (never after a seek, and never on a user pause or route loss: the guard above).
        let rewoundAfterPlayingThrough = (playedThrough || reachedEndWithoutSeek)
            && (observation.position ?? 0) < Self.minimumProgress(duration: lastDuration)
        guard stoppedAtEnd || rewoundAfterPlayingThrough else {
            if rewoundMidSong { remoteSkipPending = true }
            else if skipLoadCut { skipLoadCutPending = SkipLoadCut(shape: .rewind, targetSeenPlaying: true) }
            return nil
        }
        endedEntryID = current
        noteEndReported()
        return .queueFinished(lastEntryID: current)
    }
}
