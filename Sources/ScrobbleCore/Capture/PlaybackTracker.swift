import Foundation

/// The track a player reports, reduced to what scrobbling needs.
public struct PlayingTrack: Sendable, Equatable {
    /// Stable per track: a persistent or store ID, or `fallbackID` when the
    /// player gives neither (Apple Music Radio).
    public var id: String
    public var artist: String
    public var title: String
    public var album: String?
    public var albumArtist: String?
    public var durationSec: Int?
    public var isPodcast: Bool

    public init(
        id: String, artist: String, title: String, album: String? = nil, albumArtist: String? = nil,
        durationSec: Int? = nil, isPodcast: Bool = false
    ) {
        self.id = id
        self.artist = artist
        self.title = title
        self.album = album
        self.albumArtist = albumArtist
        self.durationSec = durationSec
        self.isPodcast = isPodcast
    }

    /// Identifies a track by artist and title when there's no store ID.
    public static func fallbackID(artist: String, title: String) -> String {
        "\(artist)|\(title)".lowercased()
    }
}

public enum PlayerState: Sendable {
    case playing, paused, stopped
}

/// Turns player state changes into now-playing updates and scrobbles. The Mac
/// and iOS apps both use it.
///
/// Play time is wall-clock time spent in `.playing`, or the furthest player
/// position reported while playing, whichever is larger; scrubbing to the
/// end therefore counts as played. A track scrobbles once, as soon as it
/// qualifies: longer than 30 seconds and played for half its length or 4
/// minutes, whichever comes first. With no known length, 4 minutes. Podcasts
/// never scrobble. The scrobble's time is when the track started playing: a
/// track first seen mid-way started `position` seconds earlier, and a track
/// loaded while paused starts when playback begins.
///
/// Nothing counts until the track is seen playing. A paused track's position
/// may be left over from a play long ago, or one already scrobbled, so a
/// track first seen paused counts only what plays after it resumes. The same
/// track playing again after a full play (Repeat One, or the playhead
/// jumping back from the end to the start) is a new play; scrubbing back
/// isn't.
public struct PlaybackTracker: Sendable {
    public enum Event: Sendable, Equatable {
        /// The track that just started playing.
        case nowPlaying(Scrobble)
        /// A play that has qualified.
        case scrobble(Scrobble)
        /// A play that qualified earlier has ended (track change or stop).
        /// Same artist, track and start time as its `.scrobble`, with
        /// `playedSec` set to the time actually spent playing.
        case finished(Scrobble)
        /// A play that hadn't counted yet when the app stopped following the
        /// player (`endCurrent`). It may play on, so it isn't a play seen
        /// here: Recently Played catches it if it does.
        case abandoned(Scrobble)
    }

    public static let minimumDuration = 30
    public static let maximumRequiredPlay: TimeInterval = 4 * 60
    public static let longTrackWarning = 30 * 60
    /// A jump from near the end back to within this many seconds of the
    /// start is the track playing again.
    static let restartWindow: TimeInterval = 30
    /// How near the start of the play that just ended a play of the same
    /// track must start to be that play, still going.
    static let sameStartTolerance: TimeInterval = 10

    private struct EndedPlay {
        var id: String
        var startedAt: Date
        var accumulated: TimeInterval
    }

    private var current: PlayingTrack?
    private var startedAt = Date.distantPast
    private var accumulated: TimeInterval = 0
    private var playingSince: Date?
    /// The furthest position reported while the track played.
    private var furthestPosition: TimeInterval = 0
    /// Where a track first seen paused was when it began playing. Getting
    /// there was an earlier play, so only progress past it counts.
    private var positionBase: TimeInterval = 0
    /// The last position reported, playing or not.
    private var playhead: TimeInterval?
    private var announced = false
    private var scrobbled = false
    private var lastEnded: EndedPlay?

    public init() {}

    public var currentTrack: PlayingTrack? { current }
    public var isPlaying: Bool { playingSince != nil }

    /// Feed every player notification. `track` nil means nothing is loaded.
    public mutating func handle(
        track: PlayingTrack?, state: PlayerState, position: TimeInterval? = nil, at now: Date
    ) -> [Event] {
        var events: [Event] = []

        if !Self.isSameTrack(track, current) {
            events += finish(at: now)
            if let track, state != .stopped {
                begin(track, playing: state == .playing, position: position, at: now)
                events += announceIfNeeded()
            }
            return events
        }
        guard let track = current else { return [] }

        if state == .playing, let restarted = restartIfLooped(track, position: position, notified: true, at: now) {
            return restarted
        }

        // A position counts only if the track played up to it; this report
        // may be the one that pauses it.
        let wasPlaying = playingSince != nil
        switch state {
        case .playing:
            if playingSince == nil {
                if !announced && accumulated == 0 {
                    // Loaded while paused and never played: it starts now,
                    // from wherever the playhead is.
                    positionBase = Self.offset(position ?? playhead ?? 0, in: track)
                    startedAt = now.addingTimeInterval(-positionBase)
                }
                playingSince = now
            }
            events += announceIfNeeded()
        case .paused:
            pause(at: now)
        case .stopped:
            return finish(at: now)
        }
        note(position, playing: wasPlaying || state == .playing)
        return events + evaluate(at: now)
    }

    /// Call periodically while playing so a scrobble fires as soon as the
    /// track qualifies rather than when it ends.
    public mutating func tick(position: TimeInterval? = nil, at now: Date) -> [Event] {
        guard let track = current else { return [] }
        if playingSince != nil, let restarted = restartIfLooped(track, position: position, notified: false, at: now) {
            return restarted
        }
        note(position, playing: playingSince != nil)
        return evaluate(at: now)
    }

    /// Stops counting wall-clock time without ending the play, for when the
    /// app stops hearing about the player for a while (the Mac sleeps). The
    /// next `handle` call says what the player is doing by then. For a long
    /// absence use `endCurrent`: a play kept open for hours misses a replay
    /// of the same track, or gives it an hours-old start time.
    public mutating func pauseClock(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        return handle(track: track, state: .paused, at: now)
    }

    /// Ends the current play as if the player had stopped: a play that has
    /// qualified by now is scrobbled, and one that scrobbled gets its
    /// `.finished`. One that was seen playing and could still count gets
    /// `.abandoned`. For when the app stops hearing about the player (iOS
    /// suspends it): what plays meanwhile is Recently Played's job. The next
    /// report starts a new play, unless it's this one still playing (the
    /// playhead is where this play would be), which keeps its start time.
    public mutating func endCurrent(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        var events = finish(at: now)
        if announced, !scrobbled, Self.canCount(track) {
            events.append(.abandoned(scrobble(for: track)))
        }
        return events
    }

    /// The same track again after it played through: Repeat One reports the
    /// track as playing once more, and on iOS the playhead jumps back from
    /// the end to the start. Ends the finished play and starts a new one.
    ///
    /// With a position, only that jump counts: back to the start, after the
    /// playhead or the clock says the track reached its end. Scrubbing back
    /// is the same play, and restarting there would scrobble it again within
    /// seconds. Without a position (the Mac), wall-clock time past the
    /// track's length counts only when the player has just said it's playing
    /// (`notified`). The timer alone can't tell a repeat from scrubbing back,
    /// or from a player that quit without saying so, and would restart the
    /// play every track length.
    private mutating func restartIfLooped(
        _ track: PlayingTrack, position: TimeInterval?, notified: Bool, at now: Date
    ) -> [Event]? {
        guard scrobbled, let duration = track.durationSec, duration > Self.minimumDuration else { return nil }
        let length = Double(duration)
        let reachedEnd = furthestPosition >= length - 15 || wallClock(at: now) >= length
        let looped = if let position {
            reachedEnd && position < Self.restartWindow && position + Self.restartWindow < furthestPosition
        } else {
            notified && playingSince != nil && wallClock(at: now) >= length
        }
        guard looped else { return nil }

        var events = finish(at: now)
        begin(track, playing: true, position: position, at: now)
        events += announceIfNeeded()
        return events
    }

    /// `position` only moves the start time back. It doesn't count as played
    /// time until a later report confirms it.
    private mutating func begin(_ track: PlayingTrack, playing: Bool, position: TimeInterval? = nil, at now: Date) {
        current = track
        startedAt = now.addingTimeInterval(-Self.offset(position ?? 0, in: track))
        accumulated = 0
        if playing, position != nil, let ended = lastEnded, ended.id == track.id,
           abs(startedAt.timeIntervalSince(ended.startedAt)) <= Self.sameStartTolerance {
            // The play that just ended, still going (the iPhone app came back
            // from the background): same start time, so scrobbling it again
            // gives the same record rather than a second play.
            startedAt = ended.startedAt
            accumulated = ended.accumulated
        }
        lastEnded = nil
        furthestPosition = 0
        positionBase = 0
        playhead = position
        playingSince = playing ? now : nil
        announced = false
        scrobbled = false
    }

    private mutating func pause(at now: Date) {
        accumulated = wallClock(at: now)
        playingSince = nil
    }

    private mutating func finish(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        pause(at: now)
        var events = evaluate(at: now)
        if scrobbled {
            var played = scrobble(for: track)
            played.playedSec = Int(accumulated.rounded())
            events.append(.finished(played))
        }
        lastEnded = EndedPlay(id: track.id, startedAt: startedAt, accumulated: accumulated)
        current = nil
        return events
    }

    /// Remembers a reported position. It counts as played only if the track
    /// was playing: a paused track's position may be left over from an
    /// earlier play.
    private mutating func note(_ position: TimeInterval?, playing: Bool) {
        guard let position else { return }
        playhead = position
        if playing { furthestPosition = max(furthestPosition, position) }
    }

    private mutating func announceIfNeeded() -> [Event] {
        guard let track = current, !announced, playingSince != nil, !track.isPodcast else { return [] }
        announced = true
        return [.nowPlaying(scrobble(for: track))]
    }

    private mutating func evaluate(at now: Date) -> [Event] {
        guard let track = current, !scrobbled, !track.isPodcast else { return [] }

        let played = max(wallClock(at: now), furthestPosition - positionBase)

        let required: TimeInterval
        if let duration = track.durationSec, duration > 0 {
            guard duration > Self.minimumDuration else { return [] }
            required = min(Double(duration) / 2, Self.maximumRequiredPlay)
        } else {
            required = Self.maximumRequiredPlay
        }
        guard played >= required else { return [] }

        if let duration = track.durationSec, duration > Self.longTrackWarning {
            Log.capture.warning("Scrobbling a \(duration)s track (over 30 minutes): \(track.title, privacy: .public)")
        }
        scrobbled = true
        return [.scrobble(scrobble(for: track))]
    }

    private func wallClock(at now: Date) -> TimeInterval {
        accumulated + (playingSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    private func scrobble(for track: PlayingTrack) -> Scrobble {
        Scrobble(
            artist: track.artist, track: track.title, album: track.album, albumArtist: track.albumArtist,
            durationSec: track.durationSec, listenedAt: startedAt
        )
    }

    /// Podcasts and tracks of 30 seconds or less never scrobble.
    private static func canCount(_ track: PlayingTrack) -> Bool {
        guard !track.isPodcast else { return false }
        guard let duration = track.durationSec, duration > 0 else { return true }
        return duration > minimumDuration
    }

    private static func offset(_ position: TimeInterval, in track: PlayingTrack) -> TimeInterval {
        min(max(0, position), track.durationSec.map(Double.init) ?? .infinity)
    }

    /// Music's radio keeps one persistent ID while the songs change, so a new
    /// artist or title is a new track too.
    private static func isSameTrack(_ a: PlayingTrack?, _ b: PlayingTrack?) -> Bool {
        a?.id == b?.id && a?.artist == b?.artist && a?.title == b?.title
    }
}
