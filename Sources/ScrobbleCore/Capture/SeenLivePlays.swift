import Foundation
import SwiftData

/// The plays a live tracker saw start in the last few hours, for Recently
/// Played checks to skip (`RecentPlaysSync.run(skipping:)`): they're stored
/// already, or were skipped before they counted.
///
/// A play the app stopped following before it counted (`.abandoned`: the
/// iPhone app left the screen) comes off the list, so a check catches it if
/// it played on. If the app then picks the same play up again and it counts,
/// a check may have stored it meanwhile: see `wasStoredWhileAway`.
///
/// iOS can kill the iPhone app while it's away, and a background check can
/// run in a launch of its own: the app keeps this beside the tracker's play
/// (`PlaybackStateStore.save(_:)`), so both see what was seen before.
public struct SeenLivePlays: Sendable {
    /// How long a play is kept, from when it started.
    public static let period: TimeInterval = 6 * 60 * 60

    public private(set) var plays: [Scrobble] = []
    /// Plays the app stopped following before they counted, and when.
    private var abandoned: [Left] = []

    private struct Left: Sendable {
        var play: Scrobble
        var at: Date
    }

    public init() {}

    /// Returns whether the list changed: only a play starting or one the app
    /// left changes it (or one ageing out), so a caller that saves the list
    /// skips the saves that would write it again unchanged.
    @discardableResult
    public mutating func note(_ event: PlaybackTracker.Event, now: Date = Date()) -> Bool {
        let changed: Bool
        switch event {
        case .nowPlaying(let play):
            plays.append(play)
            changed = true
        case .abandoned(let play):
            plays.removeAll { Self.isSamePlay($0, play) }
            abandoned.append(Left(play: play, at: now))
            changed = true
        case .scrobble, .finished:
            changed = false
        }
        return trim(now: now) || changed
    }

    /// Forgets plays that started more than `period` ago. Returns whether
    /// it forgot any.
    @discardableResult
    public mutating func trim(now: Date = Date()) -> Bool {
        let before = plays.count + abandoned.count
        let cutoff = now.addingTimeInterval(-Self.period)
        plays.removeAll { $0.listenedAt < cutoff }
        abandoned.removeAll { $0.play.listenedAt < cutoff }
        return plays.count + abandoned.count != before
    }

    /// Whether `play`, a live scrobble, is a play the app left before it
    /// counted and later picked up again (same start time), which a
    /// Recently Played check stored in between: a `.poll` or `.inferred`
    /// record of the same track, queued after the app left, from up to
    /// `OtherDeviceFilter.window` before the play started. Storing it again
    /// would double it: the check's copy has an estimated or Apple's time,
    /// not this one. A record queued before the app left is another play
    /// (another device's, listed late).
    @MainActor
    public func wasStoredWhileAway(_ play: Scrobble, context: ModelContext, now: Date = Date()) -> Bool {
        guard let left = abandoned.filter({ Self.isSamePlay($0.play, play) }).map(\.at).min() else { return false }
        let since = play.listenedAt.addingTimeInterval(-OtherDeviceFilter.window)
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.listenedAt >= since && $0.listenedAt <= now && $0.createdAt >= left }
        )
        let artist = MusicBrainzClient.normalize(play.artist)
        let track = MusicBrainzClient.normalize(play.track)
        return ((try? context.fetch(descriptor)) ?? []).contains {
            ($0.source == .poll || $0.source == .inferred)
                && MusicBrainzClient.normalize($0.artist) == artist && MusicBrainzClient.normalize($0.track) == track
        }
    }

    private static func isSamePlay(_ a: Scrobble, _ b: Scrobble) -> Bool {
        a.artist == b.artist && a.track == b.track && a.listenedAt == b.listenedAt
    }
}

/// Saved as JSON in defaults. A play keeps what the tracker's events carry.
extension SeenLivePlays: Codable {
    private enum CodingKeys: String, CodingKey {
        case plays, abandoned
    }

    private struct SavedPlay: Codable {
        var artist: String
        var track: String
        var album: String?
        var albumArtist: String?
        var durationSec: Int?
        var listenedAt: Date

        init(_ play: Scrobble) {
            artist = play.artist
            track = play.track
            album = play.album
            albumArtist = play.albumArtist
            durationSec = play.durationSec
            listenedAt = play.listenedAt
        }

        var play: Scrobble {
            Scrobble(artist: artist, track: track, album: album, albumArtist: albumArtist,
                     durationSec: durationSec, listenedAt: listenedAt)
        }
    }

    private struct SavedLeft: Codable {
        var play: SavedPlay
        var at: Date
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        plays = try container.decode([SavedPlay].self, forKey: .plays).map(\.play)
        abandoned = try container.decode([SavedLeft].self, forKey: .abandoned).map { Left(play: $0.play.play, at: $0.at) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(plays.map(SavedPlay.init), forKey: .plays)
        try container.encode(abandoned.map { SavedLeft(play: SavedPlay($0.play), at: $0.at) }, forKey: .abandoned)
    }
}
