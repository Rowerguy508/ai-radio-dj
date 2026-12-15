import Foundation

/// Inputs to the engine. The MusicKit adapter translates player events into these;
/// nothing else changes the snapshot.
public enum PlaybackEvent: Equatable, Sendable {
    /// The user started a queue. `tracks` is the full queue, `startIndex` the first song.
    case queueStarted(tracks: [TrackInfo], startIndex: Int, station: StationRef?)
    /// The current song ended on its own and the queue moved to `nextIndex`.
    case naturalBoundary(nextIndex: Int)
    /// The last song ended on its own and nothing is queued.
    case queueFinished
    /// The user skipped to `nextIndex` (never a DJ break).
    case userSkipped(nextIndex: Int)
    case userPaused
    /// The system interrupted playback. Not a user pause.
    case interruptionPaused
    /// The output route was removed. Not a user pause.
    case routePaused
    case userResumed
    /// MusicKit confirmed `playbackStatus == .playing` after a start or resume.
    case playbackConfirmed
    /// A start/resume gate refused after transport moved to `.preparing`. Restore `.paused`
    /// without clearing a system hold (unplug / interruption).
    case playbackStartRefused
    /// Build 9 P0 (-Atlas, Sentinel): the current start passed its 8 s confirm deadline (or MusicKit
    /// said `.interrupted`) and is still `.preparing`. From here a transport tap may cancel it.
    case startConfirmTimedOut
    case djStarted(line: String)
    case djFinished
    /// The speech was cancelled or timed out. Music has already been resumed by the adapter.
    case djCancelled
    /// The speech engine failed. The show goes on; the UI is told.
    case djFailed(message: String)
    /// The user edited the songs after the one playing. The playing song is never affected.
    case upNextEdited(UpNextEdit)
    /// #454 (-Atlas): songs appended behind the queue (a station that started on one song fills in
    /// the background). The playing song, its position and the transport are never affected.
    case queueExtended(tracks: [TrackInfo])
    /// J-rail shuffle (-Atlas). The mode only. The caller reorders the tail with
    /// `QueueTransport` and publishes that order as `.upcomingReordered`.
    case shuffleSet(Bool)
    /// J-rail repeat (-Atlas). Off, then all, then one.
    case repeatModeSet(QueueTransport.RepeatMode)
    /// The entries after the current one, in playback order. The current entry stays.
    /// Ignored when nothing is queued. Does not cut a DJ line.
    case upcomingReordered([TrackInfo])
    case errorRaised(PlaybackError)
    case errorCleared
    /// Song scrubbing (-Atlas): the loaded song really started (`noteSongStarted`), with its
    /// catalog duration and whether the item can be seeked. Until this arrives for the current
    /// song (after a load, skip or natural boundary), `canSeek` is false.
    case songStarted(duration: TimeInterval?, seekable: Bool)
}

/// Pure, deterministic state machine. Given the same events it always produces the
/// same snapshots, so it is tested on Linux and never depends on the device.
public struct PlaybackEngine: Sendable {
    public private(set) var snapshot = PlaybackSnapshot()
    private var tracks: [TrackInfo] = []
    private var index = 0
    /// The current song started and is the music on air: set by `.songStarted`, cleared by
    /// anything that loads, changes or ends the song, or hands the air to the DJ.
    private var startedSong: StartedSong?

    private struct StartedSong: Equatable, Sendable {
        let duration: TimeInterval?
        let seekable: Bool
    }

    public init() {}

    @discardableResult
    public mutating func apply(_ event: PlaybackEvent) -> PlaybackSnapshot {
        switch event {
        case let .queueStarted(tracks, startIndex, station):
            guard !tracks.isEmpty else {
                startedSong = nil
                self.tracks = []
                index = 0
                // Shuffle and repeat are listener preferences. An empty start clears
                // the queue and keeps the mode, the same way a new station queue does.
                snapshot = PlaybackSnapshot(station: station, error: snapshot.error,
                                            shuffleEnabled: snapshot.shuffleEnabled,
                                            repeatMode: snapshot.repeatMode)
                // #804 (-Fry): an empty start is not a finished queue.
                snapshot.queueFinished = false
                return snapshot
            }
            self.tracks = tracks
            startedSong = nil
            index = min(max(startIndex, 0), tracks.count - 1)
            snapshot.station = station
            snapshot.startTimedOut = false
            // #804 (-Fry): a new queue, whatever came before it.
            snapshot.queueFinished = false
            // Preparing until MusicKit confirms playback; do not claim .playing early.
            publishPosition(transport: .preparing)

        case let .naturalBoundary(nextIndex), let .userSkipped(nextIndex):
            // A natural end and a user skip both move to `nextIndex`; only the natural
            // one may have a DJ break, and the adapter decides that, not the engine.
            guard tracks.indices.contains(nextIndex) else {
                return apply(.queueFinished)
            }
            index = nextIndex
            // The song ended or was cut: a break may be preparing or airing, then a load.
            startedSong = nil
            if case .userSkipped = event { snapshot.startTimedOut = false }
            // Keep preparing if we were still waiting on MusicKit; otherwise preserve transport.
            // A stopped show that advances (shouldn't) goes to preparing, not optimistic playing.
            let nextTransport: TransportState
            switch snapshot.transport {
            case .stopped: nextTransport = .preparing
            case .preparing, .playing, .paused: nextTransport = snapshot.transport
            }
            publishPosition(transport: nextTransport)

        case .queueFinished:
            startedSong = nil
            tracks = []
            index = 0
            snapshot.nowPlaying = nil
            snapshot.upNext = []
            snapshot.transport = .stopped
            snapshot.hold = nil
            // #804 (-Fry): the queue ran to its end. Only a new `.queueStarted` clears this.
            snapshot.queueFinished = true

        case .userPaused:
            holdTransport(.user)
        case .interruptionPaused:
            holdTransport(.interruption)
        case .routePaused:
            holdTransport(.routeRemoved)

        case .userResumed:
            // User asked to resume; stay in preparing until MusicKit confirms.
            // Do not clear a system hold here — only playbackConfirmed clears it, and only
            // from .preparing. A refused gate uses playbackStartRefused to keep the hold.
            if snapshot.transport == .paused { snapshot.transport = .preparing }
            snapshot.startTimedOut = false

        case .playbackConfirmed:
            // Only .preparing may become .playing. A late confirm must not override a
            // route-removed or interruption hold that already moved transport to .paused.
            guard snapshot.transport == .preparing else { break }
            snapshot.transport = .playing
            snapshot.hold = nil

        case .playbackStartRefused:
            if snapshot.transport == .preparing {
                snapshot.transport = .paused
            }
            // hold unchanged (including .routeRemoved / .interruption captions)

        case .startConfirmTimedOut:
            // Only a start still waiting on MusicKit can be timed out.
            if snapshot.transport == .preparing { snapshot.startTimedOut = true }

        case let .djStarted(line):
            snapshot.dj = line.isEmpty ? .idle : .speaking(line: line)
            // The DJ has the air: the finished song is no longer seekable.
            startedSong = nil

        case .djFinished, .djCancelled:
            snapshot.dj = .idle

        case let .djFailed(message):
            snapshot.dj = .idle
            snapshot.error = PlaybackError(kind: .speechFailed, message: message, isRecoverable: true)

        case let .upNextEdited(edit):
            // Only the tracks after the current one change. An invalid edit is reported, not applied.
            let remaining = tracks.indices.contains(index) ? Array(tracks[(index + 1)...]) : []
            switch UpNextEditor.apply(edit, to: remaining, nowPlaying: snapshot.nowPlaying) {
            case let .success(newUpNext):
                tracks = (tracks.indices.contains(index) ? Array(tracks[...index]) : []) + newUpNext
                snapshot.upNext = newUpNext
            case let .failure(reason):
                snapshot.error = PlaybackError(kind: .playbackFailed, message: Self.message(for: reason), isRecoverable: true)
            }

        case let .queueExtended(added):
            // Nothing queued (the queue finished or was replaced by an empty one): nothing to extend.
            guard tracks.indices.contains(index), !added.isEmpty else { break }
            tracks += added
            snapshot.upNext = Array(tracks[(index + 1)...])
            // #804 (-Fry): songs were added behind the queue, so it is not finished. After
            // `.queueFinished` nothing is queued and the guard above ignores the extend,
            // so `queueFinished` stays true there.
            snapshot.queueFinished = false

        case let .shuffleSet(enabled):
            snapshot.shuffleEnabled = enabled

        case let .repeatModeSet(mode):
            snapshot.repeatMode = mode

        case let .upcomingReordered(tail):
            guard tracks.indices.contains(index) else { break }
            tracks = Array(tracks[...index]) + tail
            snapshot.upNext = Array(tracks[(index + 1)...])

        case let .errorRaised(error):
            snapshot.error = error

        case .errorCleared:
            snapshot.error = nil

        case let .songStarted(duration, seekable):
            startedSong = tracks.indices.contains(index) ? StartedSong(duration: duration, seekable: seekable) : nil
        }
        snapshot.canSeek = Self.canSeek(startedSong, snapshot)
        // The flag belongs to one `.preparing` start; it never outlives it.
        if snapshot.transport != .preparing { snapshot.startTimedOut = false }
        return snapshot
    }

    /// Seeking is offered only for song music on air: a started song with a known duration
    /// above 0 that the player can seek, transport `.playing` or `.paused` (not `.preparing`,
    /// which is a load, start or resume in flight), and no DJ line speaking.
    private static func canSeek(_ song: StartedSong?, _ snapshot: PlaybackSnapshot) -> Bool {
        guard let song, song.seekable, let duration = song.duration, duration.isFinite, duration > 0,
              snapshot.dj == .idle, snapshot.nowPlaying != nil else { return false }
        return snapshot.transport == .playing || snapshot.transport == .paused
    }

    private static func message(for reason: UpNextEditError) -> String {
        switch reason {
        case .outOfRange: "That song is no longer in the queue."
        case .alreadyQueued: "That song is already queued."
        case .isPlayingNow: "That song is playing now."
        }
    }

    private mutating func publishPosition(transport: TransportState) {
        snapshot.nowPlaying = tracks.indices.contains(index) ? tracks[index] : nil
        snapshot.upNext = tracks.indices.contains(index) ? Array(tracks[(index + 1)...]) : []
        snapshot.transport = transport
        if transport == .playing { snapshot.hold = nil }
    }

    private mutating func holdTransport(_ hold: PlaybackHold) {
        if snapshot.transport == .playing || snapshot.transport == .preparing {
            snapshot.transport = .paused
        }
        snapshot.hold = hold
    }
}
