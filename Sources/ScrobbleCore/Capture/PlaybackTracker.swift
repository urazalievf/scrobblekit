import Foundation

/// The track a player reports, reduced to what scrobbling needs.
public struct PlayingTrack: Sendable, Equatable, Codable {
    /// Stable per track: a persistent or store ID, or `fallbackID` when the
    /// player gives neither (Apple Music Radio).
    public var id: String
    public var artist: String
    public var title: String
    public var album: String?
    public var albumArtist: String?
    public var durationSec: Int?
    /// The player's length before it's rounded to `durationSec`. Last.fm
    /// counts a track longer than 30 seconds, so 30.2 s counts although it
    /// rounds to 30.
    public var exactDuration: TimeInterval?
    public var isPodcast: Bool
    /// How many times the library says the song has played to its end, and
    /// when it last did, as they were when the player reported the song. Nil
    /// when the player gives neither (the Mac app, songs that aren't in the
    /// library).
    public var playCount: Int?
    public var lastPlayedDate: Date?

    public init(
        id: String, artist: String, title: String, album: String? = nil, albumArtist: String? = nil,
        durationSec: Int? = nil, exactDuration: TimeInterval? = nil, isPodcast: Bool = false,
        playCount: Int? = nil, lastPlayedDate: Date? = nil
    ) {
        self.id = id
        self.artist = artist
        self.title = title
        self.album = album
        self.albumArtist = albumArtist
        self.durationSec = durationSec
        self.exactDuration = exactDuration
        self.isPodcast = isPodcast
        self.playCount = playCount
        self.lastPlayedDate = lastPlayedDate
    }

    /// How long the track is: the unrounded length when the player gave one.
    var length: TimeInterval? {
        if let exactDuration, exactDuration > 0 { return exactDuration }
        return durationSec.map(Double.init)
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
    /// Without a position, a "playing" notice this close to the track's
    /// length is the track playing again: Music's length can be rounded up,
    /// so its Repeat One notice may come before the clock reaches it.
    static let repeatNoticeTolerance: TimeInterval = 10
    /// Slack for `hasLooped`: the position a play was left at can be a tick
    /// (5 seconds) old.
    static let repeatAwayTolerance: TimeInterval = 10

    /// A play's progress, as `begin` needs it to pick up a play that ended
    /// (`endCurrent`) and turns out to be still going. Saved across a
    /// relaunch (`snapshot(at:)`, `restore(_:at:)`) so a play the system
    /// killed the app during isn't counted again.
    public struct Snapshot: Sendable, Equatable, Codable {
        var track: PlayingTrack
        var startedAt: Date
        var accumulated: TimeInterval
        var positionBase: TimeInterval
        /// The last position reported before it ended.
        var playhead: TimeInterval?
        var furthestPosition: TimeInterval
        var scrobbled: Bool
        var endedAt: Date
        var wasPlaying: Bool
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
    private var lastEnded: Snapshot?

    public init() {}

    /// The play being followed, or the one that ended last, as of `now`; nil
    /// when there's none. Save it when the app goes away.
    public func snapshot(at now: Date) -> Snapshot? {
        guard let track = current else { return lastEnded }
        return Snapshot(
            track: track, startedAt: startedAt, accumulated: wallClock(at: now), positionBase: positionBase,
            playhead: playhead, furthestPosition: furthestPosition, scrobbled: scrobbled, endedAt: now,
            wasPlaying: playingSince != nil
        )
    }

    /// Takes up a saved play as one that just ended, so the same track
    /// reported again (paused, or playing on) carries on from its progress
    /// rather than starting over. One that ended `SeenLivePlays.period` ago
    /// or more is dropped.
    public mutating func restore(_ snapshot: Snapshot, at now: Date) {
        guard current == nil, now.timeIntervalSince(snapshot.endedAt) < SeenLivePlays.period else { return }
        lastEnded = snapshot
    }

    public var currentTrack: PlayingTrack? { current }
    public var isPlaying: Bool { playingSince != nil }
    /// Whether the current play has scrobbled. One picked up again (see
    /// `begin`) may have done so before this report.
    public var hasScrobbled: Bool { current != nil && scrobbled }
    /// How the player repeats, as far as the app can tell. A setting the
    /// player won't say (iOS can report its default mode rather than the
    /// Music app's) is taken as `.off`: a missed Repeat One loop costs less
    /// than a play counted twice.
    public enum RepeatMode: Sendable, CaseIterable {
        case off, all, one
    }

    /// The player's repeat setting, for telling a play picked up again (see
    /// `begin`) from a later Repeat One loop of it.
    public var repeatMode = RepeatMode.off

    /// The current play, if it has been seen playing and hasn't counted yet
    /// but still could. A Recently Played check that lists it holds it
    /// back (`RecentPlaysSync.run(playingHere:)`): if the app then stops
    /// following it (`.abandoned`), a later check stores it.
    public var playInProgress: Scrobble? {
        guard let track = current, announced, !scrobbled, Self.canCount(track) else { return nil }
        return scrobble(for: track)
    }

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
    /// `.finished`. One that is playing and could still count gets
    /// `.abandoned`; one paused here isn't playing on, so there's nothing to
    /// catch. For when the app stops hearing about the player (iOS suspends
    /// it): what plays meanwhile is Recently Played's job. The next report
    /// starts a new play, unless it's this one, still going or resumed (see
    /// `begin`), which carries on.
    public mutating func endCurrent(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        let wasPlaying = playingSince != nil
        var events = finish(at: now)
        if wasPlaying, announced, !scrobbled, Self.canCount(track) {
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
    /// seconds. Without a position (the Mac), wall-clock time within
    /// `repeatNoticeTolerance` of the track's length counts only when the
    /// player has just said it's playing (`notified`) while it was playing.
    /// The timer alone can't tell a repeat from scrubbing back, or from a
    /// player that quit without saying so, and would restart the play every
    /// track length.
    private mutating func restartIfLooped(
        _ track: PlayingTrack, position: TimeInterval?, notified: Bool, at now: Date
    ) -> [Event]? {
        guard scrobbled, let length = track.length, length > Double(Self.minimumDuration) else { return nil }
        let reachedEnd = furthestPosition >= length - 15 || wallClock(at: now) >= length
        let looped = if let position {
            reachedEnd && position < Self.restartWindow && position + Self.restartWindow < furthestPosition
        } else {
            notified && playingSince != nil && wallClock(at: now) >= length - Self.repeatNoticeTolerance
        }
        guard looped else { return nil }

        var events = finish(at: now)
        // A new play, never the one that just ended picked up again: that
        // one's playhead may be behind `position` (scrubbed back before the
        // clock reached the length), and carrying it over would restart it
        // again at every report until the playhead passed `restartWindow`.
        lastEnded = nil
        begin(track, playing: true, position: position, at: now)
        events += announceIfNeeded()
        return events
    }

    /// `position` only moves the start time back. It doesn't count as played
    /// time until a later report confirms it.
    ///
    /// The same track as the play that just ended, at or past where that
    /// play's playhead was, is that play still going: the iPhone app came
    /// back from the background, whether the song played on or sat paused
    /// meanwhile. It keeps its start time, its played time and whether it
    /// has counted, so it isn't scrobbled a second time; if it's playing,
    /// the playhead counts as reached. A playhead further back is the song
    /// playing again, and so is a later Repeat One loop (`hasLooped`) or any
    /// playhead once the library has counted that play (`hasFinished`).
    private mutating func begin(_ track: PlayingTrack, playing: Bool, position: TimeInterval? = nil, at now: Date) {
        current = track
        startedAt = now.addingTimeInterval(-Self.offset(position ?? 0, in: track))
        accumulated = 0
        positionBase = 0
        scrobbled = false
        furthestPosition = 0
        if let position, let ended = lastEnded, Self.isSameTrack(ended.track, track),
           let left = ended.playhead, position >= left, !Self.hasFinished(ended, now: track),
           !hasLooped(ended, from: left, to: position, playing: playing, at: now) {
            startedAt = ended.startedAt
            accumulated = ended.accumulated
            positionBase = ended.positionBase
            scrobbled = ended.scrobbled
            furthestPosition = playing ? max(ended.furthestPosition, position) : ended.furthestPosition
        }
        lastEnded = nil
        playhead = position
        playingSince = playing ? now : nil
        announced = false
    }

    /// Whether the library shows that a play that ended here went on to the
    /// end of the song, so the song playing now is a replay. It takes a
    /// higher play count and a last played date after the app left. The
    /// count alone can be the play before it, counted late.
    private static func hasFinished(_ ended: Snapshot, now track: PlayingTrack) -> Bool {
        guard let before = ended.track.playCount, let count = track.playCount,
              let lastPlayed = track.lastPlayedDate else {
            return false
        }
        return count > before && lastPlayed > ended.endedAt
    }

    /// Whether the song playing now, at `position`, is a later Repeat One
    /// loop of a play that ended while playing at `left`: playing on since,
    /// it would have reached the end and come round to `position` or
    /// further. Back in the same loop, or paused (it may have been paused in
    /// the same loop), it's the same play.
    private func hasLooped(
        _ ended: Snapshot, from left: TimeInterval, to position: TimeInterval, playing: Bool, at now: Date
    ) -> Bool {
        guard repeatMode == .one, playing, ended.wasPlaying,
              let duration = ended.track.durationSec, duration > 0 else {
            return false
        }
        let nextLoopPosition = left + now.timeIntervalSince(ended.endedAt) - Double(duration)
        return position <= nextLoopPosition + Self.repeatAwayTolerance
    }

    private mutating func pause(at now: Date) {
        accumulated = wallClock(at: now)
        playingSince = nil
    }

    private mutating func finish(at now: Date) -> [Event] {
        guard let track = current else { return [] }
        let wasPlaying = playingSince != nil
        pause(at: now)
        var events = evaluate(at: now)
        if scrobbled {
            var played = scrobble(for: track)
            played.playedSec = Int(accumulated.rounded())
            events.append(.finished(played))
        }
        lastEnded = Snapshot(
            track: track, startedAt: startedAt, accumulated: accumulated, positionBase: positionBase,
            playhead: playhead, furthestPosition: furthestPosition, scrobbled: scrobbled, endedAt: now,
            wasPlaying: wasPlaying
        )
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
        if let length = track.length, length > 0 {
            guard length > Double(Self.minimumDuration) else { return [] }
            required = min(length / 2, Self.maximumRequiredPlay)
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
        guard let length = track.length, length > 0 else { return true }
        return length > Double(minimumDuration)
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
