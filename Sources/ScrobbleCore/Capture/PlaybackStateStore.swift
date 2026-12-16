import Foundation

/// Keeps the playing song's progress (`PlaybackTracker.Snapshot`) and the
/// plays seen live (`SeenLivePlays`) across the app being killed while it's
/// away, so coming back to the same play doesn't scrobble it a second time.
/// Defaults only: nothing in the scrobble store.
public struct PlaybackStateStore: @unchecked Sendable {
    private static let key = "playbackTrackerSnapshot"
    private static let seenKey = "seenLivePlays"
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

    /// Saves the plays seen live. Save after every change: iOS can kill the
    /// app any time it's away.
    public func save(_ seen: SeenLivePlays) {
        guard let data = try? JSONEncoder().encode(seen) else { return }
        defaults.set(data, forKey: Self.seenKey)
    }

    /// The plays seen live before a relaunch, less those that started
    /// `SeenLivePlays.period` ago or more; none if nothing was saved.
    public func seenLivePlays(at now: Date = Date()) -> SeenLivePlays {
        guard let data = defaults.data(forKey: Self.seenKey),
              var seen = try? JSONDecoder().decode(SeenLivePlays.self, from: data)
        else { return SeenLivePlays() }
        seen.trim(now: now)
        return seen
    }
}
