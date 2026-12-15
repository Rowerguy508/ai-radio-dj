import Foundation

/// A song loaded while playback is not allowed to start (user pause, call, headphones).
///
/// `take()` reports that index once, when a later play actually starts it. A second
/// successful play does not report the song again.
public struct DeferredSongStart: Equatable, Sendable {
    public private(set) var index: Int?

    public init() {}

    public mutating func arm(_ index: Int) {
        self.index = index
    }

    public mutating func clear() {
        index = nil
    }

    public mutating func take() -> Int? {
        defer { index = nil }
        return index
    }
}


/// What to do when `startTrack` would play but `mayAutoResume` is false.
public enum HeldStartAction: Equatable, Sendable {
    /// Natural boundary / auto start: arm deferred start, no error.
    case deferSilently
    /// User-initiated start (search play, user resume/skip): arm deferred start and report.
    case deferAndReport
}

public enum HeldStartPolicy {
    public static func action(userInitiated: Bool) -> HeldStartAction {
        userInitiated ? .deferAndReport : .deferSilently
    }
}

/// Build 18 P0 (Atlas): song 2's start was allowed and `play()` (or `prepareToPlay()`) threw.
/// `startNextTrack` must show this banner for the current attempt, never stop silently.
/// A superseded attempt shows nothing (the caller checks `MusicKitError.superseded` first).
public enum NextSongStartFailure {
    /// #302 (-Atlas): advance at most once (to `k + 2`) when `k + 1` fails to start.
    public static let maxRetries = 1

    public enum Recovery: Equatable, Sendable {
        /// A newer tap, skip, or stop replaced this start: do nothing, show nothing.
        case ignore
        /// First failure and `k + 2` exists: advance once without a new intro.
        case retry(nextIndex: Int)
        /// Retry exhausted or no `k + 2` in the queue: stop and show the failure banner.
        case stop(banner: String)
    }

    /// #302 (-Atlas): decides whether `startNextTrack` retries `failedIndex + 1` once or stops
    /// with the failure banner. A superseded attempt always returns `.ignore`.
    public static func decide(
        code: PlaybackErrorCode,
        attempt: Int,
        attemptIsCurrent: Bool,
        failedIndex: Int,
        queueCount: Int,
        retriesUsed: Int
    ) -> Recovery {
        guard attemptIsCurrent else { return .ignore }
        let retryIndex = failedIndex + 1
        if retriesUsed < maxRetries, retryIndex >= 0, retryIndex < queueCount {
            return .retry(nextIndex: retryIndex)
        }
        return .stop(banner: bannerMessage(code: code, attempt: attempt))
    }

    public static func banner(code: PlaybackErrorCode, attempt: Int, attemptIsCurrent: Bool) -> String? {
        guard attemptIsCurrent else { return nil }
        return bannerMessage(code: code, attempt: attempt)
    }

    private static func bannerMessage(code: PlaybackErrorCode, attempt: Int) -> String {
        "Could not start the next song: \(code). attempt=\(attempt)"
    }
}

/// #727 (-Fry): one automatic next-song start (`startNextTrack`) and its one retry, across both
/// ways a start fails: `startTrack` throws, or it returns and the confirm watchdog's deadline
/// passes without `.playing`. Both go through `NextSongStartFailure.decide`, so they share the
/// one-retry budget. User-initiated starts never get a run, so they never advance on failure.
public struct NextSongStartRun: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        case threw(PlaybackErrorCode)
        /// The watchdog's `.reportTimeoutKeepPlayer`. On `.stop` the app keeps today's slow-start
        /// report (no new copy); the returned banner is not shown for this kind.
        case confirmTimedOut

        public var code: PlaybackErrorCode {
            switch self {
            case let .threw(code): code
            case .confirmTimedOut:
                PlaybackErrorCode(typeName: "PlaybackConfirmWatchdog", domain: "confirmDeadline", code: 0)
            }
        }
    }

    /// The queue generation captured when the run began; a user queue change supersedes it.
    public let generation: Int
    /// The index this run is starting now (`k + 1`, then `k + 2` after a retry).
    public private(set) var target: Int
    /// The attempt starting `target`; nil between a retry and the next start.
    public private(set) var attempt: PlaybackAttemptID?
    public private(set) var retriesUsed = 0
    /// Confirmed, stopped, or superseded: nothing more happens for this run.
    public private(set) var isFinished = false

    public init(target: Int, generation: Int) {
        self.target = target
        self.generation = generation
    }

    public mutating func began(_ attempt: PlaybackAttemptID) {
        guard !isFinished else { return }
        self.attempt = attempt
    }

    /// The run's current attempt reached `.playing`. A late `.playing` for an older attempt
    /// (one that already timed out and was retried) changes nothing.
    public mutating func confirmed(_ attempt: PlaybackAttemptID) {
        guard !isFinished, self.attempt == attempt else { return }
        isFinished = true
    }

    /// One failure of `attempt`. Only the run's own current attempt counts; anything else is
    /// `.ignore`. `attemptIsCurrent` is `PlaybackAttempts.ownsLoad(attempt:generation:)`.
    public mutating func failed(_ failure: Failure, attempt: PlaybackAttemptID,
                                attemptIsCurrent: Bool, queueCount: Int) -> NextSongStartFailure.Recovery {
        guard !isFinished, self.attempt == attempt else { return .ignore }
        let recovery = NextSongStartFailure.decide(
            code: failure.code,
            attempt: attempt.number,
            attemptIsCurrent: attemptIsCurrent,
            failedIndex: target,
            queueCount: queueCount,
            retriesUsed: retriesUsed
        )
        switch recovery {
        case let .retry(nextIndex):
            retriesUsed += 1
            target = nextIndex
            self.attempt = nil
        case .stop, .ignore:
            isFinished = true
        }
        return recovery
    }

    /// #302 follow-up (-Atlas): move to the first entry at or after `target` that has a song
    /// and a track id. Empty entries are not starts, so this does not spend `retriesUsed`.
    /// When none remain, the run is finished and the caller reports end of queue.
    /// A finished run stays finished: calling this again does not retry.
    public mutating func skipUnresolvableEntries(in queue: [NextPlayableTarget.Slot]) -> NextPlayableTarget.Selection {
        guard !isFinished else { return .endOfQueue }
        switch NextPlayableTarget.select(from: target, queue: queue) {
        case let .start(index):
            if index != target {
                target = index
                attempt = nil
            }
            return .start(index: index)
        case .endOfQueue:
            isFinished = true
            return .endOfQueue
        }
    }

    /// The event the app sends for a retry: a plain boundary to the next song, no break, no intro.
    public static func advanceEvent(for recovery: NextSongStartFailure.Recovery) -> PlaybackEvent? {
        guard case let .retry(nextIndex) = recovery else { return nil }
        return .naturalBoundary(nextIndex: nextIndex)
    }
}
