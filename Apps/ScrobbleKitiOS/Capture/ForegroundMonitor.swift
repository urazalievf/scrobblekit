import MediaPlayer
import ScrobbleCore

/// Real-time capture while the app is in the foreground, from the system
/// music player's notifications. iOS stops delivering them once the app is
/// suspended; the Recently Played poller covers that time.
@MainActor
final class ForegroundMonitor {
    var onEvent: ((PlaybackTracker.Event) -> Void)?
    var onChange: ((PlayingTrack?, Bool) -> Void)?

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var tracker = PlaybackTracker()
    private let store: PlaybackStateStore
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    /// Whether the play `onChange` reported has scrobbled. A play picked up
    /// again when the app comes back may have before it left.
    var playHasScrobbled: Bool { tracker.hasScrobbled }

    /// The play being followed, while it could still count: a Recently
    /// Played check holds it back rather than remember it as seen here.
    var playInProgress: Scrobble? { tracker.playInProgress }

    init(store: PlaybackStateStore = PlaybackStateStore()) {
        self.store = store
        // iOS may have killed the app while it was away: pick up the play it
        // was following, so coming back to it isn't counted a second time.
        store.restore(into: &tracker)
    }

    func start() {
        guard observers.isEmpty, MPMediaLibrary.authorizationStatus() == .authorized else { return }
        #if DEBUG
        // What the player reports on a device (0 default, 1 none, 2 one, 3 all).
        Log.capture.debug("Back in the foreground; the player's repeat mode is \(self.player.repeatMode.rawValue)")
        #endif
        player.beginGeneratingPlaybackNotifications()
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange,
                     .MPMusicPlayerControllerPlaybackStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        update()
    }

    /// iOS stops telling the app about the player once it's suspended, so
    /// the current play ends here (scrobbling it if it has played enough)
    /// and `start` begins afresh from whatever the player shows then. Kept
    /// open, a replay of the same track hours later would be missed, or a
    /// play that hadn't counted yet would get an hours-old start time. What
    /// plays meanwhile is Recently Played's job.
    func stop() {
        guard !observers.isEmpty else { return }
        emit(tracker.endCurrent(at: Date()))
        store.save(tracker)
        onChange?(nil, false)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player.endGeneratingPlaybackNotifications()
        timer?.invalidate()
        timer = nil
    }

    private func update() {
        let track = player.nowPlayingItem.flatMap(Self.track(from:))
        let state: PlayerState = switch player.playbackState {
        case .playing, .seekingForward, .seekingBackward: .playing
        case .stopped: .stopped
        default: .paused
        }
        tracker.repeatMode = Self.repeatMode(player.repeatMode)
        emit(tracker.handle(track: track, state: state, position: position, at: Date()))
        onChange?(tracker.currentTrack, tracker.isPlaying)
    }

    private func tick() {
        guard tracker.isPlaying else { return }
        emit(tracker.tick(position: position, at: Date()))
    }

    private var position: TimeInterval? {
        let time = player.currentPlaybackTime
        return time.isFinite && time >= 0 ? time : nil
    }

    private func emit(_ events: [PlaybackTracker.Event]) {
        events.forEach { onEvent?($0) }
    }

    /// `.default` is the player's own default, which may not be the Music
    /// app's setting: it's taken as Repeat off (see `PlaybackTracker.RepeatMode`).
    static func repeatMode(_ mode: MPMusicRepeatMode) -> PlaybackTracker.RepeatMode {
        switch mode {
        case .none: .off
        case .all: .all
        case .one: .one
        case .default: .off
        @unknown default: .off
        }
    }

    /// Radio tracks may have neither a persistent ID nor a store ID; they're
    /// identified by artist and title instead.
    static func track(from item: MPMediaItem) -> PlayingTrack? {
        guard let title = item.title, !title.isEmpty, let artist = item.artist, !artist.isEmpty else { return nil }
        let id: String
        if item.persistentID != 0 {
            id = "pid:\(item.persistentID)"
        } else if !item.playbackStoreID.isEmpty {
            id = "store:\(item.playbackStoreID)"
        } else {
            id = PlayingTrack.fallbackID(artist: artist, title: title)
        }
        return PlayingTrack(
            id: id, artist: artist, title: title,
            album: item.albumTitle.flatMap { $0.isEmpty ? nil : $0 },
            albumArtist: item.albumArtist.flatMap { $0.isEmpty ? nil : $0 },
            durationSec: item.playbackDuration > 0 ? Int(item.playbackDuration.rounded()) : nil,
            exactDuration: item.playbackDuration > 0 ? item.playbackDuration : nil,
            isPodcast: item.mediaType.contains(.podcast),
            playCount: item.playCount,
            lastPlayedDate: item.lastPlayedDate
        )
    }
}
