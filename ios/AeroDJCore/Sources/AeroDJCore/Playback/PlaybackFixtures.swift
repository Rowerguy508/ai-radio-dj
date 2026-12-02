#if DEBUG
import Foundation

/// Shared sample snapshots for SwiftUI previews and tests. The same values drive
/// both, so a preview shows exactly what the tests check.
/// Compiled only when DEBUG is set, so Release never builds fixture playback
/// (re-lands #99 e79738b, -Atlas). `PlaybackFixturesReleaseScanTests` pins every use.
public enum PlaybackFixtures {
    public static let station = StationRef(id: "morning-calm", name: "Morning Calm")

    public static let songs: [TrackInfo] = [
        TrackInfo(id: "1", title: "Morning Light", artistName: "The Calm Collective"),
        TrackInfo(id: "2", title: "Slow Burn", artistName: "Neon Harbor"),
        TrackInfo(id: "3", title: "Golden Hour", artistName: "Paper Satellites"),
    ]

    /// Continuity v2 a11y (#718, -Nova): five upcoming songs so the Up next cap (3) is
    /// exercised in UI tests. Includes a title with ". " ("Mr. Brightside") so the VoiceOver
    /// label is not counted by splitting on that. Only applied when a capture launch asks for
    /// it (`RailDCaptureContainer.longUpNextKey`); `playing` stays two queued songs, so every
    /// existing shot is unchanged.
    public static let longUpNext: [TrackInfo] = [
        TrackInfo(id: "cap-1", title: "Mr. Brightside", artistName: "The Killers"),
        TrackInfo(id: "cap-2", title: "Slow Burn", artistName: "Neon Harbor"),
        TrackInfo(id: "cap-3", title: "Golden Hour", artistName: "Paper Satellites"),
        TrackInfo(id: "cap-4", title: "Night Drive", artistName: "Glass Orchard"),
        TrackInfo(id: "cap-5", title: "Salt Lines", artistName: "Paper Lanterns"),
    ]

    /// Playing song one, with song two queued. Used for compact and studio layouts.
    public static let playing = PlaybackSnapshot(
        station: station,
        nowPlaying: songs[0],
        upNext: Array(songs[1...]),
        transport: .playing,
        dj: .idle
    )

    /// A DJ break is speaking; the show is still on and the next song is shown.
    public static let djSpeaking = PlaybackSnapshot(
        station: station,
        nowPlaying: songs[1],
        upNext: [songs[2]],
        transport: .playing,
        dj: .speaking(line: "That was Morning Light. Here comes Slow Burn.")
    )

    public static let paused = PlaybackSnapshot(
        station: station,
        nowPlaying: songs[0],
        upNext: Array(songs[1...]),
        transport: .paused,
        dj: .idle
    )

    /// A recoverable failure: the show keeps going and the UI offers a dismiss.
    public static let recoverableError = PlaybackSnapshot(
        station: station,
        nowPlaying: songs[1],
        upNext: [songs[2]],
        transport: .playing,
        dj: .idle,
        error: PlaybackError(kind: .speechFailed, message: "The DJ line could not play.", isRecoverable: true)
    )

    public static let stopped = PlaybackSnapshot(station: station)
}
#endif
