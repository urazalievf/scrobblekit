import Foundation

/// The plays a live tracker saw start in the last few hours, for Recently
/// Played checks to skip (`RecentPlaysSync.run(skipping:)`): they're stored
/// already, or were skipped before they counted.
///
/// A play the app stopped following before it counted (`.abandoned`: the
/// iPhone app left the screen) comes off the list, so a check catches it if
/// it played on. If the app then picks the same play up again and it counts,
/// a check may have stored it meanwhile: see `wasStoredWhileAway`.
public struct SeenLivePlays: Sendable {
    /// How long a play is kept, from when it started.
    public static let period: TimeInterval = 6 * 60 * 60

    public private(set) var plays: [Scrobble] = []
    private var abandoned: [Scrobble] = []

    public init() {}

    public mutating func note(_ event: PlaybackTracker.Event, now: Date = Date()) {
        switch event {
        case .nowPlaying(let play):
            plays.append(play)
        case .abandoned(let play):
            plays.removeAll { Self.isSamePlay($0, play) }
            abandoned.append(play)
        case .scrobble, .finished:
            break
        }
        trim(now: now)
    }

    /// Forgets plays that started more than `period` ago.
    public mutating func trim(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.period)
        plays.removeAll { $0.listenedAt < cutoff }
        abandoned.removeAll { $0.listenedAt < cutoff }
    }

    /// Whether `play`, a live scrobble, is a play the app left before it
    /// counted and later picked up again (same start time), which a
    /// Recently Played check stored in between. Storing it again would
    /// double it: the check's copy has an estimated or Apple's time, not
    /// this one.
    @MainActor
    public func wasStoredWhileAway(_ play: Scrobble, queue: ScrobbleQueue, now: Date = Date()) -> Bool {
        guard abandoned.contains(where: { Self.isSamePlay($0, play) }) else { return false }
        let artist = MusicBrainzClient.normalize(play.artist)
        let track = MusicBrainzClient.normalize(play.track)
        let since = play.listenedAt.addingTimeInterval(-OtherDeviceFilter.window)
        return queue.scrobbles(from: since, to: now, sources: [.poll, .inferred]).contains {
            MusicBrainzClient.normalize($0.artist) == artist && MusicBrainzClient.normalize($0.track) == track
        }
    }

    private static func isSamePlay(_ a: Scrobble, _ b: Scrobble) -> Bool {
        a.artist == b.artist && a.track == b.track && a.listenedAt == b.listenedAt
    }
}
