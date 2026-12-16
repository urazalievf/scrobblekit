import AppKit
import ScrobbleCore

/// Follows Music.app through its `com.apple.Music.playerInfo` distributed
/// notification, which it posts on every play, pause, stop and track change.
/// Nothing is polled. A 5-second timer only re-checks the scrobble threshold
/// while a track plays.
///
/// At launch, if Music is already playing, the current track is read once
/// with AppleScript (no notification arrives until something changes). The
/// same read runs after the Mac wakes.
@MainActor
final class MusicWatcher {
    static let notification = Notification.Name("com.apple.Music.playerInfo")
    nonisolated static let bundleID = "com.apple.Music"
    /// errAEEventNotPermitted: Automation access to Music is off.
    private nonisolated static let eventNotPermitted = -1743

    private var tracker = PlaybackTracker()
    private var observer: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var quitObserver: NSObjectProtocol?
    private var timer: Timer?
    private let onEvent: (PlaybackTracker.Event) -> Void
    private let onChange: (PlayingTrack?, Bool) -> Void
    private let onAutomationAllowed: (Bool) -> Void

    /// `onAutomationAllowed` gets the outcome of each current-track read:
    /// false when Music refused it because Automation access is off.
    init(
        onEvent: @escaping (PlaybackTracker.Event) -> Void,
        onChange: @escaping (PlayingTrack?, Bool) -> Void,
        onAutomationAllowed: @escaping (Bool) -> Void
    ) {
        self.onEvent = onEvent
        self.onChange = onChange
        self.onAutomationAllowed = onAutomationAllowed

        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.notification, object: nil, queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo ?? [:]
            MainActor.assumeIsolated { self?.handle(info) }
        }
        // Music can't play while the Mac sleeps, but its "Paused" notice can
        // arrive after wake, or not at all. Stop the clock so the sleep isn't
        // counted as listening; the next notification resumes it.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pauseForSleep() }
        }
        // Music can play on after wake without a notice, and the clock
        // stopped for the sleep would stay stopped: the play would never
        // count. Read what Music is doing, as at launch.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readAfterWake() }
        }
        // Music can crash or be force-quit mid-track without a "Stopped"
        // notice. End the play then, or the clock keeps running with Music
        // gone: the track would scrobble, then restart every track length.
        quitObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated { self?.endPlay() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        readCurrentTrack()
    }

    deinit {
        timer?.invalidate()
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        for observer in [sleepObserver, wakeObserver, quitObserver].compactMap({ $0 }) {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private static var isMusicRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Only when a play was followed at sleep: otherwise Music's next
    /// notice says all there is to know.
    private func readAfterWake() {
        guard let followed = tracker.currentTrack else { return }
        read(afterWakeFollowing: followed)
    }

    private func pauseForSleep() {
        apply(tracker.pauseClock(at: Date()))
        onChange(tracker.currentTrack, tracker.isPlaying)
    }

    /// Music quit, or stopped while the Mac slept, without a "Stopped" notice.
    private func endPlay() {
        apply(tracker.handle(track: nil, state: .stopped, at: Date()))
        onChange(tracker.currentTrack, tracker.isPlaying)
    }

    private func handle(_ info: [AnyHashable: Any]) {
        let (track, state) = Self.parse(info)
        apply(tracker.handle(track: track, state: state, at: Date()))
        onChange(tracker.currentTrack, tracker.isPlaying)
    }

    private func tick() {
        guard tracker.isPlaying else { return }
        apply(tracker.tick(at: Date()))
    }

    private func apply(_ events: [PlaybackTracker.Event]) {
        events.forEach(onEvent)
    }

    /// Reads Music.app's playerInfo keys: Name, Artist, Album, Album Artist,
    /// Player State, Total Time (ms), Store URL and Persistent ID.
    static func parse(_ info: [AnyHashable: Any]) -> (PlayingTrack?, PlayerState) {
        let state: PlayerState = switch info["Player State"] as? String {
        case "Playing": .playing
        case "Paused": .paused
        default: .stopped
        }
        guard let title = info["Name"] as? String, !title.isEmpty,
              let artist = info["Artist"] as? String, !artist.isEmpty
        else { return (nil, state) }

        let totalMs = (info["Total Time"] as? NSNumber)?.doubleValue ?? 0
        let id = persistentID(info) ?? storeID(info) ?? PlayingTrack.fallbackID(artist: artist, title: title)
        let track = PlayingTrack(
            id: id, artist: artist, title: title,
            album: (info["Album"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            albumArtist: (info["Album Artist"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            durationSec: totalMs > 0 ? Int((totalMs / 1000).rounded()) : nil,
            exactDuration: totalMs > 0 ? totalMs / 1000 : nil
        )
        return (track, state)
    }

    /// A signed number in the notification; see `MusicPersistentID`.
    private static func persistentID(_ info: [AnyHashable: Any]) -> String? {
        for key in ["Persistent ID", "PersistentID"] {
            if let value = info[key] as? NSNumber, let id = MusicPersistentID.key(number: value.int64Value) { return id }
            if let value = info[key] as? String, !value.isEmpty {
                return value.count == 16
                    ? MusicPersistentID.key(hex: value)
                    : Int64(value).flatMap(MusicPersistentID.key(number:)) ?? MusicPersistentID.key(hex: value)
            }
        }
        return nil
    }

    /// The `i=` parameter of a Store URL such as `itms://itunes.com/album?p=…&i=…`.
    private static func storeID(_ info: [AnyHashable: Any]) -> String? {
        guard let string = info["Store URL"] as? String,
              let item = URLComponents(string: string)?.queryItems?.first(where: { $0.name == "i" })?.value,
              !item.isEmpty
        else { return nil }
        return "store:\(item)"
    }

    // MARK: Launch-time read

    /// Runs at launch, and again when Automation access was off and may
    /// have been turned on since. Does nothing while a track is followed.
    func readCurrentTrack() {
        read(afterWakeFollowing: nil)
    }

    /// - Parameter followed: after wake, the track followed when the read
    ///   began; nil for the launch-time read.
    private func read(afterWakeFollowing followed: PlayingTrack?) {
        guard Self.isMusicRunning else { return }
        Task.detached(priority: .utility) {
            let (snapshot, errorNumber) = Self.currentTrackViaAppleScript()
            await MainActor.run { self.applyRead(snapshot, errorNumber: errorNumber, afterWakeFollowing: followed) }
        }
    }

    private func applyRead(_ snapshot: Snapshot?, errorNumber: Int?, afterWakeFollowing followed: PlayingTrack?) {
        if let errorNumber {
            Log.capture.error("Couldn't read Music's current track (AppleScript error \(errorNumber, privacy: .public))")
            // Without Automation access the track playing at launch goes
            // untracked until Music posts its next notice; say so in General.
            if errorNumber == Self.eventNotPermitted { onAutomationAllowed(false) }
            return
        }
        onAutomationAllowed(true)
        if let followed {
            applyAfterWake(snapshot, followed: followed)
        } else if let snapshot {
            applySnapshot(snapshot)
        }
    }

    private struct Snapshot: Sendable {
        let title, artist, album, albumArtist, persistentID: String
        let duration, position: Double
        let playing: Bool
    }

    /// AppleScript gives the persistent ID as hex; the notifications that
    /// follow give it as a number. Both must name the same track.
    private static func track(from snapshot: Snapshot) -> PlayingTrack {
        PlayingTrack(
            id: MusicPersistentID.key(hex: snapshot.persistentID)
                ?? PlayingTrack.fallbackID(artist: snapshot.artist, title: snapshot.title),
            artist: snapshot.artist, title: snapshot.title,
            album: snapshot.album.isEmpty ? nil : snapshot.album,
            albumArtist: snapshot.albumArtist.isEmpty ? nil : snapshot.albumArtist,
            durationSec: snapshot.duration > 0 ? Int(snapshot.duration.rounded()) : nil,
            exactDuration: snapshot.duration > 0 ? snapshot.duration : nil
        )
    }

    private func applySnapshot(_ snapshot: Snapshot) {
        guard tracker.currentTrack == nil else { return } // a notification got there first
        // Music quit while the script ran: nothing would end this play.
        guard Self.isMusicRunning else { return }
        let track = Self.track(from: snapshot)
        // Started `position` seconds ago, as far as we can tell.
        let started = Date().addingTimeInterval(-snapshot.position)
        apply(tracker.handle(track: track, state: snapshot.playing ? .playing : .paused, at: started))
        // Shown before the position tick, which scrobbles a track already
        // past its threshold: that scrobble must find it as now playing.
        onChange(tracker.currentTrack, tracker.isPlaying)
        apply(tracker.tick(position: snapshot.position, at: Date()))
    }

    /// After wake: the same track goes on from where the clock stopped for
    /// the sleep (playing or paused, as Music says). A different track, or
    /// Music stopped, ends that play; a different track then starts as at
    /// launch. Nothing changes if a notice since wake has said what Music
    /// is doing (the track is playing again, or another track or none is
    /// followed now): the read may have run before that notice.
    private func applyAfterWake(_ snapshot: Snapshot?, followed: PlayingTrack) {
        guard !tracker.isPlaying, tracker.currentTrack == followed else { return }
        if let snapshot, let current = tracker.currentTrack {
            let track = Self.track(from: snapshot)
            if track.id == current.id && track.artist == current.artist && track.title == current.title {
                apply(tracker.handle(track: current, state: snapshot.playing ? .playing : .paused, at: Date()))
                onChange(tracker.currentTrack, tracker.isPlaying)
                return
            }
        }
        if tracker.currentTrack != nil { endPlay() }
        if let snapshot { applySnapshot(snapshot) }
    }

    /// Runs off the main thread: the first call can wait on the Automation
    /// permission prompt. No snapshot and no error: Music is stopped.
    private nonisolated static func currentTrackViaAppleScript() -> (Snapshot?, errorNumber: Int?) {
        let source = """
        tell application "Music"
            if player state is stopped then return {}
            set t to current track
            return {name of t, artist of t, album of t, album artist of t, persistent ID of t, ¬
                duration of t, player position, (player state as text)}
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error) else {
            return (nil, (error?[NSAppleScript.errorNumber] as? Int) ?? 0)
        }
        guard result.numberOfItems == 8 else { return (nil, nil) }
        func string(_ index: Int) -> String { result.atIndex(index)?.stringValue ?? "" }
        func number(_ index: Int) -> Double { result.atIndex(index)?.doubleValue ?? 0 }
        let snapshot = Snapshot(
            title: string(1), artist: string(2), album: string(3), albumArtist: string(4), persistentID: string(5),
            duration: number(6), position: number(7), playing: string(8) == "playing"
        )
        return (snapshot, nil)
    }
}
