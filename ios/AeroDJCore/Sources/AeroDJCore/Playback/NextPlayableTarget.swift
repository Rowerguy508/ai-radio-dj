import Foundation

/// #302 follow-up (-Atlas): which later queue slot `startNextTrack` may start.
///
/// An entry with no song, or no track id, cannot play. Those entries are skipped
/// before `NextSongStartFailure`'s single retry is spent. A song that is present
/// and then fails to start still costs that retry. This is not a track model:
/// it only carries the two facts the start needs.
public enum NextPlayableTarget {
    public struct Slot: Equatable, Sendable {
        public let trackID: String
        public let hasSong: Bool

        public init(trackID: String, hasSong: Bool) {
            self.trackID = trackID
            self.hasSong = hasSong
        }

        /// Playable only with a song and a non-empty track id.
        public var isResolvable: Bool {
            hasSong && !trackID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public enum Selection: Equatable, Sendable {
        /// Start this index. It has a song and a track id.
        case start(index: Int)
        /// Every entry from the start index on is empty.
        case endOfQueue
    }

    /// First index at or after `start` that can play, or nil when none remain.
    public static func firstPlayable(from start: Int, queue: [Slot]) -> Int? {
        guard start >= 0, start < queue.count else { return nil }
        for index in start..<queue.count where queue[index].isResolvable {
            return index
        }
        return nil
    }

    public static func select(from start: Int, queue: [Slot]) -> Selection {
        if let index = firstPlayable(from: start, queue: queue) {
            return .start(index: index)
        }
        return .endOfQueue
    }
}
