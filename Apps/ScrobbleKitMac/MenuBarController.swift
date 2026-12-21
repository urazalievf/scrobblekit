import AppKit
import MusicKit
import ScrobbleCore
import ServiceManagement
import SwiftData

/// Owns the Mac app's runtime: database, queue, Music.app watcher, the
/// other-devices check, logins and the 60-second flush loop. Views read its
/// state; it's the only writer.
@MainActor
@Observable
final class MenuBarController {
    static let shared = MenuBarController()
    static let flushInterval: Duration = .seconds(60)
    /// How often Recently Played is read while "Catch plays from my other
    /// devices" is on. Estimated play times are off by at most about this.
    static let otherDevicesInterval: Duration = .seconds(180)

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
    /// Sends started and not yet finished (see `syncNow`).
    private var syncsInFlight = 0
    var isSyncing: Bool { syncsInFlight > 0 }
    /// Bumped when plays are stored, sent or deleted; `today` moves on at
    /// midnight. Either one makes open Charts load again.
    private(set) var historyVersion = 0
    private(set) var today = Calendar.current.startOfDay(for: Date())
    /// False once Music refused the current-track read because Automation
    /// access is off (System Settings > Privacy & Security > Automation).
    private(set) var musicAutomationAllowed = true

    /// Read Apple Music's account-wide Recently Played for plays from the
    /// iPhone, CarPlay, iPad or HomePod. Off until the user turns it on.
    private(set) var catchOtherDevices: Bool
    private(set) var musicAuthorized = false
    private(set) var lastOtherDevicesCheck: Date?
    private(set) var otherDevicesError: String?
    private(set) var captureReport: CaptureCheck.Report?

    @ObservationIgnored private let resolver: MBIDResolver
    @ObservationIgnored private var watcher: MusicWatcher?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// The send started last; each one waits for the one before it.
    @ObservationIgnored private var latestSync: Task<Void, Never>?
    @ObservationIgnored private let listenbrainzClient = ListenBrainzClient()
    /// 2 pages = the last 60 tracks, plenty for a check every 3 minutes.
    @ObservationIgnored private let poller: RecentPlaysPoller
    @ObservationIgnored private let recentSync: RecentPlaysSync
    /// Plays the Music watcher saw start in the last few hours, so the
    /// other-devices check doesn't store them a second time.
    @ObservationIgnored private var seenLive = SeenLivePlays()
    @ObservationIgnored private let captureCheck: CaptureCheck
    @ObservationIgnored private var otherDevicesTask: Task<Void, Never>?
    /// Where the app's own settings and the queue's, poller's and capture
    /// check's state live: apart from the real app's in a preview run.
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let isPreview: Bool

    private enum Keys {
        static let catchOtherDevices = "catchOtherDevices"
    }

    private init() {
        #if DEBUG
        let preview = PreviewMode.isOn
        let keychain = preview ? PreviewMode.keychain() : KeychainStore()
        let defaults = preview ? PreviewMode.defaults() : .standard
        #else
        let preview = false
        let keychain = KeychainStore()
        let defaults = UserDefaults.standard
        #endif
        self.defaults = defaults
        isPreview = preview
        poller = RecentPlaysPoller(pages: 2, defaults: defaults)
        captureCheck = CaptureCheck(defaults: defaults)
        do {
            container = try ModelContainer(
                for: ScrobbleRecord.self, MBIDCache.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: preview)
            )
        } catch {
            fatalError("Couldn't open the scrobble database: \(error)")
        }
        #if DEBUG
        if preview, SamplePlays.isRequested { SamplePlays.seed(into: container.mainContext, source: .mac) }
        #endif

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
        catchOtherDevices = defaults.bool(forKey: Keys.catchOtherDevices)
        musicAuthorized = MusicAuthorization.currentStatus == .authorized
        listenbrainzUser = listenbrainzAuth.username
        refreshCounts()
        #if DEBUG
        if preview, SamplePlays.isRequested {
            // A made-up track playing too, for screenshots of the menu.
            nowPlaying = SamplePlays.nowPlaying
            isPlaying = true
        }
        #endif
        guard !preview else { return }

        watcher = MusicWatcher(
            onEvent: { [weak self] event in self?.handle(event) },
            onChange: { [weak self] track, playing in self?.trackChanged(track, playing: playing) },
            onAutomationAllowed: { [weak self] allowed in self?.musicAutomationAllowed = allowed }
        )
        startFlushLoop()
        if catchOtherDevices { startOtherDevicesLoop() }
    }

    // MARK: Status

    var lastfmUser: String? { lastfm.username }

    /// The services plays go to now: the ones logged in or connected.
    var connectedServices: Set<ServiceKind> {
        var services: Set<ServiceKind> = []
        if lastfmUser != nil { services.insert(.lastfm) }
        if listenbrainzUser != nil { services.insert(.listenbrainz) }
        return services
    }

    var lastfmStatus: AccountStatus {
        AccountStatus.lastFM(user: lastfm.username, hasKey: lastfm.keys != nil, state: queue.status.lastfm)
    }

    var listenbrainzStatus: AccountStatus {
        AccountStatus.listenBrainz(user: listenbrainzUser, state: queue.status.listenbrainz)
    }

    var summary: StatusSummary {
        StatusSummary.make(
            status: queue.status,
            lastfmConnected: lastfmUser != nil,
            listenbrainzConnected: listenbrainzUser != nil,
            pending: pendingCount,
            failed: failedCount
        )
    }

    var menuBarSymbol: String {
        switch summary.level {
        case .good: "waveform"
        case .attention: "waveform.badge.exclamationmark"
        case .problem: "waveform.slash"
        }
    }

    // MARK: Playback

    private func trackChanged(_ track: PlayingTrack?, playing: Bool) {
        if track?.id != nowPlaying?.id {
            nowPlayingReleaseMBID = nil
            nowPlayingScrobbled = false
        }
        nowPlaying = track
        isPlaying = playing
    }

    private func handle(_ event: PlaybackTracker.Event) {
        // Kept to 6 hours here too: with the other-devices check off,
        // nothing else trims it.
        seenLive.note(event)
        switch event {
        case .nowPlaying(let scrobble):
            Task {
                await queue.sendNowPlaying(scrobble)
                // Looked up now for the artwork; the scrobble later hits the cache.
                let lookup = try? await resolver.resolve(
                    artist: scrobble.artist, track: scrobble.track, album: scrobble.album,
                    durationSec: scrobble.durationSec
                )
                if isNowPlaying(scrobble) {
                    nowPlayingReleaseMBID = lookup?.match?.releaseMBID
                }
            }
        case .scrobble(let scrobble):
            if isNowPlaying(scrobble) { nowPlayingScrobbled = true }
            Task {
                do {
                    try await queue.enqueue(scrobble, source: .mac)
                    historyVersion += 1
                } catch {
                    Log.queue.error("Couldn't store a scrobble: \(error.localizedDescription, privacy: .public)")
                }
                await syncNow()
            }
        case .finished(let scrobble):
            // The play that scrobbled is over. If the same track goes on
            // (Repeat One), that's a new play that hasn't counted yet, and
            // `trackChanged` doesn't reset this because the ID is the same.
            if isNowPlaying(scrobble) { nowPlayingScrobbled = false }
            // ListenBrainz gets the play now, with how long it played.
            queue.recordPlayedTime(scrobble)
            Task { await syncNow() }
        case .abandoned:
            // Only the iPhone ends a play early (`endCurrent`).
            break
        }
    }

    private func isNowPlaying(_ scrobble: Scrobble) -> Bool {
        nowPlaying?.title == scrobble.track && nowPlaying?.artist == scrobble.artist
    }

    /// After the user comes back from System Settings: if Music refused the
    /// current-track read, tries it again (which also clears the hint).
    func recheckMusicAutomation() {
        guard !musicAutomationAllowed else { return }
        watcher?.readCurrentTrack()
    }

    // MARK: Other devices

    /// Turning it on asks for Apple Music access the first time and starts
    /// from a fresh baseline, so plays from before it was on aren't sent.
    func setCatchOtherDevices(_ on: Bool) async {
        otherDevicesError = nil
        if isPreview {
            // Only the setting flips: no Apple Music prompt, no polling.
            catchOtherDevices = on
            defaults.set(on, forKey: Keys.catchOtherDevices)
            return
        }
        if on {
            if MusicAuthorization.currentStatus != .authorized {
                _ = await MusicAuthorization.request()
            }
            musicAuthorized = MusicAuthorization.currentStatus == .authorized
            guard musicAuthorized else {
                otherDevicesError = "Allow ScrobbleKit in Privacy & Security → Media & Apple Music, then turn this on."
                return
            }
            poller.reset()
            captureCheck.start(at: Date())
        } else {
            otherDevicesTask?.cancel()
            otherDevicesTask = nil
            captureCheck.stop()
            captureReport = nil
            lastOtherDevicesCheck = nil
        }
        catchOtherDevices = on
        defaults.set(on, forKey: Keys.catchOtherDevices)
        if on { startOtherDevicesLoop() }
    }

    private func startOtherDevicesLoop() {
        otherDevicesTask?.cancel()
        otherDevicesTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkOtherDevices()
                try? await Task.sleep(for: Self.otherDevicesInterval)
            }
        }
    }

    /// One Recently Played check. Plays this Mac caught itself, and plays
    /// already in the user's ListenBrainz history, are skipped. Returns
    /// false when the check failed, and then `otherDevicesError` says why;
    /// an empty Recently Played list shows no line and isn't a failure.
    @discardableResult
    func checkOtherDevices() async -> Bool {
        guard catchOtherDevices, !isPreview else { return true }
        musicAuthorized = MusicAuthorization.currentStatus == .authorized
        guard musicAuthorized else {
            otherDevicesError = "Allow ScrobbleKit in System Settings → Privacy & Security → Media & Apple Music."
            return false
        }
        do {
            // Plays this Mac saw live (even ones skipped before they counted)
            // or the user deleted aren't stored again.
            seenLive.trim()
            let outcome = try await recentSync.run(
                listenbrainzUser: listenbrainzUser, checkListenBrainz: true, captureCheck: captureCheck,
                skipping: seenLive.plays + queue.recentlyDeleted()
            )
            // Turned off while Recently Played answered: leave it at that.
            guard catchOtherDevices, !Task.isCancelled else { return true }
            // The plays wait for ListenBrainz for a while, then are stored
            // without it (`RecentPlaysSync`), and those are sent below.
            if outcome.listenbrainzFailed {
                otherDevicesError = RecentPlaysSync.listenbrainzUnreachableNote
            } else {
                lastOtherDevicesCheck = Date()
                otherDevicesError = nil
                refreshCaptureReport()
            }
            if outcome.stored > 0 {
                historyVersion += 1
                await syncNow()
            }
            return !outcome.listenbrainzFailed
        } catch {
            // Turning the check off cancels it; that's not a failure.
            guard catchOtherDevices, !Task.isCancelled, !(error is CancellationError) else { return true }
            Log.capture.error("Other-devices check failed: \(error.localizedDescription, privacy: .public)")
            otherDevicesError = OtherDevicesErrorLine.text(for: error, retry: .mac)
            // No line, no failure: the Sync shortcut would point at nothing.
            return otherDevicesError == nil
        }
    }

    func refreshCaptureReport() {
        let now = Date()
        let mine = queue.scrobbles(from: now.addingTimeInterval(-CaptureCheck.period), to: now, sources: [.mac])
        captureReport = captureCheck.report(exactPlays: mine, now: now)
    }

    // MARK: Sending

    /// Sends what's waiting. Sends run one after another (`queue.flush()`
    /// returns at once while another flush runs), so this returns once a
    /// send that started after the call has finished: counts read then are
    /// current, and `isSyncing` stays on until the last send ends.
    ///
    /// `retryingWaits` is for the user's Sync Now (the menu and the Sync
    /// Scrobbles shortcut): plays waiting only on the network go now rather
    /// than when their backoff ends. Automatic sends leave them waiting.
    func syncNow(retryingWaits: Bool = false) async {
        // A preview run's plays and logins are made up: nothing is sent.
        guard !isPreview else { return refreshCounts() }
        syncsInFlight += 1
        let previous = latestSync
        let sync = Task {
            await previous?.value
            let report = await queue.flush(retryingWaits: retryingWaits)
            if report.lastfmSent + report.listenbrainzSent > 0 { historyVersion += 1 }
            refreshCounts()
            syncsInFlight -= 1
        }
        latestSync = sync
        await sync.value
    }

    private func startFlushLoop() {
        flushTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncNow()
                self?.noteDay()
                try? await Task.sleep(for: Self.flushInterval)
            }
        }
    }

    /// Moves `today` on after midnight, so open Charts show the new day.
    private func noteDay() {
        let day = Calendar.current.startOfDay(for: Date())
        if day != today { today = day }
    }

    func refreshCounts() {
        pendingCount = queue.pendingCount()
        failedCount = queue.failedCount()
    }

    func retry(_ record: ScrobbleRecord) {
        queue.retryNow(record)
        Task { await syncNow() }
    }

    /// Every delete goes through here. Deleting a play while a send has it
    /// in hand can crash SwiftData, so during a send this waits for it.
    func delete(_ record: ScrobbleRecord) {
        guard isSyncing else { return remove(record) }
        Task {
            // A send that starts meanwhile is chained after `latestSync`.
            while isSyncing, let sync = latestSync { await sync.value }
            remove(record)
        }
    }

    private func remove(_ record: ScrobbleRecord) {
        guard record.modelContext != nil, !record.isDeleted else { return } // deleted twice
        queue.delete(record)
        historyVersion += 1
        refreshCounts()
    }

    // MARK: Last.fm

    /// Finishes the web login from Last.fm's `scrobblekit://lastfm-callback` redirect.
    func completeLastFMLogin(callbackURL: URL) async throws {
        let client = lastfm.client
        do {
            try await lastfm.completeLogin(callbackURL: callbackURL)
        } catch {
            if let client { queue.lastfmLoginFailed(error, client: client) }
            throw error
        }
        queue.credentialsChanged(.lastfm)
        await syncNow()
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
        await syncNow()
    }

    // MARK: ListenBrainz

    func connectListenBrainz(token: String) async throws {
        listenbrainzUser = try await listenbrainzAuth.connect(token: token)
        queue.credentialsChanged(.listenbrainz)
        await syncNow()
    }

    /// Throws when the Keychain wouldn't remove the token; then the account stays connected.
    func disconnectListenBrainz() throws {
        try listenbrainzAuth.disconnect().get()
        listenbrainzUser = nil
        queue.credentialsChanged(.listenbrainz)
        refreshCounts()
    }

    // MARK: History and Siri

    /// ListenBrainz when connected (every device), otherwise this Mac's
    /// plays. A preview's ListenBrainz login is made up: it reads only its own plays.
    var history: ListeningHistory {
        ListeningHistory(listenbrainzUser: historyUser, localPlays: LocalPlaysReader.reading(container))
    }

    var historySourceLabel: String {
        historyUser.map { "From ListenBrainz (\($0)), every device" } ?? "From this Mac's scrobbles"
    }

    /// Whether `history` asks ListenBrainz.
    var historyFromListenBrainz: Bool { historyUser != nil }

    private var historyUser: String? { isPreview ? nil : listenbrainzUser }

    /// Changes when the history the charts show may have: new, sent or
    /// deleted plays, another day, or ListenBrainz connected or removed.
    var chartsRefreshID: Int {
        var hasher = Hasher()
        hasher.combine(listenbrainzUser)
        hasher.combine(historyVersion)
        hasher.combine(today)
        return hasher.finalize()
    }

    /// Loves what's playing, or the last scrobble. Returns what happened.
    func loveCurrentTrack() async -> String {
        // A preview's plays and logins are made up: nothing is sent.
        guard !isPreview else { return "This is a preview, so nothing was loved." }
        let target: Scrobble? = nowPlaying.map {
            Scrobble(artist: $0.artist, track: $0.title, album: $0.album, durationSec: $0.durationSec, listenedAt: Date())
        } ?? queue.latestScrobble()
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

    // MARK: Launch at login

    /// Read back from the system after every change and when General
    /// appears: Login Items in System Settings can switch it off.
    private(set) var launchAtLoginStatus = SMAppService.mainApp.status
    private(set) var launchAtLoginError: String?

    /// On while registered, including while System Settings holds it for
    /// approval; `launchAtLoginNeedsApproval` explains that case.
    var launchesAtLogin: Bool { launchAtLoginStatus == .enabled || launchAtLoginNeedsApproval }
    var launchAtLoginNeedsApproval: Bool { launchAtLoginStatus == .requiresApproval }

    func refreshLaunchAtLogin() {
        launchAtLoginStatus = SMAppService.mainApp.status
    }

    func setLaunchesAtLogin(_ on: Bool) {
        launchAtLoginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            // The system's own words stay in the log.
            Log.auth.error("Launch at login change failed: \(error.localizedDescription, privacy: .public)")
            launchAtLoginError = "Couldn't change this. Try again, or use System Settings → Login Items."
        }
        refreshLaunchAtLogin()
        // Registering while Login Items has it switched off fails; the
        // approval note says what to do, so no error on top of it.
        if launchAtLoginNeedsApproval { launchAtLoginError = nil }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
