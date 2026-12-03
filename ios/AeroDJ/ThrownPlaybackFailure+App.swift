import AeroDJCore

/// Maps an app error onto Core's `ThrownPlaybackFailure` so `PlaybackFailureCopy` picks the
/// banner (#136 follow-up). Reads only the case, never the error's own text, type or code.
extension ThrownPlaybackFailure {
    init(_ error: Error) {
        // #145: the held start is a typed Core error, not MusicKitError.playbackFailed.
        // Its banner is still the .onHold copy, unchanged. Recognition is by case, never text.
        if LoadedButDeferredStart.isLoadedButDeferred(error) {
            self = .carriesCopy(PlaybackFailureCopy.message(for: .onHold))
            return
        }
        switch error {
        case let MusicKitError.playbackFailed(message):
            self = .carriesCopy(message)
        case MusicKitError.superseded:
            self = .superseded
        default:
            self = .unrecognized
        }
    }
}
