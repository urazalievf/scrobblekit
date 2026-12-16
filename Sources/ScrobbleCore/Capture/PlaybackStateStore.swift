import Foundation

/// Keeps the playing song's progress (`PlaybackTracker.Snapshot`) across the
/// app being killed while it's away, so coming back to the same play doesn't
/// scrobble it a second time. Defaults only: nothing in the scrobble store.
public struct PlaybackStateStore: @unchecked Sendable {
    private static let key = "playbackTrackerSnapshot"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Saves the tracker's play as of `now`, or clears it when there is none.
    public func save(_ tracker: PlaybackTracker, at now: Date = Date()) {
        guard let snapshot = tracker.snapshot(at: now), let data = try? JSONEncoder().encode(snapshot) else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(data, forKey: Self.key)
    }

    /// Gives the saved play back to a new tracker, unless it's too old.
    public func restore(into tracker: inout PlaybackTracker, at now: Date = Date()) {
        guard let data = defaults.data(forKey: Self.key),
              let snapshot = try? JSONDecoder().decode(PlaybackTracker.Snapshot.self, from: data)
        else { return }
        tracker.restore(snapshot, at: now)
    }
}
