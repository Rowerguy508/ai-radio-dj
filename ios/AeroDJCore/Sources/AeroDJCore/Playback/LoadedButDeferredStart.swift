import Foundation

/// #145 (-Atlas): a user-initiated start that loaded the new MusicKit queue and is waiting
/// for a call, route or system hold. Not a failed play: `TapPlaySequence` must keep the new
/// DJ queue and still rethrow so the hold banner shows.
///
/// Recognition is by this type, never by comparing `errorDescription` or
/// `PlaybackFailureCopy` text. A copy edit of the `.onHold` banner must not change
/// whether a start is treated as deferred-but-loaded.
public enum LoadedButDeferredStart: Error, Equatable, LocalizedError, Sendable {
    case onHold

    /// Same words as `PlaybackFailureCopy.message(for: .onHold)`. The banner is unchanged.
    public var errorDescription: String? {
        PlaybackFailureCopy.message(for: .onHold)
    }

    /// Typed check used by the live `TapPlaySequence` call sites. Never matches on message text.
    public static func isLoadedButDeferred(_ error: any Error) -> Bool {
        error is LoadedButDeferredStart
    }
}
