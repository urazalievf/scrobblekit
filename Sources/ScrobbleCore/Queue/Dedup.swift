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
/// different keys and both stay. Within a minute, two live captures are
/// both kept when they started at least a track length apart (Repeat One on
/// a short track), so several records can share a key.
public enum Dedup {
    /// How far apart two live captures of one play can start when the
    /// track's length is unknown.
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

    /// Whether `record` and a play with the same key are one play. A
    /// capture that doesn't watch the player (Recently Played) can't tell
    /// two plays in a minute apart, so it matches any. Two live captures
    /// are one play only when they started closer together than the track
    /// is long, less a second because lengths are rounded to whole seconds
    /// (30 s when the length is unknown): a Repeat One replay starts a track
    /// length after the play before.
    ///
    /// A stored play from Recently Played takes a live capture only when it
    /// starts within that window after it: a live play starting once it
    /// has ended is the next Repeat One loop. One that started before it is
    /// still that play, as Recently Played's time can be when it ended.
    static func isSamePlay(_ record: ScrobbleRecord, _ scrobble: Scrobble, source: ScrobbleSource) -> Bool {
        let length = max(record.durationSec, scrobble.durationSec ?? 0)
        let window = length > 0 ? TimeInterval(length) - 1 : unknownLengthWindow
        switch (record.source.isLive, source.isLive) {
        case (true, true): return abs(record.listenedAt.timeIntervalSince(scrobble.listenedAt)) < window
        case (false, true): return scrobble.listenedAt.timeIntervalSince(record.listenedAt) < window
        case (true, false), (false, false): return true
        }
    }

    /// The record that started nearest `date`.
    static func closest(to date: Date, in records: [ScrobbleRecord]) -> ScrobbleRecord? {
        records.min { abs($0.listenedAt.timeIntervalSince(date)) < abs($1.listenedAt.timeIntervalSince(date)) }
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool { self?.isEmpty ?? true }
}
