import Foundation

/// Public playback contract for the UI. The UI reads only these value types;
/// it never sees MusicKit, AVFoundation or the speech synthesizer.
public struct TrackInfo: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let artistName: String
    public let artworkURL: URL?

    public init(id: String, title: String, artistName: String, artworkURL: URL? = nil) {
        self.id = id
        self.title = title
        self.artistName = artistName
        self.artworkURL = artworkURL
    }
}

/// The station the current session was started from. One app-wide session plays
/// at a time: opening another station shows its context but never starts a second player.
public struct StationRef: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Why transport is paused. The Play control is the user pause. The other two have their own words.
public enum PlaybackHold: Equatable, Sendable {
    case user
    case interruption
    case routeRemoved

    /// Nil for a user pause: the Play button is already the truthful control.
    /// The other captions are for the player UI. Nothing in Studio reads them yet.
    public var caption: String? {
        switch self {
        case .user:
            nil
        case .interruption:
            "Paused for an interruption"
        case .routeRemoved:
            "Paused because the audio route was removed"
        }
    }
}

/// Transport as shown to the user. `.preparing` means a queue was requested but MusicKit
/// has not confirmed `.playing` yet. `.playing` means the show is on (including during a DJ break).
public enum TransportState: String, Equatable, Sendable {
    case stopped
    case preparing
    case playing
    case paused
}

/// What the DJ is doing right now.
public enum DJActivity: Equatable, Sendable {
    case idle
    case speaking(line: String)
}

/// A recoverable problem the UI can show. `isRecoverable` means playback continues
/// or the user can retry without restarting the app.
public struct PlaybackError: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case notAuthorized
        case subscriptionRequired
        case playbackFailed
        case speechFailed
        case resumeFailed
    }

    public let kind: Kind
    public let message: String
    public let isRecoverable: Bool

    public init(kind: Kind, message: String, isRecoverable: Bool) {
        self.kind = kind
        self.message = message
        self.isRecoverable = isRecoverable
    }
}

/// Everything the UI needs, in one value. Equal snapshots mean nothing visible changed.
public struct PlaybackSnapshot: Equatable, Sendable {
    public var station: StationRef?
    public var nowPlaying: TrackInfo?
    public var upNext: [TrackInfo]
    public var transport: TransportState
    public var dj: DJActivity
    public var error: PlaybackError?
    /// Set while transport is paused for a reason the Play/Pause button cannot say.
    public var hold: PlaybackHold?
    /// Build 9 P0 (-Atlas, Sentinel): the `.preparing` start passed its 8 s confirm deadline.
    /// Before that a transport tap is ignored; after it the button is "Stop" and cancels the start.
    public var startTimedOut: Bool
    /// Song scrubbing (-Atlas): the scrubber may commit a seek. False during a DJ break
    /// (preparing or airing), while a song is loading, starting or changing, when the
    /// duration is unknown or not above 0, and when the item cannot be seeked.
    /// Set only by `PlaybackEngine` (`.songStarted`); see `SongSeekPolicy`.
    public var canSeek: Bool
    /// J-rail shuffle (-Atlas). The listener's mode. The tail order is `upNext`.
    /// Set by `PlaybackEngine` (`.shuffleSet`). A new queue does not clear it.
    public var shuffleEnabled: Bool
    /// J-rail repeat (-Atlas). Off, then all, then one. Set by `PlaybackEngine`
    /// (`.repeatModeSet`). A new queue does not clear it.
    public var repeatMode: QueueTransport.RepeatMode
    /// #804 (-Fry): true only once the current queue ran to its end (`.queueFinished`,
    /// including a `.naturalBoundary` or `.userSkipped` past the last song). A fresh launch
    /// and an empty `.queueStarted` also leave `nowPlaying` nil, `upNext` empty and transport
    /// `.stopped`, with the station kept, so they cannot be told apart by those fields;
    /// both leave this false. Every `.queueStarted` clears it. It stays true through DJ,
    /// error and mode events, and through a `.queueExtended` that adds nothing (after the
    /// queue finished nothing is queued, so an extend is ignored). Set only by `PlaybackEngine`.
    public var queueFinished: Bool

    public init(
        station: StationRef? = nil,
        nowPlaying: TrackInfo? = nil,
        upNext: [TrackInfo] = [],
        transport: TransportState = .stopped,
        dj: DJActivity = .idle,
        error: PlaybackError? = nil,
        hold: PlaybackHold? = nil,
        startTimedOut: Bool = false,
        canSeek: Bool = false,
        shuffleEnabled: Bool = false,
        repeatMode: QueueTransport.RepeatMode = .off,
        queueFinished: Bool = false
    ) {
        self.station = station
        self.nowPlaying = nowPlaying
        self.upNext = upNext
        self.transport = transport
        self.dj = dj
        self.error = error
        self.hold = hold
        self.startTimedOut = startTimedOut
        self.canSeek = canSeek
        self.shuffleEnabled = shuffleEnabled
        self.repeatMode = repeatMode
        self.queueFinished = queueFinished
    }
}
