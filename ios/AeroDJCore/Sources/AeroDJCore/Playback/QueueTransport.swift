import Foundation

/// J-rail Shuffle, Repeat and Previous (-Atlas).
///
/// Decisions for the queue `MusicKitService` already owns (`queue` / `queueIndex`).
/// This value does not store that queue and it does not play audio. The caller
/// passes the current entries and writes the returned order back, then publishes
/// the mode and the tail through `PlaybackEngine` (`.shuffleSet`, `.repeatModeSet`,
/// `.upcomingReordered`). `PlaybackSnapshot` stays the UI's copy.
///
/// Playability is #780's rule (`NextPlayableTarget.Slot.isResolvable`): a song,
/// and a track id that still has characters after trimming whitespace and
/// newlines. That type is on the open skip-empty branch, so the rule is inlined
/// here rather than copied as a second target type. Walking past empty entries
/// does not spend `NextSongStartFailure`'s retry and does not start a song.
///
/// Shuffle reorders the upcoming entries with `SplitMix64` and a caller-supplied
/// seed. The current entry stays put. Turning shuffle off puts the still-upcoming
/// entries back in the order they had when shuffle was turned on. Entries appended
/// after that moment stay at the end. The station's own day shuffle
/// (`StationShuffleSeedSource`) is a different shuffle: it builds a queue, and
/// this one only reorders a queue that already exists.
///
/// Repeat cycles off, then all, then one. Off leaves the existing natural-end
/// and Next paths alone. All wraps once the forward path has no later entry, or
/// once that path reports that nothing playable remains (#780's end of queue).
/// One reloads the current entry when it ends; Next still leaves it.
///
/// Previous seeks the current entry back to the start once playback has moved
/// past `restartThreshold` (3 seconds; no existing constant names this window).
/// At or before that, it loads the nearest earlier playable entry, skipping
/// entries that fail the #780 rule. It does not wrap to the end.
///
/// DJ breaks stay on today's paths. A user move (Previous to another entry,
/// Next, a repeat wrap) admits no break: `skip()` already stops a break for the
/// song being left and does not hand out a new one. A natural end that still
/// advances through the existing boundary may air the break prepared for it.
/// Repeat-one, and a wrap back to the front, do not air that break: the song
/// did not give way to the entry the break was written for. A Previous restart
/// is a seek (`SongSeekPolicy`); while `canSeek` is false (a DJ break, a load,
/// an unknown duration) the seek is blocked and the queue does not move.
/// Reordering the tail does not itself cut a prepared break. The line may still
/// name the pre-shuffle next song until the player replans. This type does not
/// call `DJBreakSession`.
///
/// A station hand-off that replaces the queue calls `noteQueueReplaced`. Repeat
/// and shuffle stay on (they are listener preferences). The old restore order
/// is dropped. When shuffle is on, the new tail is shuffled and turning shuffle
/// off restores that new tail. A same-station append is not a replacement: the
/// caller leaves this value alone and the appended entries stay behind the
/// restored order.
///
/// `MusicKitService` is a `@MainActor` class and should keep this value there.
/// The type is a plain `Sendable` struct, like `QueueHandoff` and `SongSeekPolicy`,
/// with no unstructured tasks. Do not copy it off the main actor and mutate both copies.
public struct QueueTransport: Equatable, Sendable {
    /// One queue slot, reduced to the two facts #780's skip-empty rule needs.
    public struct Entry: Equatable, Sendable {
        public var trackID: String
        public var hasSong: Bool

        public init(trackID: String, hasSong: Bool) {
            self.trackID = trackID
            self.hasSong = hasSong
        }

        /// A song and a track id that is not empty after trimming whitespace and newlines.
        public var isResolvable: Bool {
            hasSong && !trackID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Off, then all, then one, then off again.
    public enum RepeatMode: String, Equatable, Sendable, CaseIterable {
        case off
        case all
        case one

        public func cycled() -> RepeatMode {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }
    }

    /// What Previous does to the current queue.
    public enum PreviousDecision: Equatable, Sendable {
        /// Seek the loaded entry back to the start. The queue index stays.
        case restartCurrent
        /// Load this resolvable index. A user move.
        case play(index: Int)
        /// The action was a seek and the song cannot be seeked. Nothing moves.
        case blocked
        /// No current entry, or the current entry cannot play and nothing earlier can.
        case unavailable

        /// True only for `.restartCurrent`. The caller seeks to 0 through `SongSeekPolicy`.
        public var seeksInPlace: Bool {
            if case .restartCurrent = self { return true }
            return false
        }

        /// Previous never hands out a DJ break.
        public var admitsDJBreak: Bool { false }

        /// False only when Previous would seek and the song cannot be seeked.
        /// The first entry restarts in place. Being at the start of the queue
        /// is not a reason to disable the button.
        public var isEnabled: Bool {
            if case .blocked = self { return false }
            return true
        }
    }

    /// What a natural end does on top of today's boundary.
    public enum NaturalEnd: Equatable, Sendable {
        /// Repeat off, or repeat all while a later index still exists. The caller
        /// keeps `QueueHandoff` / `startNextTrack` (and #780's empty skip on that
        /// path, once it is merged).
        case existingBoundary
        /// Reload the current entry from the start.
        case reloadCurrent
        /// Repeat all reached the end. Load this earlier resolvable index.
        case wrap(index: Int)

        /// True only for the boundary the DJ already prepares.
        public var admitsDJBreak: Bool {
            if case .existingBoundary = self { return true }
            return false
        }
    }

    /// What the Next button does on top of `MusicKitService.skip()`.
    public enum UserNext: Equatable, Sendable {
        /// `index + 1` exists. Call `skip()`, including when repeat is one and
        /// including when that next entry is empty.
        case existingSkip
        /// Repeat all, and this is the last index. Load this resolvable entry.
        case wrap(index: Int)
        /// Repeat off or repeat one, and this is the last index. Today's stop.
        case endOfQueue

        /// Next never hands out a DJ break. `existingSkip` is `skip()`.
        public var admitsDJBreak: Bool { false }
    }

    /// What to do when the forward path, including #780, finds nothing playable
    /// after the current index. Call this before sending `.queueFinished`.
    public enum ForwardExhausted: Equatable, Sendable {
        /// Repeat off, or nothing anywhere can play. Send `.queueFinished`.
        case finish
        /// Reload the current entry from the start.
        case reloadCurrent
        /// Repeat all. Load this other resolvable index.
        case wrap(index: Int)

        public var admitsDJBreak: Bool { false }
    }

    /// Playback past this seeks the current entry to the start. At or before it,
    /// Previous moves to an earlier entry. No existing constant names this window.
    /// `AirPlayGapEndWatch.leadSeconds` is also 3 and means "watch the end".
    public static let restartThreshold: TimeInterval = 3

    public private(set) var repeatMode: RepeatMode = .off
    public private(set) var shuffleEnabled = false
    /// Upcoming order captured when shuffle was turned on. Nil while shuffle is off.
    private var restoreUpcoming: [Entry]?

    public init() {}

    @discardableResult
    public mutating func cycleRepeat() -> RepeatMode {
        repeatMode = repeatMode.cycled()
        return repeatMode
    }

    /// Turn shuffle on or off. `upcoming` is the entries after the current one.
    /// The current entry is not in that list, so it stays where the caller left it.
    /// `seed` is used only when turning shuffle on. The caller draws it; tests pass
    /// a fixed one. The station's day seed is not this seed.
    public mutating func toggleShuffle(upcoming: [Entry], seed: UInt64) -> [Entry] {
        if shuffleEnabled {
            shuffleEnabled = false
            let restored = Self.restore(original: restoreUpcoming ?? upcoming, current: upcoming)
            restoreUpcoming = nil
            return restored
        }
        shuffleEnabled = true
        restoreUpcoming = upcoming
        return Self.shuffled(upcoming, seed: seed)
    }

    /// The playing queue was replaced (a station hand-off, a search, a new start).
    /// Repeat and shuffle stay as the listener set them. The previous restore
    /// order is dropped. When shuffle is on, the returned tail is the shuffled
    /// new upcoming, and turning shuffle off later restores `upcoming`.
    public mutating func noteQueueReplaced(upcoming: [Entry], seed: UInt64) -> [Entry] {
        restoreUpcoming = nil
        guard shuffleEnabled else { return upcoming }
        restoreUpcoming = upcoming
        return Self.shuffled(upcoming, seed: seed)
    }

    public func previous(queue: [Entry], index: Int, position: TimeInterval?, canSeek: Bool) -> PreviousDecision {
        guard queue.indices.contains(index) else { return .unavailable }
        if Self.isPastRestartThreshold(position), queue[index].isResolvable {
            return canSeek ? .restartCurrent : .blocked
        }
        if let earlier = Self.lastResolvable(before: index, in: queue) {
            return .play(index: earlier)
        }
        if queue[index].isResolvable {
            return canSeek ? .restartCurrent : .blocked
        }
        return .unavailable
    }

    public func naturalEnd(queue: [Entry], index: Int) -> NaturalEnd {
        switch repeatMode {
        case .off:
            return .existingBoundary
        case .one:
            guard queue.indices.contains(index), queue[index].isResolvable else { return .existingBoundary }
            return .reloadCurrent
        case .all:
            if queue.indices.contains(index), index + 1 < queue.count {
                return .existingBoundary
            }
            guard queue.indices.contains(index), let first = Self.firstResolvable(in: queue) else {
                return .existingBoundary
            }
            return first == index ? .reloadCurrent : .wrap(index: first)
        }
    }

    public func userNext(queue: [Entry], index: Int) -> UserNext {
        if queue.indices.contains(index), index + 1 < queue.count {
            return .existingSkip
        }
        switch repeatMode {
        case .off, .one:
            return .endOfQueue
        case .all:
            guard let first = Self.firstResolvable(in: queue) else { return .endOfQueue }
            return .wrap(index: first)
        }
    }

    public func forwardExhausted(queue: [Entry], index: Int) -> ForwardExhausted {
        switch repeatMode {
        case .off:
            return .finish
        case .one:
            guard queue.indices.contains(index), queue[index].isResolvable else { return .finish }
            return .reloadCurrent
        case .all:
            guard let first = Self.firstResolvable(in: queue) else { return .finish }
            return first == index ? .reloadCurrent : .wrap(index: first)
        }
    }

    private static func isPastRestartThreshold(_ position: TimeInterval?) -> Bool {
        guard let position, position.isFinite else { return false }
        return position > restartThreshold
    }

    /// The nearest earlier entry that can play. Does not wrap.
    private static func lastResolvable(before index: Int, in queue: [Entry]) -> Int? {
        guard index > 0, index <= queue.count else { return nil }
        var cursor = index - 1
        while cursor >= 0 {
            if queue[cursor].isResolvable { return cursor }
            cursor -= 1
        }
        return nil
    }

    private static func firstResolvable(in queue: [Entry]) -> Int? {
        queue.firstIndex(where: \.isResolvable)
    }

    /// Upcoming entries still present, in the order they had when shuffle turned on.
    /// Entries that were not in that snapshot (a station append) stay at the end,
    /// in the order they have now. Matching is by track id and `hasSong`, first
    /// occurrence first, so two identical empty slots keep their original relative order.
    private static func restore(original: [Entry], current: [Entry]) -> [Entry] {
        var remaining = current
        var restored: [Entry] = []
        restored.reserveCapacity(current.count)
        for item in original {
            if let index = remaining.firstIndex(of: item) {
                restored.append(remaining.remove(at: index))
            }
        }
        restored.append(contentsOf: remaining)
        return restored
    }

    /// Fisher-Yates with `SplitMix64`, the same steps `StationPoolBuilder` uses
    /// inside a tier. A list of one entry is returned as given.
    private static func shuffled(_ entries: [Entry], seed: UInt64) -> [Entry] {
        var copy = entries
        guard copy.count > 1 else { return copy }
        var rng = SplitMix64(seed: seed)
        for i in stride(from: copy.count - 1, to: 0, by: -1) {
            let j = Int(rng.next() % UInt64(i + 1))
            copy.swapAt(i, j)
        }
        return copy
    }
}

extension QueueTransport {
    /// The J-rail column button and the queue action it performs.
    public enum Button: String, Equatable, Sendable, CaseIterable {
        case shuffle
        case repeatMode
        case previous

        public enum Action: String, Equatable, Sendable {
            case toggleShuffle
            case cycleRepeat
            case previous
        }

        public var action: Action {
            switch self {
            case .shuffle: .toggleShuffle
            case .repeatMode: .cycleRepeat
            case .previous: .previous
            }
        }
    }

    /// Shuffle's On and Off. The column glyph stays the one already drawn.
    public var shuffleButtonValue: String { shuffleEnabled ? "On" : "Off" }

    /// Repeat's Off, All, and One. The column glyph stays the one already drawn.
    public var repeatButtonValue: String {
        switch repeatMode {
        case .off: "Off"
        case .all: "All"
        case .one: "One"
        }
    }
}
