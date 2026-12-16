import Foundation
import SwiftData

/// Which capture path recorded a play.
public enum ScrobbleSource: String, Codable, Sendable, CaseIterable {
    /// iOS app in the foreground, from the system music player's notifications.
    case foreground
    /// iOS Recently Played poll, with a play date from the library.
    case poll
    /// iOS Recently Played poll without a play date; the time is estimated.
    case inferred
    /// Added by hand.
    case manual
    /// Mac app, from Music.app's playerInfo notifications.
    case mac
    /// iOS app, when no more specific source applies.
    case ios

    /// Sources that watch a player live and can report how long a track
    /// played once it ends.
    public var isLive: Bool { self == .mac || self == .foreground }
}

/// One play waiting to be, or already, sent to Last.fm and ListenBrainz.
/// Each service has its own sent flag, so a partial success only retries the
/// service that failed.
@Model
public final class ScrobbleRecord {
    @Attribute(.unique) public var id: UUID
    /// `Dedup.key` of artist, track and listen minute. Not unique on purpose:
    /// a unique attribute would make SwiftData overwrite the existing row
    /// instead of letting `Dedup` merge into it, and two Repeat One plays of
    /// a short track can share it.
    public private(set) var dedupKey: String
    public var artist: String
    public var track: String
    public var album: String?
    public var albumArtist: String?
    public var recordingMBID: String?
    public var releaseMBID: String?
    public var listenedAt: Date
    /// 0 when unknown.
    public var durationSec: Int
    /// Seconds actually played, set when a live play ends; nil until then and
    /// for plays found in Recently Played. Optional so existing stores
    /// migrate without a default.
    public var playedSec: Int?
    public var source: ScrobbleSource
    public var lastfmSent: Bool
    public var listenbrainzSent: Bool
    /// Failed send attempts since a service last took the play, counted
    /// across both services. A service taking it starts the count again, so
    /// one service's failures don't use up the other's attempts.
    public var attempts: Int
    /// Failed sends in a row that weren't the play's fault (no connection,
    /// a timeout, the service down or busy), since a service last took it.
    /// They set the wait (`RetryPolicy`) but never count as `attempts`.
    /// Defaulted so existing stores migrate.
    public var transientFailures: Int = 0
    public var lastError: String?
    /// When `RetryPolicy` allows the next attempt; nil if never failed.
    public var nextAttemptAt: Date?
    /// When the service asked not to be sent the play before (Retry-After,
    /// Last.fm's daily limit); nil unless the last failure came with such a
    /// wait. A Sync Now that retries waits (`ScrobbleQueue.flush`) keeps
    /// it. Optional so existing stores migrate without a default.
    public var retryAfter: Date?
    public var createdAt: Date
    public var permanentlyFailed: Bool
    /// Why ListenBrainz refused this listen (HTTP 400), as shown to the user;
    /// nil unless it did. Resending it unchanged won't help, so it isn't sent
    /// there again until `ScrobbleQueue.retryNow`. Last.fm still gets the
    /// play. Optional so existing stores migrate without a default.
    public var listenbrainzRefusal: String?
    /// Last.fm's ignored-message code when it answered but didn't count the
    /// play (1 artist ignored, 2 track ignored, 3 too old, 4 too new); nil
    /// unless it did. Sending it again won't change that, so it isn't sent
    /// there again until `ScrobbleQueue.retryNow`. ListenBrainz still gets
    /// the play. Optional so existing stores migrate without a default.
    public var lastfmIgnored: Int?

    public init(_ scrobble: Scrobble, source: ScrobbleSource, createdAt: Date = Date()) {
        id = UUID()
        dedupKey = Dedup.key(artist: scrobble.artist, track: scrobble.track, listenedAt: scrobble.listenedAt)
        artist = scrobble.artist
        track = scrobble.track
        album = scrobble.album
        albumArtist = scrobble.albumArtist
        recordingMBID = scrobble.recordingMBID
        releaseMBID = nil
        listenedAt = scrobble.listenedAt
        durationSec = scrobble.durationSec ?? 0
        playedSec = scrobble.playedSec
        self.source = source
        lastfmSent = false
        listenbrainzSent = false
        attempts = 0
        transientFailures = 0
        lastError = nil
        nextAttemptAt = nil
        retryAfter = nil
        self.createdAt = createdAt
        permanentlyFailed = false
        listenbrainzRefusal = nil
        lastfmIgnored = nil
    }

    /// The play as the API clients send it. A stored duration of 0 becomes nil.
    public var scrobble: Scrobble {
        Scrobble(
            artist: artist, track: track, album: album, albumArtist: albumArtist,
            durationSec: durationSec > 0 ? durationSec : nil,
            listenedAt: listenedAt, recordingMBID: recordingMBID, playedSec: playedSec,
            releaseMBID: releaseMBID
        )
    }

    /// True once both services have accepted the play.
    public var isFullySent: Bool { lastfmSent && listenbrainzSent }

    /// True while ListenBrainz may still take the play: not sent, and not
    /// refused.
    public var owesListenBrainz: Bool { !listenbrainzSent && listenbrainzRefusal == nil }

    /// True while Last.fm may still take the play: not sent, and not ignored.
    public var owesLastFM: Bool { !lastfmSent && lastfmIgnored == nil }

    /// Last.fm answered and won't count the play: it isn't on Last.fm and
    /// isn't being sent there.
    public var lastfmGaveUp: Bool { lastfmIgnored != nil }

    /// Why Last.fm didn't count the play, as shown to the user; nil unless
    /// it ignored it. Last.fm's codes: 1 artist and 2 track ignored by its
    /// filters, 3 timestamp too old, 4 too new, 5 daily scrobble limit.
    public var lastfmIgnoredReason: String? {
        guard let code = lastfmIgnored else { return nil }
        return switch code {
        case 1: "Last.fm didn't count it: it filters out this artist name."
        case 2: "Last.fm didn't count it: it filters out this track name."
        case 3: "Last.fm didn't count it: the play is too old."
        case 4: "Last.fm didn't count it: its time is in the future."
        case 5: "Last.fm didn't count it: the daily scrobble limit was reached."
        default: "Last.fm didn't count it."
        }
    }
}
