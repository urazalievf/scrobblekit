import MediaPlayer
import MusicKit
import ScrobbleCore
import SwiftData
import SwiftUI
import UIKit

/// Owns the iPhone app's runtime: database, queue, the three capture layers
/// and logins. Background tasks and the Shortcuts intent call `sync()`.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let container: ModelContainer
    let queue: ScrobbleQueue
    /// The Last.fm key in use (the user's own, or one built in from .env) and the login.
    let lastfm: LastFMAccount
    let listenbrainzAuth: ListenBrainzAuth

    private(set) var nowPlaying: PlayingTrack?
    private(set) var isPlaying = false
    private(set) var nowPlayingReleaseMBID: String?
    private(set) var nowPlayingScrobbled = false
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    private(set) var listenbrainzUser: String?
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    /// iOS asks for Apple Music access once: after a no only Settings can
    /// allow it, and when it's restricted not even that.
    private(set) var musicAccess: MusicAuthorization.Status
    /// Whether iOS runs the app's background tasks at all.
    private(set) var backgroundRefresh = UIBackgroundRefreshStatus.available
    /// Low Power Mode pauses background refresh while it's on.
    private(set) var lowPowerMode = false

    /// The last Recently Played check couldn't read ListenBrainz to skip
    /// plays other devices sent. Plays still count: they wait for it for a
    /// while, then are stored without it (`RecentPlaysSync`).
    private(set) var listenbrainzUnreachable = false
    /// Why the last Recently Played check failed, if it did
    /// (`OtherDevicesErrorLine`). The check is how plays are caught while the
    /// app is away, so this shows whatever "Ignore other devices" is set to.
    private(set) var recentlyPlayedError: String?

    /// On by default. See SettingsView for what it does on iPhone.
    var ignoreOtherDevices: Bool {
        didSet { defaults.set(ignoreOtherDevices, forKey: Keys.ignoreOtherDevices) }
    }

    @ObservationIgnored private let resolver: MBIDResolver
    @ObservationIgnored private let monitor: ForegroundMonitor
    /// 4 pages = the last 120 tracks: background checks can be hours apart.
    @ObservationIgnored private let poller: RecentPlaysPoller
    @ObservationIgnored private let recentSync: RecentPlaysSync
    /// Plays the foreground monitor saw start in the last few hours, so a
    /// Recently Played check doesn't store them a second time. Saved after
    /// every change and read back at launch: iOS may kill the app while it's
    /// away, and a background check may run in a launch of its own.
    @ObservationIgnored private var seenLive: SeenLivePlays
    @ObservationIgnored private let seenLiveStore: PlaybackStateStore
    /// The sync under way. Every caller joins it rather than starting another.
    @ObservationIgnored private var syncTask: Task<FlushReport, Never>?
    /// The user asked for this sync (Sync, pull to refresh, the Sync
    /// intent), or joined it: its next send also takes plays waiting only on
    /// the network, without waiting for their backoff (see `send`).
    @ObservationIgnored private var retryWaitsInSync = false
    @ObservationIgnored private let listenbrainzClient = ListenBrainzClient()
    /// Where the app's own settings and the queue's and Recently Played's
    /// state live: apart from the real app's in a preview run.
    @ObservationIgnored private let defaults: UserDefaults
    /// A debug preview run (`PreviewMode`): its plays and logins are made
    /// up, so it sends nothing and reads nothing of the iPhone's own.
    @ObservationIgnored private let isPreview: Bool

    private enum Keys {
        static let ignoreOtherDevices = "ignoreOtherDevices"
        static let lastSync = "lastSync"
    }

    private init() {
        #if DEBUG
        let preview = PreviewMode.isOn
        let keychain = preview ? PreviewKeychain.fromLaunchArguments() : KeychainStore()
        let defaults = preview ? PreviewMode.defaults() : .standard
        #else
        let preview = false
        let keychain = KeychainStore()
        let defaults = UserDefaults.standard
        #endif
        isPreview = preview
        self.defaults = defaults
        do {
            #if DEBUG
            container = preview
                ? try ModelContainer(for: ScrobbleRecord.self, MBIDCache.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                : try ModelContainer(for: ScrobbleRecord.self, MBIDCache.self)
            #else
            container = try ModelContainer(for: ScrobbleRecord.self, MBIDCache.self)
            #endif
        } catch {
            fatalError("Couldn't open the scrobble database: \(error)")
        }
        #if DEBUG
        if preview, SamplePlays.isRequested { SamplePlays.seed(into: container.mainContext, source: .foreground) }
        #endif
        seenLiveStore = PlaybackStateStore(defaults: defaults)
        monitor = ForegroundMonitor(store: seenLiveStore)
        poller = RecentPlaysPoller(pages: 4, defaults: defaults)
        defaults.register(defaults: [Keys.ignoreOtherDevices: true])
        ignoreOtherDevices = defaults.bool(forKey: Keys.ignoreOtherDevices)
        lastSync = defaults.object(forKey: Keys.lastSync) as? Date
        seenLive = seenLiveStore.seenLivePlays()

        // Filled into Info.plist at build time from .env by scripts/inject-lastfm-keys.sh.
        lastfm = LastFMAccount(builtIn: LastFMAPIKeys.builtIn(info: Bundle.main.infoDictionary), keychain: keychain)
        let lastfmSessions = LastFMSessionStore(keychain: keychain)
        let listenbrainzAuth = ListenBrainzAuth(keychain: keychain)
        self.listenbrainzAuth = listenbrainzAuth

        resolver = MBIDResolver(modelContainer: container, client: MusicBrainzClient())
        queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: lastfm.client,
            listenbrainz: ListenBrainzClient(),
            resolver: resolver,
            credentials: {
                Credentials(
                    lastfmSessionKey: lastfmSessions.sessionKey, lastfmSessionAPIKey: lastfmSessions.apiKey,
                    listenbrainzToken: listenbrainzAuth.token
                )
            },
            defaults: defaults
        )

        recentSync = RecentPlaysSync(poller: poller, queue: queue)
        listenbrainzUnreachable = recentSync.listenbrainzFailingSince != nil
        listenbrainzUser = listenbrainzAuth.username
        // A preview doesn't ask for access, and shows it allowed.
        musicAccess = preview ? .authorized : MusicAuthorization.currentStatus
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        refreshCounts()

        monitor.onEvent = { [weak self] event in self?.handle(event) }
        monitor.onChange = { [weak self] track, playing in self?.trackChanged(track, playing: playing) }
        #if DEBUG
        if preview, SamplePlays.isRequested {
            // A made-up track playing and a recent sync too, for screenshots.
            nowPlaying = SamplePlays.nowPlaying
            isPlaying = true
            lastSync = Date().addingTimeInterval(-60)
        }
        #endif
    }

    var lastfmUser: String? { lastfm.username }

    /// The services plays go to now: the ones logged in or connected.
    var connectedServices: Set<ServiceKind> {
        var services: Set<ServiceKind> = []
        if lastfmUser != nil { services.insert(.lastfm) }
        if listenbrainzUser != nil { services.insert(.listenbrainz) }
        return services
    }

    var musicAuthorized: Bool { musicAccess == .authorized }

    var lastfmStatus: AccountStatus {
        AccountStatus.lastFM(user: lastfm.username, hasKey: lastfm.keys != nil, state: queue.status.lastfm)
    }

    var listenbrainzStatus: AccountStatus {
        AccountStatus.listenBrainz(user: listenbrainzUser, state: queue.status.listenbrainz)
    }

    var summary: StatusSummary { summary(failed: failedCount) }

    /// True when failed plays are the headline (nothing more urgent is
    /// wrong), so the status card offers to retry them. The failed count only
    /// changes the summary when it's the headline.
    var failuresLead: Bool {
        failedCount > 0 && summary != summary(failed: 0)
    }

    /// Without Apple Music access nothing new can be caught, so that comes
    /// before anything about the accounts.
    private func summary(failed: Int) -> StatusSummary {
        if let headline = musicAccess.headline {
            return StatusSummary(level: .problem, headline: headline)
        }
        return StatusSummary.make(
            status: queue.status,
            lastfmConnected: lastfmUser != nil,
            listenbrainzConnected: listenbrainzUser != nil,
            pending: pendingCount,
            failed: failed
        )
    }

    // MARK: Lifecycle

    func becameActive() {
        // A preview follows no player and keeps its made-up access.
        guard !isPreview else { return }
        refreshPermissions()
        monitor.start()
        startSync()
    }

    /// The user may have changed these in Settings, or turned on Low Power
    /// Mode, while the app was away.
    private func refreshPermissions() {
        musicAccess = MusicAuthorization.currentStatus
        backgroundRefresh = UIApplication.shared.backgroundRefreshStatus
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func enteredBackground() {
        // Ends the current play, which can scrobble it now; `handle` asks
        // iOS for time to save and send that.
        monitor.stop()
        if let syncTask { finishInBackground("Sync", syncTask) }
        if !isPreview { BackgroundTaskScheduler.scheduleAll() }
    }

    /// Shows iOS's prompt. Only does something while iOS hasn't asked yet;
    /// after that the views offer Settings instead.
    func requestMusicAccess() async {
        guard !isPreview else { return }
        _ = await MusicAuthorization.request()
        _ = await withCheckedContinuation { continuation in
            MPMediaLibrary.requestAuthorization { continuation.resume(returning: $0) }
        }
        musicAccess = MusicAuthorization.currentStatus
        monitor.start()
    }

    // MARK: Capture

    private func trackChanged(_ track: PlayingTrack?, playing: Bool) {
        if track?.id != nowPlaying?.id {
            nowPlayingReleaseMBID = nil
            nowPlayingScrobbled = monitor.playHasScrobbled
        }
        nowPlaying = track
        isPlaying = playing
    }

    private func handle(_ event: PlaybackTracker.Event) {
        // A play counting or ending leaves the list as it was: it's saved
        // only when it changed, not three times a track.
        if seenLive.note(event) { seenLiveStore.save(seenLive) }
        switch event {
        case .nowPlaying(let scrobble):
            Task {
                if !isPreview { await queue.sendNowPlaying(scrobble) }
                let lookup = try? await resolver.resolve(
                    artist: scrobble.artist, track: scrobble.track, album: scrobble.album,
                    durationSec: scrobble.durationSec
                )
                if nowPlaying?.title == scrobble.track {
                    nowPlayingReleaseMBID = lookup?.match?.releaseMBID
                }
            }
        case .scrobble(let scrobble):
            if nowPlaying?.title == scrobble.track { nowPlayingScrobbled = true }
            // Left before it counted, then picked up again: a background
            // check may have stored it meanwhile.
            guard !seenLive.wasStoredWhileAway(scrobble, context: container.mainContext) else { return }
            finishInBackground("Save a scrobble", Task {
                do {
                    try await queue.enqueue(scrobble, source: .foreground)
                } catch {
                    Log.queue.error("Couldn't store a scrobble: \(error.localizedDescription, privacy: .public)")
                }
                await flush()
            })
        case .finished(let scrobble):
            // The play that scrobbled is over. If the same track goes on
            // (Repeat One), that's a new play that hasn't counted yet, and
            // `trackChanged` doesn't reset this because the ID is the same.
            if nowPlaying?.title == scrobble.track && nowPlaying?.artist == scrobble.artist {
                nowPlayingScrobbled = false
            }
            // ListenBrainz gets the play now, with how long it played.
            queue.recordPlayedTime(scrobble)
            finishInBackground("Send a scrobble", Task { await flush() })
        case .abandoned:
            // The app left before it counted. `seenLive` drops it, so a
            // Recently Played check catches it if it plays on.
            break
        }
    }

    /// Checks Recently Played and sends everything due, joining a sync
    /// already under way so the caller gets its result. Called from
    /// pull-to-refresh, the Sync button and SyncNowIntent: the user asked,
    /// so plays waiting only on the network go now too.
    @discardableResult
    func sync() async -> FlushReport {
        let task = startSync(retryingWaits: true)
        guard UIApplication.shared.applicationState == .background else { return await task.value }
        // In the background a caller is cancelled when iOS's time for it is
        // up (a Shortcut that ran too long); the sync stops with it.
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The sync under way, or a new one. Background tasks keep it to cancel
    /// it when iOS's time is up.
    ///
    /// In the foreground Recently Played comes first, with MusicBrainz
    /// lookups, then everything is sent. In the background (a background
    /// task, or a Shortcut while the app isn't open) iOS may stop the app any
    /// second: what's already waiting goes first, Recently Played is checked
    /// without lookups, then the new plays go too, and each step only starts
    /// if the run wasn't cancelled.
    ///
    /// `retryingWaits` is for the user's own sync (`sync`); the automatic
    /// ones (opening the app, background tasks) leave plays waiting on the
    /// network to their backoff.
    @discardableResult
    func startSync(retryingWaits: Bool = false) -> Task<FlushReport, Never> {
        // A preview's plays are made up: nothing is sent, and Recently
        // Played isn't read into them, which would mark real plays as seen.
        guard !isPreview else { return Task { FlushReport() } }
        if retryingWaits { retryWaitsInSync = true }
        if let syncTask { return syncTask }
        let inBackground = UIApplication.shared.applicationState == .background
        isSyncing = true
        let task = Task {
            var report = FlushReport()
            if inBackground {
                report = await send()
                // iOS gives a background run about 30 seconds, too few for
                // MusicBrainz lookups at one a second: those plays go out
                // without a MusicBrainz ID.
                if !Task.isCancelled { await pollRecentlyPlayed(resolvingMBIDs: false) }
            } else {
                await pollRecentlyPlayed(resolvingMBIDs: true)
            }
            if !Task.isCancelled { report.add(await send()) }
            // The user asked while that send ran: once more, retrying waits.
            if retryWaitsInSync, !Task.isCancelled { report.add(await send()) }
            retryWaitsInSync = false
            refreshCounts()
            if !Task.isCancelled {
                lastSync = Date()
                defaults.set(lastSync, forKey: Keys.lastSync)
            }
            syncTask = nil
            isSyncing = false
            return report
        }
        syncTask = task
        return task
    }

    /// One send in a sync. When the user asked for the sync, plays waiting
    /// only on the network go too, rather than when their backoff ends:
    /// right after the connection is back, nothing may be due yet.
    private func send() async -> FlushReport {
        let retrying = retryWaitsInSync
        retryWaitsInSync = false
        return await flushQueue(retryingWaits: retrying)
    }

    private func flush() async {
        await flushQueue()
        refreshCounts()
    }

    /// Every send goes through here, so a preview run sends nothing whatever
    /// asks for it.
    @discardableResult
    private func flushQueue(retryingWaits: Bool = false) async -> FlushReport {
        guard !isPreview else { return FlushReport() }
        return await queue.flush(retryingWaits: retryingWaits)
    }

    private func pollRecentlyPlayed(resolvingMBIDs: Bool) async {
        // No check without access, so no failure to show: the access row
        // says what to do.
        guard musicAuthorized else {
            recentlyPlayedError = nil
            return
        }
        do {
            // Plays another device already scrobbled show up in the user's
            // ListenBrainz history; with "Ignore other devices" on, skip those.
            // Plays seen live here, or deleted, are skipped too. The play
            // still being followed waits until it counts or the app leaves it.
            seenLive.trim()
            _ = try await recentSync.run(
                listenbrainzUser: listenbrainzUser, checkListenBrainz: ignoreOtherDevices,
                skipping: seenLive.plays + queue.recentlyDeleted(), playingHere: monitor.playInProgress,
                resolvingMBIDs: resolvingMBIDs
            )
            recentlyPlayedError = nil
        } catch {
            // A run iOS stopped when its time ran out is cancelled, not a
            // failure, though its request may end in `URLError.cancelled`.
            if !Task.isCancelled && !(error is CancellationError) {
                recentlyPlayedError = OtherDevicesErrorLine.text(for: error, retry: .iPhone)
            }
            Log.capture.error("Recently Played poll failed: \(error.localizedDescription, privacy: .public)")
        }
        listenbrainzUnreachable = recentSync.listenbrainzFailingSince != nil
    }

    /// Asks iOS for time to finish `work` if the app leaves the screen before
    /// it's done, and cancels it when that time runs out. Without this iOS can
    /// suspend the app before a play is saved or sent.
    private func finishInBackground<Result>(_ name: String, _ work: Task<Result, Never>) {
        let time = BackgroundTime()
        time.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            work.cancel()
            time.end()
        }
        Task {
            _ = await work.value
            time.end()
        }
    }

    func refreshCounts() {
        pendingCount = queue.pendingCount()
        failedCount = queue.failedCount()
    }

    /// Plays saved here that some service hasn't had yet (see
    /// `ScrobbleQueue.unsentCount`), connected or not.
    func unsentCount() -> Int {
        queue.unsentCount()
    }

    func retry(_ record: ScrobbleRecord) {
        queue.retryNow(record)
        Task { await flush() }
    }

    /// Gives every failed play another try, whatever day it's on, then syncs.
    func retryFailed() async {
        let failed = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.permanentlyFailed == true })
        for record in (try? container.mainContext.fetch(failed)) ?? [] {
            queue.retryNow(record)
        }
        refreshCounts()
        await sync()
    }

    func delete(_ record: ScrobbleRecord) {
        queue.delete(record)
        refreshCounts()
    }

    // MARK: Accounts

    /// Finishes the Last.fm web login from its `scrobblekit://lastfm-callback` redirect.
    func completeLastFMLogin(callbackURL: URL) async throws {
        let client = lastfm.client
        do {
            try await lastfm.completeLogin(callbackURL: callbackURL)
        } catch {
            if let client { queue.lastfmLoginFailed(error, client: client) }
            throw error
        }
        queue.credentialsChanged(.lastfm)
        await flush()
    }

    /// Checks the user's own key with Last.fm, keeps it, and starts using it.
    func saveLastFMKey(apiKey: String, sharedSecret: String) async throws {
        try await lastfm.verifyAndSaveOwnKey(apiKey: apiKey, sharedSecret: sharedSecret)
        queue.useLastFM(lastfm.client)
        refreshCounts()
    }

    /// Throws when the Keychain wouldn't remove the key; then nothing changed.
    func removeLastFMKey() throws {
        try lastfm.removeOwnKey().get()
        queue.useLastFM(lastfm.client)
        refreshCounts()
    }

    /// Throws when the Keychain wouldn't remove the login; then the account stays logged in.
    func logOutLastFM() throws {
        try lastfm.logOut().get()
        queue.credentialsChanged(.lastfm)
        refreshCounts()
    }

    /// After Last.fm refused the key: asks Last.fm whether it takes it now
    /// (for example after a problem on Last.fm's side) and, if so, sends what
    /// waited. Any key gets a token, so only the send tells whether Last.fm
    /// takes scrobbles again: returns Last.fm's state after it.
    func recheckLastFMKey() async throws -> ServiceState {
        guard let client = lastfm.client else { throw LastFMKeyError.noAPIKey }
        do {
            _ = try await client.getToken()
        } catch {
            queue.lastfmLoginFailed(error, client: client)
            throw error
        }
        // Replaced while Last.fm answered: the new key already started fresh.
        guard lastfm.client?.apiKey == client.apiKey else { return queue.status.lastfm }
        queue.resumeLastFM()
        // Sends now, or makes a flush under way go round once more; a sync
        // under way is waited for, so the state is read after Last.fm was tried.
        await flushQueue()
        if let syncTask { _ = await syncTask.value }
        refreshCounts()
        return queue.status.lastfm
    }

    func connectListenBrainz(token: String) async throws {
        listenbrainzUser = try await listenbrainzAuth.connect(token: token)
        queue.credentialsChanged(.listenbrainz)
        await flush()
    }

    /// Throws when the Keychain wouldn't remove the token; then the account stays connected.
    func disconnectListenBrainz() throws {
        try listenbrainzAuth.disconnect().get()
        listenbrainzUser = nil
        queue.credentialsChanged(.listenbrainz)
        refreshCounts()
    }

    // MARK: History and Siri

    /// ListenBrainz when connected (every device), otherwise this iPhone's
    /// plays. A preview's ListenBrainz login is made up: it reads only its own plays.
    var history: ListeningHistory {
        ListeningHistory(listenbrainzUser: historyUser, localPlays: LocalPlaysReader.reading(container))
    }

    var historySourceLabel: String {
        historyUser.map { "From ListenBrainz (\($0)), every device" } ?? "From this iPhone's scrobbles"
    }

    /// Whether `history` asks ListenBrainz.
    var historyFromListenBrainz: Bool { historyUser != nil }

    private var historyUser: String? { isPreview ? nil : listenbrainzUser }

    /// Loves what's playing, or the last scrobble, on every connected service
    /// that can take it. Returns what happened, for Siri to say.
    func loveCurrentTrack() async -> String {
        // A preview's plays and logins are made up: nothing is sent.
        guard !isPreview else { return "This is a preview, so nothing was loved." }
        let player = MPMusicPlayerController.systemMusicPlayer.nowPlayingItem
        let target: Scrobble? = if let player, let title = player.title, let artist = player.artist {
            Scrobble(artist: artist, track: title, album: player.albumTitle,
                     durationSec: player.playbackDuration > 0 ? Int(player.playbackDuration.rounded()) : nil,
                     listenedAt: Date())
        } else {
            queue.latestScrobble()
        }
        guard let target else { return "Nothing has played yet, so there's nothing to love." }
        let mbid = try? await resolver.resolve(
            artist: target.artist, track: target.track, album: target.album, durationSec: target.durationSec
        ).match?.recordingMBID
        return await Love.send(
            target, recordingMBID: target.recordingMBID ?? mbid,
            lastfm: lastfm.client, lastfmSession: lastfm.sessionKey,
            listenbrainz: listenbrainzClient, listenbrainzToken: listenbrainzAuth.token
        )
    }
}

/// One `beginBackgroundTask` grant, ended once whether the work finishes or
/// the time runs out first.
@MainActor
final class BackgroundTime {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

private extension FlushReport {
    mutating func add(_ other: FlushReport) {
        lastfmSent += other.lastfmSent
        listenbrainzSent += other.listenbrainzSent
        failed += other.failed
    }
}
