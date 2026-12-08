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
    private(set) var recap: ListeningSummary?
    private(set) var recapSentence: String?
    private(set) var isLoadingRecap = false

    /// On by default. See SettingsView for what it does on iPhone.
    var ignoreOtherDevices: Bool {
        didSet { UserDefaults.standard.set(ignoreOtherDevices, forKey: Keys.ignoreOtherDevices) }
    }

    @ObservationIgnored private let resolver: MBIDResolver
    @ObservationIgnored private let monitor = ForegroundMonitor()
    /// 4 pages = the last 120 tracks: background checks can be hours apart.
    @ObservationIgnored private let poller = RecentPlaysPoller(pages: 4)
    @ObservationIgnored private let recentSync: RecentPlaysSync
    @ObservationIgnored private let listenbrainzClient = ListenBrainzClient()

    private enum Keys {
        static let ignoreOtherDevices = "ignoreOtherDevices"
        static let lastSync = "lastSync"
    }

    private init() {
        #if DEBUG
        let samplePlays = SamplePlays.isRequested
        #else
        let samplePlays = false
        #endif
        do {
            container = samplePlays
                ? try ModelContainer(for: ScrobbleRecord.self, MBIDCache.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                : try ModelContainer(for: ScrobbleRecord.self, MBIDCache.self)
        } catch {
            fatalError("Couldn't open the scrobble database: \(error)")
        }
        #if DEBUG
        if samplePlays { SamplePlays.seed(into: container.mainContext, source: .foreground) }
        #endif
        UserDefaults.standard.register(defaults: [Keys.ignoreOtherDevices: true])
        ignoreOtherDevices = UserDefaults.standard.bool(forKey: Keys.ignoreOtherDevices)
        lastSync = UserDefaults.standard.object(forKey: Keys.lastSync) as? Date

        // Filled into Info.plist at build time from .env by scripts/inject-lastfm-keys.sh.
        lastfm = LastFMAccount(builtIn: LastFMAPIKeys.builtIn(info: Bundle.main.infoDictionary))
        let lastfmSessions = LastFMSessionStore()
        let listenbrainzAuth = ListenBrainzAuth()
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
            }
        )

        recentSync = RecentPlaysSync(poller: poller, queue: queue)
        listenbrainzUser = listenbrainzAuth.username
        musicAccess = MusicAuthorization.currentStatus
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        refreshCounts()

        monitor.onEvent = { [weak self] event in self?.handle(event) }
        monitor.onChange = { [weak self] track, playing in self?.trackChanged(track, playing: playing) }
    }

    var lastfmUser: String? { lastfm.username }

    var musicAuthorized: Bool { musicAccess == .authorized }

    var lastfmStatus: AccountStatus {
        AccountStatus.lastFM(user: lastfm.username, hasKey: lastfm.keys != nil, state: queue.status.lastfm)
    }

    var listenbrainzStatus: AccountStatus {
        AccountStatus.listenBrainz(user: listenbrainzUser, state: queue.status.listenbrainz)
    }

    /// Without Apple Music access nothing new can be caught, so that comes
    /// before anything about the accounts.
    var summary: StatusSummary {
        if let headline = musicAccess.headline {
            return StatusSummary(level: .problem, headline: headline)
        }
        return StatusSummary.make(
            status: queue.status,
            lastfmConnected: lastfmUser != nil,
            listenbrainzConnected: listenbrainzUser != nil,
            pending: pendingCount,
            failed: failedCount
        )
    }

    // MARK: Lifecycle

    func becameActive() {
        refreshPermissions()
        monitor.start()
        Task { await sync() }
    }

    /// The user may have changed these in Settings, or turned on Low Power
    /// Mode, while the app was away.
    private func refreshPermissions() {
        musicAccess = MusicAuthorization.currentStatus
        backgroundRefresh = UIApplication.shared.backgroundRefreshStatus
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func enteredBackground() {
        monitor.stop()
        BackgroundTaskScheduler.scheduleAll()
    }

    /// Shows iOS's prompt. Only does something while iOS hasn't asked yet;
    /// after that the views offer Settings instead.
    func requestMusicAccess() async {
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
            nowPlayingScrobbled = false
        }
        nowPlaying = track
        isPlaying = playing
    }

    private func handle(_ event: PlaybackTracker.Event) {
        switch event {
        case .nowPlaying(let scrobble):
            Task {
                await queue.sendNowPlaying(scrobble)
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
            Task {
                do {
                    try await queue.enqueue(scrobble, source: .foreground)
                } catch {
                    Log.queue.error("Couldn't store a scrobble: \(error.localizedDescription, privacy: .public)")
                }
                await flush()
            }
        case .finished(let scrobble):
            // ListenBrainz gets the play now, with how long it played.
            queue.recordPlayedTime(scrobble)
            Task { await flush() }
        }
    }

    /// Polls Recently Played, then sends everything due. Called on launch,
    /// from background tasks, from pull-to-refresh and from SyncNowIntent.
    @discardableResult
    func sync() async -> FlushReport {
        guard !isSyncing else { return FlushReport() }
        isSyncing = true
        defer { isSyncing = false }

        await pollRecentlyPlayed()
        let report = await queue.flush()
        refreshCounts()
        lastSync = Date()
        UserDefaults.standard.set(lastSync, forKey: Keys.lastSync)
        return report
    }

    private func flush() async {
        await queue.flush()
        refreshCounts()
    }

    private func pollRecentlyPlayed() async {
        guard musicAuthorized else { return }
        do {
            // Plays another device already scrobbled show up in the user's
            // ListenBrainz history; with "Ignore other devices" on, skip those.
            _ = try await recentSync.run(listenbrainzUser: listenbrainzUser, checkListenBrainz: ignoreOtherDevices)
        } catch {
            Log.capture.error("Recently Played poll failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func refreshCounts() {
        pendingCount = queue.pendingCount()
        failedCount = queue.failedCount()
    }

    func retry(_ record: ScrobbleRecord) {
        queue.retryNow(record)
        Task { await flush() }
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
        queue.credentialsChanged()
        await flush()
    }

    /// Checks the user's own key with Last.fm, keeps it, and starts using it.
    func saveLastFMKey(apiKey: String, sharedSecret: String) async throws {
        try await lastfm.verifyAndSaveOwnKey(apiKey: apiKey, sharedSecret: sharedSecret)
        queue.useLastFM(lastfm.client)
        refreshCounts()
    }

    func removeLastFMKey() {
        lastfm.removeOwnKey()
        queue.useLastFM(lastfm.client)
        refreshCounts()
    }

    func logOutLastFM() {
        lastfm.logOut()
        queue.credentialsChanged()
        refreshCounts()
    }

    /// After Last.fm refused the key: asks Last.fm whether it takes it now
    /// (for example after a problem on Last.fm's side) and, if so, sends what waited.
    func recheckLastFMKey() async throws {
        guard let client = lastfm.client else { throw LastFMKeyError.noAPIKey }
        do {
            _ = try await client.getToken()
        } catch {
            queue.lastfmLoginFailed(error, client: client)
            throw error
        }
        // Replaced while Last.fm answered: the new key already started fresh.
        guard lastfm.client?.apiKey == client.apiKey else { return }
        queue.resumeLastFM()
        await flush()
    }

    func connectListenBrainz(token: String) async throws {
        listenbrainzUser = try await listenbrainzAuth.connect(token: token)
        queue.credentialsChanged()
        await flush()
    }

    func disconnectListenBrainz() {
        listenbrainzAuth.disconnect()
        listenbrainzUser = nil
        queue.credentialsChanged()
        refreshCounts()
    }

    // MARK: History, recap and Siri

    /// ListenBrainz when connected (every device), otherwise this iPhone's plays.
    var history: ListeningHistory {
        ListeningHistory(listenbrainzUser: listenbrainzUser) { [queue] from, to in
            queue.scrobbles(from: from, to: to)
        }
    }

    var historySourceLabel: String {
        listenbrainzUser.map { "From ListenBrainz (\($0)), every device" } ?? "From this iPhone's scrobbles"
    }

    func refreshRecap() async {
        isLoadingRecap = true
        defer { isLoadingRecap = false }
        do {
            let summary = try await history.summary(of: .thisWeek)
            // The on-device sentence only changes when the counts do.
            guard summary != recap || recapSentence == nil else { return }
            recap = summary
            recapSentence = await RecapNarrator.sentence(for: summary, period: "this week")
        } catch {
            Log.capture.error("Couldn't load the weekly recap: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Loves what's playing, or the last scrobble, on every connected service
    /// that can take it. Returns what happened, for Siri to say.
    func loveCurrentTrack() async -> String {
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
