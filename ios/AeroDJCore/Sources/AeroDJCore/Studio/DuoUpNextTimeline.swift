import Foundation

/// The Duo content-column timeline (#460 follow-up). It lists the song that is playing,
/// a DJ-break line only when one is already ready, and the songs already in
/// `PlaybackSnapshot.upNext`. It does not plan breaks or change the queue.
public enum DuoUpNextTimeline {
    public struct Line: Equatable, Sendable {
        public enum Role: String, Equatable, Sendable {
            case nowPlaying
            case breakChip
            case queued
        }

        public let role: Role
        public let title: String
        public let detail: String

        public init(role: Role, title: String, detail: String) {
            self.role = role
            self.title = title
            self.detail = detail
        }
    }

    public struct Song: Equatable, Sendable {
        public let title: String
        public let artist: String

        public init(title: String, artist: String) {
            self.title = title
            self.artist = artist
        }
    }

    /// `readyBreak` is the published ready-state headline, or nil when nothing is ready.
    public static func lines(now: Song, readyBreak: String?, queued: [Song]) -> [Line] {
        var lines = [Line(role: .nowPlaying, title: now.title, detail: now.artist)]
        if let readyBreak, !readyBreak.isEmpty {
            lines.append(Line(role: .breakChip, title: readyBreak, detail: ""))
        }
        lines.append(contentsOf: queued.map { Line(role: .queued, title: $0.title, detail: $0.artist) })
        return lines
    }

    /// Build 58 (-Nova): upcoming songs only, for the Open-Duo Up Next card where the track
    /// header and DJ status pill already display the current song and any pending DJ break.
    public static func upcomingLines(queued: [Song]) -> [Line] {
        queued.map { Line(role: .queued, title: $0.title, detail: $0.artist) }
    }

    /// Continuity v2 (-Nova, owner build 61 shot 3): the most songs the Up next card draws. A
    /// real station queues ≈ 40 songs; drawing them all in one non-scrolling card overflowed it
    /// and covered the player and the station chips. Presentation only: the queue is unchanged
    /// and the card still opens the full queue.
    public static let visibleRowLimit = 3

    /// The first `limit` upcoming songs (`visibleRowLimit` by default), in queue order. A
    /// negative limit draws nothing.
    public static func visibleUpcomingLines(queued: [Song], limit: Int = visibleRowLimit) -> [Line] {
        Array(upcomingLines(queued: queued).prefix(max(0, limit)))
    }

    /// Songs in `queued` past `limit` (0 when the queue fits). Presentation only.
    public static func hiddenCount(queued: [Song], limit: Int = visibleRowLimit) -> Int {
        max(0, queued.count - max(0, limit))
    }

    /// VoiceOver label for the Up next card. When the queue is over the cap, it appends
    /// "and N more". No visible "+N more" is drawn; the card still opens the full queue.
    public static func accessibilityLabel(queued: [Song], limit: Int = visibleRowLimit) -> String {
        let rows = visibleUpcomingLines(queued: queued, limit: limit)
        if rows.isEmpty { return "Up next" }
        let listed = rows.map { $0.detail.isEmpty ? $0.title : "\($0.title), \($0.detail)" }
            .joined(separator: ". ")
        let hidden = hiddenCount(queued: queued, limit: limit)
        return hidden > 0 ? "\(listed), and \(hidden) more" : listed
    }

    /// Visible row count, for `accessibilityValue` (not the uncapped queue length).
    public static func accessibilityValue(queued: [Song], limit: Int = visibleRowLimit) -> String {
        "\(visibleUpcomingLines(queued: queued, limit: limit).count)"
    }
}
