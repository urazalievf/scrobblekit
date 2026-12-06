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
/// position reported, whichever is larger; scrubbing to the end therefore
/// counts as played. A track scrobbles once, as soon as it qualifies:
/// longer than 30 seconds and played for half its length or 4 minutes,
/// whichever comes first. With no known length, 4 minutes. Podcasts never
/// scrobble. The scrobble's time is when the track started playing: a track
/// first seen mid-way started `position` seconds earlier, and a track loaded
/// while paused starts when playback begins. The same track playing again
/// after a full play (Repeat One, or the playhead jumping back from the end)
/// is a new play.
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
    }

    public static let minimumDuration = 30
    public static let maximumRequiredPlay: TimeInterval = 4 * 60
    public static let longTrackWarning = 30 * 60

    private var current: PlayingTrack?
    private var startedAt = Date.distantPast
    private var accumulated: TimeInterval = 0
    private var playingSince: Date?
    private var furthestPosition: TimeInterval = 0
    private var announced = false
    private var scrobbled = false

    public init() {}

    public var currentTrack: PlayingTrack? { current }
    public var isPlaying: Bool { playingSince != nil }

    /// Feed every player notification. `track` nil means nothing is loaded.
    public mutating func handle(
        track: PlayingTrack?, state: PlayerState, position: TimeInterval? = nil, at now: Date
    ) -> [Event] {
        var events: [Event] = []

        if track?.id != current?.id {
            events += finish(at: now)
            if let track, state != .stopped {
                begin(track, playing: state == .playing, position: position, at: now)
                events += announceIfNeeded()
            }
            return events
        }
        guard let track = current else { return [] }

        if state == .playing, let restarted = restartIfLooped(track, position: position, at: now) {
            return restarted
        }

        switch state {
        case .playing:
            if playingSince == nil {
                if !announced && accumulated == 0 {
                    // Loaded while paused and never played: it starts now,
                    // from wherever the playhead is.
                    startedAt = now.addingTimeInterval(-(position ?? furthestPosition))
                }
                playingSince = now
            }
            events += announceIfNeeded()
        case .paused:
            pause(at: now)
        case .stopped:
            return finish(at: now)
        }
        if let position { furthestPosition = max(furthestPosition, position) }
        return events + evaluate(at: now)
    }

    /// Call periodically while playing so a scrobble fires as soon as the
    /// track qualifies rather than when it ends.
    public mutating func tick(position: TimeInterval? = nil, at now: Date) -> [Event] {
        guard let track = current else { return [] }
        if playingSince != nil, let restarted = restartIfLooped(track, position: position, at: now) {
            return restarted
        }
        if let position { furthestPosition = max(furthestPosition, position) }
        return evaluate(at: now)
    }

    /// Stops counting wall-clock time without ending the play, for when the
    /// app stops hearing about the player (iOS suspends it, the Mac sleeps).
    /// The next `handle` call says what the player is doing by then.
    public mutating func pauseClock(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        return handle(track: track, state: .paused, at: now)
    }

    /// The same track again after it played through: Repeat One reports the
    /// track as playing once more, and on iOS the playhead jumps back from
    /// the end. Ends the finished play and starts a new one.
    private mutating func restartIfLooped(_ track: PlayingTrack, position: TimeInterval?, at now: Date) -> [Event]? {
        guard scrobbled, let duration = track.durationSec, duration > Self.minimumDuration else { return nil }
        let length = Double(duration)
        let wallClock = accumulated + (playingSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        let playedThrough = playingSince != nil && wallClock >= length
        let jumpedBack = position.map { furthestPosition >= length - 15 && $0 + 30 < furthestPosition } ?? false
        guard playedThrough || jumpedBack else { return nil }

        var events = finish(at: now)
        begin(track, playing: true, position: position, at: now)
        events += announceIfNeeded()
        return events
    }

    /// `position` only moves the start time back. It doesn't count as played
    /// time until a later report confirms it.
    private mutating func begin(_ track: PlayingTrack, playing: Bool, position: TimeInterval? = nil, at now: Date) {
        current = track
        let offset = min(max(0, position ?? 0), track.durationSec.map(Double.init) ?? .infinity)
        startedAt = now.addingTimeInterval(-offset)
        accumulated = 0
        furthestPosition = 0
        playingSince = playing ? now : nil
        announced = false
        scrobbled = false
    }

    private mutating func pause(at now: Date) {
        if let since = playingSince {
            accumulated += max(0, now.timeIntervalSince(since))
        }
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
        current = nil
        return events
    }

    private mutating func announceIfNeeded() -> [Event] {
        guard let track = current, !announced, playingSince != nil, !track.isPodcast else { return [] }
        announced = true
        return [.nowPlaying(scrobble(for: track))]
    }

    private mutating func evaluate(at now: Date) -> [Event] {
        guard let track = current, !scrobbled, !track.isPodcast else { return [] }

        let wallClock = accumulated + (playingSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        let played = max(wallClock, furthestPosition)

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

    private func scrobble(for track: PlayingTrack) -> Scrobble {
        Scrobble(
            artist: track.artist, track: track.title, album: track.album, albumArtist: track.albumArtist,
            durationSec: track.durationSec, listenedAt: startedAt
        )
    }
}
