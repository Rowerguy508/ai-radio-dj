import Foundation

/// #526 G3 (-Nova): decoded gap-break clip players, made before the boundary and kept until the
/// break plays, is abandoned or is dropped. Generic over the player so the rules run in
/// AeroDJCoreTests on Linux; the app stores `AVAudioPlayer`s.
///
/// Holds at most one boundary's clips. A new store replaces whatever was held, so a re-render
/// or a later boundary never leaves an older clip behind. `take` always empties the cache:
/// each stored player is handed out at most once, and leftovers are dropped.
public struct GapBreakPredecodeCache<Player> {
    private struct Entry {
        let clip: Data
        let player: Player
    }

    /// The boundary the stored players were decoded for. Nil when nothing is stored.
    public private(set) var afterTrack: Int?
    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Replaces anything stored. `players[i]` is the decode of `clips[i]`; a nil (failed) decode
    /// is not stored, so play decodes that clip again and applies its own failure rule.
    /// A different count stores nothing.
    public mutating func store(afterTrack: Int, clips: [Data], players: [Player?]) {
        clear()
        guard players.count == clips.count else { return }
        let kept = zip(clips, players).compactMap { clip, player in player.map { Entry(clip: clip, player: $0) } }
        guard !kept.isEmpty else { return }
        entries = kept
        self.afterTrack = afterTrack
    }

    /// One slot per clip, in order: the stored player decoded from the same bytes, or nil when
    /// that clip was not pre-decoded (the caller decodes it now). Matching is by content, so a
    /// break narrowed or extended after the pre-decode (rating, consent, a time-check line)
    /// still reuses the clips it kept. Stored for another boundary: nothing is reused.
    /// The cache is empty afterwards.
    public mutating func take(afterTrack k: Int, clips: [Data]) -> [Player?] {
        defer { clear() }
        guard afterTrack == k else { return clips.map { _ in nil } }
        var remaining = entries
        return clips.map { clip in
            guard let i = remaining.firstIndex(where: { $0.clip == clip }) else { return nil }
            return remaining.remove(at: i).player
        }
    }

    /// Drops every stored player (abandon, stop, media services reset).
    public mutating func clear() {
        entries = []
        afterTrack = nil
    }
}
