import CryptoKit
import Foundation
import SwiftData

public enum DedupResult {
    case inserted(ScrobbleRecord)
    case merged(ScrobbleRecord)

    public var record: ScrobbleRecord {
        switch self {
        case .inserted(let record), .merged(let record): record
        }
    }
}

/// Keeps one record per play when several capture paths, or iCloud history,
/// report the same play.
///
/// Tradeoff: plays are grouped by the minute they were listened in. Two
/// reports of one play whose timestamps straddle a minute boundary get
/// different keys and both stay. Within a minute, two live captures, or two
/// dated plays from Recently Played, are both kept when they started at
/// least a track length apart (a short track played twice), so several
/// records can share a key.
public enum Dedup {
    /// How far apart two reports of one play can start when the track's
    /// length is unknown.
    static let unknownLengthWindow: TimeInterval = 30

    /// SHA-256 (lowercase hex) of "artist|track|minute", with artist and track
    /// lowercased and minute = whole Unix seconds / 60. The album isn't part
    /// of the key. A "|" inside a name could in theory make two different
    /// plays share a key.
    public static func key(artist: String, track: String, listenedAt: Date) -> String {
        let minute = Int(listenedAt.timeIntervalSince1970) / 60
        let joined = "\(artist.lowercased())|\(track.lowercased())|\(minute)"
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Inserts a record for the play, or merges it into the existing record
    /// with the same key that is the same play (`isSamePlay`), the closest
    /// in time if several are. A merge only fills in fields the existing
    /// record lacks; it never resets send state, source or timestamps.
    /// Doesn't save the context.
    public static func insertOrMerge(
        _ scrobble: Scrobble, source: ScrobbleSource, into context: ModelContext, now: Date = Date()
    ) throws -> DedupResult {
        let key = key(artist: scrobble.artist, track: scrobble.track, listenedAt: scrobble.listenedAt)
        let sameKey = try context.fetch(FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.dedupKey == key }))
        let existing = closest(to: scrobble.listenedAt, in: sameKey.filter { isSamePlay($0, scrobble, source: source) })

        guard let existing else {
            let record = ScrobbleRecord(scrobble, source: source, createdAt: now)
            context.insert(record)
            return .inserted(record)
        }

        if existing.album.isNilOrEmpty { existing.album = scrobble.album }
        if existing.albumArtist.isNilOrEmpty { existing.albumArtist = scrobble.albumArtist }
        if existing.recordingMBID.isNilOrEmpty { existing.recordingMBID = scrobble.recordingMBID }
        if existing.durationSec == 0, let duration = scrobble.durationSec { existing.durationSec = duration }
        if existing.playedSec == nil { existing.playedSec = scrobble.playedSec }
        return .merged(existing)
    }

    /// Whether `record` and a play with the same key are one play. Two plays
    /// that both have a time of their own (two live captures, or two dates
    /// from Recently Played) are one play only when they started closer
    /// together than the track is long, less a second because lengths are
    /// rounded to whole seconds (30 s when the length is unknown): a Repeat
    /// One replay starts a track length after the play before.
    ///
    /// Recently Played after a live capture always matches it, as its time
    /// can be when the play ended. The other way round, a live play within
    /// that window after it, or before it, is the same play. A live play
    /// that starts once it has ended is the next Repeat One loop.
    ///
    /// An undated play (`.inferred`) only has an estimated time, so it
    /// matches any play. Stored, it's over by the check that stored it: a
    /// play that starts after that check, and past the window, is the next.
    static func isSamePlay(_ record: ScrobbleRecord, _ scrobble: Scrobble, source: ScrobbleSource) -> Bool {
        let length = max(record.durationSec, scrobble.durationSec ?? 0)
        let window = length > 0 ? TimeInterval(length) - 1 : unknownLengthWindow
        let later = scrobble.listenedAt.timeIntervalSince(record.listenedAt)
        if source == .inferred { return true }
        if record.source == .inferred, source == .poll || source.isLive {
            // A second of slack: the lengths behind the times are rounded.
            return later < window || scrobble.listenedAt < record.createdAt.addingTimeInterval(-1)
        }
        if record.source == .poll, source == .poll { return abs(later) < window }
        guard source.isLive else { return true }
        return record.source.isLive ? abs(later) < window : later < window
    }

    /// The record that started nearest `date`.
    static func closest(to date: Date, in records: [ScrobbleRecord]) -> ScrobbleRecord? {
        records.min { abs($0.listenedAt.timeIntervalSince(date)) < abs($1.listenedAt.timeIntervalSince(date)) }
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool { self?.isEmpty ?? true }
}
