import Foundation

/// #714 (refs #449, #600) (-Nova): the iOS 27 NowPlaying-session path's artwork reconcile after a
/// CarPlay scene connects.
///
/// On the session path the car reads the app's `MediaSession`, not `MPNowPlayingInfoCenter`, so
/// #480's `CarPlayArtworkGate` does not apply. The session's artwork is an `Artwork(id:)` whose
/// loader the system calls; Apple documents the `id` as the cache key and does not document a retry
/// after a thrown error. If the load failed while the head unit was away (offline, host blip) the
/// card is unchanged, so nothing makes the system ask again until the next song.
///
/// This is the pure bookkeeping for that gap, with no timers and no polling:
/// - the loader reports `loadFailed` / `loadSucceeded` for the URL it was given;
/// - a CarPlay connect calls `carPlayDidConnect()`. Only when the CURRENT artwork URL's load failed
///   (and no connect has answered that failure yet) does it return true and move the artwork `id`
///   to a fresh `#retryN` key, which makes the session's content differ so the system asks for the
///   image again. Otherwise it changes nothing: a reconnect with good or no artwork is a no-op, and
///   repeated connects after one failure retry once.
/// - a failure for a URL that is no longer the card's artwork (a late load for the previous song)
///   is ignored, so stale results can never touch the current song.
///
/// The app side (`OnAirlyMediaModel`) owns one of these and builds the `Artwork` id from
/// `artworkID(for:)`. What the system does with the new id (re-request, per size, per surface) is
/// Apple-owned and NOT TESTED on a head unit.
public struct SessionArtworkReconciler: Equatable, Sendable {
    /// How many times a connect has moved the artwork key. Zero until a failed load is reconciled.
    public private(set) var epoch = 0
    private var current: URL?
    private var failed: URL?
    private var epochURL: URL?

    public init() {}

    /// The card's artwork URL (nil: no artwork). Call on every card update; it only does
    /// something when the URL changed, and then the previous URL's failure no longer counts.
    public mutating func cardArtworkChanged(to url: URL?) {
        guard url != current else { return }
        current = url
        failed = nil
    }

    /// The loader threw for `url`. Ignored unless `url` is still the card's artwork, so a late
    /// failure for a previous song cannot overwrite the current song's failure (or invent one).
    /// A later change of artwork URL also clears it.
    public mutating func loadFailed(_ url: URL) {
        guard url == current else { return }
        failed = url
    }

    /// The loader returned an image for `url` (for example a late success after a failure).
    public mutating func loadSucceeded(_ url: URL) {
        guard url == failed else { return }
        failed = nil
    }

    /// A CarPlay scene connected. True when the artwork key moved and the session content should be
    /// re-evaluated so the system asks for the image again; false when nothing needs doing.
    @discardableResult
    public mutating func carPlayDidConnect() -> Bool {
        guard let current, failed == current else { return false }
        failed = nil
        epoch += 1
        epochURL = current
        return true
    }

    /// The `Artwork` id. Equal to the URL string (the key the system already knows) until a connect
    /// retried that URL; then `<url>#retryN`.
    public func artworkID(for url: URL) -> String {
        url == epochURL ? "\(url.absoluteString)#retry\(epoch)" : url.absoluteString
    }
}
