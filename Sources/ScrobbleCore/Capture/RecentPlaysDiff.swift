import Foundation

/// One entry from Apple Music's Recently Played list.
public struct RecentPlay: Sendable, Equatable {
    public var id: String
    public var artist: String
    public var title: String
    public var album: String?
    public var durationSec: Int?
    /// Only library items carry this; catalog items usually don't.
    public var lastPlayedDate: Date?
    /// For a library item, the catalog song it is (when Apple says), so it
    /// can be matched with MusicKit's copy of the same entry.
    public var catalogID: String?

    public init(
        id: String, artist: String, title: String, album: String?, durationSec: Int?, lastPlayedDate: Date?,
        catalogID: String? = nil
    ) {
        self.id = id
        self.artist = artist
        self.title = title
        self.album = album
        self.durationSec = durationSec
        self.lastPlayedDate = lastPlayedDate
        self.catalogID = catalogID
    }
}

public struct DetectedPlay: Sendable, Equatable {
    public var scrobble: Scrobble
    public var source: ScrobbleSource
    /// The Recently Played entry it came from.
    var itemID: String?
}

/// Finds plays in Recently Played that appeared since the previous poll.
///
/// Recently Played lists each track once, most recent first, and doesn't
/// always say when it was played. So:
/// - The first poll only records a baseline; nothing in it is scrobbled.
/// - A dated item is a play when it's new or its date moved forward (`poll`).
/// - An undated item is a play only when it's new. Its time is estimated by
///   stepping back from now through the durations of the newer items
///   (`inferred`). A repeat play of an undated track can't be seen.
/// - A track listed twice (a page boundary moved between requests) counts
///   once.
public enum RecentPlaysDiff {
    public struct Result: Sendable, Equatable {
        public var plays: [DetectedPlay]
        /// Track ID → last played date in Unix seconds, 0 when undated.
        /// Only the current list is kept, so a track that drops out and
        /// comes back counts as a new play.
        public var lastSeen: [String: Double]
    }

    /// Duration assumed for an undated item with no length.
    public static let assumedDurationSec = 180

    /// - Parameter previousCheck: when `lastSeen` was recorded. An item seen
    ///   then without a date that now has one is only a new play if that
    ///   date is after the check (otherwise it's the play already counted).
    ///   A new item dated before it, less Apple's listing lag, is treated as
    ///   undated: the date belongs to another version of the song, which
    ///   MusicKit matched by name only.
    public static func newPlays(
        in items: [RecentPlay], lastSeen: [String: Double]?, previousCheck: Date? = nil, now: Date
    ) -> Result {
        var listed: Set<String> = []
        let items = items.filter { listed.insert($0.id).inserted }

        var updated: [String: Double] = [:]
        for item in items {
            // Dates only move forward. An item that comes back without one
            // (the dated request failed) keeps the date it had.
            updated[item.id] = max(item.lastPlayedDate?.timeIntervalSince1970 ?? 0, lastSeen?[item.id] ?? 0)
        }
        guard let lastSeen else { return Result(plays: [], lastSeen: updated) }

        let earliestNew = previousCheck?.addingTimeInterval(-OtherDeviceFilter.appleListingLag)
        var plays: [DetectedPlay] = []
        var cursor = now
        for item in items {
            var date = item.lastPlayedDate
            if lastSeen[item.id] == nil, let earliestNew, let stale = date, stale < earliestNew {
                date = nil
            }
            if let date {
                let isNew: Bool = switch lastSeen[item.id] {
                case nil: true
                case 0?: previousCheck.map { date > $0 } ?? false
                case let previous?: date.timeIntervalSince1970 > previous
                }
                if isNew {
                    plays.append(DetectedPlay(scrobble: scrobble(item, at: date), source: .poll, itemID: item.id))
                }
                cursor = min(cursor, date)
            } else if lastSeen[item.id] == nil {
                let start = cursor.addingTimeInterval(-Double(item.durationSec ?? assumedDurationSec))
                plays.append(DetectedPlay(scrobble: scrobble(item, at: start), source: .inferred, itemID: item.id))
                cursor = start
            }
        }
        return Result(plays: plays, lastSeen: updated)
    }

    /// The tracks a check remembers as seen, newest first.
    struct Memory: Sendable, Equatable {
        var order: [String]
        /// Track ID → last played date in Unix seconds, 0 when undated.
        var lastSeen: [String: Double]

        /// Takes back plays that couldn't be stored, so the next check finds
        /// them again: a replay found by its date goes back to the date
        /// before, anything else is forgotten.
        mutating func unsee(_ plays: [DetectedPlay], previous: Memory?) {
            for id in plays.compactMap(\.itemID) {
                if let date = previous?.lastSeen[id], date > 0 {
                    lastSeen[id] = date
                } else {
                    lastSeen[id] = nil
                    order.removeAll { $0 == id }
                }
            }
        }
    }

    /// What to remember after a check: normally the list as Apple gave it,
    /// so a track pushed out by newer plays is forgotten and counts as new
    /// when it's played again.
    ///
    /// Newer plays push tracks out without making the list shorter, though.
    /// A shorter list left tracks out (a page that came back short or
    /// without `next`, a page boundary that moved), and forgetting them
    /// would make each one a new play when it's listed again. So a shorter
    /// list is padded back to the previous length with the tracks it left
    /// out, newest first; the ones that don't fit are the oldest, the ones
    /// the new plays pushed out.
    ///
    /// - Parameters:
    ///   - listed: every track ID listed, in order, including ones without a
    ///     name, which keep what was known about them.
    ///   - seen: the check's `Result.lastSeen`.
    static func remembering(listed: [String], seen: [String: Double], previous: Memory?) -> Memory {
        var memory = Memory(order: [], lastSeen: [:])
        for id in listed where memory.lastSeen[id] == nil {
            guard let date = seen[id] ?? previous?.lastSeen[id] else { continue }
            memory.order.append(id)
            memory.lastSeen[id] = date
        }
        guard let previous else { return memory }
        for id in previous.order where memory.order.count < previous.order.count && memory.lastSeen[id] == nil {
            memory.order.append(id)
            memory.lastSeen[id] = previous.lastSeen[id] ?? 0
        }
        return memory
    }

    private static func scrobble(_ item: RecentPlay, at date: Date) -> Scrobble {
        Scrobble(artist: item.artist, track: item.title, album: item.album,
                 durationSec: item.durationSec, listenedAt: date)
    }
}

/// Recently Played covers every device on the Apple ID and doesn't say which
/// device played what. This drops plays that already appear in the user's
/// scrobble history (ListenBrainz, or this device's own exact plays), which
/// means another capture path already has them. Plays from devices that
/// don't scrobble (HomePod, Apple TV) can't be told apart and are kept.
///
/// How close counts as "the same play" depends on how sure the time is:
/// - A dated play (`.poll`) matches a listen within `window` of its date.
/// - An undated play (`.inferred`) only has an estimated time. All that's
///   certain is that Apple listed it some time after the previous check,
///   and Apple can list plays hours late. So it matches any listen of the
///   same track from `appleListingLag` before the previous check until now.
///   The cost: replaying a song on a device that doesn't scrobble within
///   that span of scrobbling it elsewhere counts once.
public enum OtherDeviceFilter {
    public static let window: TimeInterval = 15 * 60
    /// How late Apple can list a play in Recently Played.
    public static let appleListingLag: TimeInterval = 2 * 60 * 60

    /// The earliest listen time worth fetching to filter `plays`.
    public static func historyStart(for plays: [DetectedPlay], previousCheck: Date?) -> Date? {
        plays.map { earliestMatch(for: $0, previousCheck: previousCheck) }.min()
    }

    public static func removingAlreadyScrobbled(
        _ plays: [DetectedPlay], history: [Scrobble], previousCheck: Date?, now: Date
    ) -> [DetectedPlay] {
        plays.filter { !isAlreadyScrobbled($0, history: history, previousCheck: previousCheck, now: now) }
    }

    public static func isAlreadyScrobbled(
        _ play: DetectedPlay, history: [Scrobble], previousCheck: Date?, now: Date
    ) -> Bool {
        let artist = MusicBrainzClient.normalize(play.scrobble.artist)
        let track = MusicBrainzClient.normalize(play.scrobble.track)
        let earliest = earliestMatch(for: play, previousCheck: previousCheck)
        let latest = play.source == .inferred ? now : play.scrobble.listenedAt.addingTimeInterval(window)
        return history.contains { listen in
            listen.listenedAt >= earliest && listen.listenedAt <= latest
                && MusicBrainzClient.normalize(listen.artist) == artist
                && MusicBrainzClient.normalize(listen.track) == track
        }
    }

    /// Whether `play` is one of `seen`: plays this device saw live (the
    /// track playing now, or one skipped before it counted) or that the
    /// user deleted. Matched like `isAlreadyScrobbled`, except that a dated
    /// play also matches one that started up to the track's length further
    /// from Apple's date: for the track playing now, Apple's date and the
    /// live start time needn't agree.
    public static func isSeenHere(_ play: DetectedPlay, seen: [Scrobble], previousCheck: Date?, now: Date) -> Bool {
        guard play.source != .inferred else {
            return isAlreadyScrobbled(play, history: seen, previousCheck: previousCheck, now: now)
        }
        let artist = MusicBrainzClient.normalize(play.scrobble.artist)
        let track = MusicBrainzClient.normalize(play.scrobble.track)
        return seen.contains { other in
            let slack = window + TimeInterval(other.durationSec ?? play.scrobble.durationSec ?? 0)
            return abs(other.listenedAt.timeIntervalSince(play.scrobble.listenedAt)) <= slack
                && MusicBrainzClient.normalize(other.artist) == artist
                && MusicBrainzClient.normalize(other.track) == track
        }
    }

    private static func earliestMatch(for play: DetectedPlay, previousCheck: Date?) -> Date {
        guard play.source == .inferred else { return play.scrobble.listenedAt.addingTimeInterval(-window) }
        let anchor = min(previousCheck ?? play.scrobble.listenedAt, play.scrobble.listenedAt)
        return anchor.addingTimeInterval(-appleListingLag)
    }

    /// 0.1.0's check: every play matched within `window` of its time.
    public static func removingAlreadyScrobbled(_ plays: [Scrobble], history: [Scrobble]) -> [Scrobble] {
        plays.filter { play in
            let artist = MusicBrainzClient.normalize(play.artist)
            let track = MusicBrainzClient.normalize(play.track)
            return !history.contains { listen in
                abs(listen.listenedAt.timeIntervalSince(play.listenedAt)) <= window
                    && MusicBrainzClient.normalize(listen.artist) == artist
                    && MusicBrainzClient.normalize(listen.track) == track
            }
        }
    }
}
