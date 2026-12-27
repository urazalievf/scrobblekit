import Foundation

/// One Recently Played check, as both apps run it: poll, drop plays another
/// capture path already has, store the rest. Sending is left to the caller.
///
/// When ListenBrainz is checked, a play that may still be playing, or have
/// only just ended, on another device waits for a later check: that device
/// may not have sent it to ListenBrainz yet. Every dated play waits until its
/// length and `OtherDeviceFilter.sendingLag` have passed since Apple's date;
/// the newest undated one until they have since a check first found it; and
/// every undated one below a newer play until `sendingLag` has passed since
/// that play started. Without a ListenBrainz check there's nothing to wait
/// for, and they're stored at once. The play the live tracker is following
/// always waits, until it counts or the app stops following it.
///
/// When ListenBrainz can't be read, every play waits for it, but not for
/// ever: once reads have failed for `listenbrainzWaitLimit`, or new plays
/// fill `windowShareLimit` of the compared window (older ones would soon be
/// pushed out of it and lost), plays are stored as if the check were off.
/// A play another device sent may then count twice; losing it would be
/// worse. Before the wait ends, ListenBrainz is read once more: the outage
/// time can come from a read hours ago, and a short failure now mustn't end
/// the wait on its own.
@MainActor
public struct RecentPlaysSync {
    public struct Outcome: Sendable, Equatable {
        /// New plays Recently Played listed since the previous check.
        public var found: Int
        /// How many of them were stored (the rest were already scrobbled,
        /// seen here, or wait for a later check).
        public var stored: Int
        /// ListenBrainz couldn't be read. Unless the outage has lasted
        /// `listenbrainzWaitLimit` or the window is filling up, nothing was
        /// stored and the plays are found again next time.
        public var listenbrainzFailed: Bool = false
    }

    /// The check read Recently Played but couldn't store some plays it found.
    public struct SaveError: LocalizedError {
        public let underlying: Error
        public var errorDescription: String? { underlying.localizedDescription }
    }

    /// How long plays wait for ListenBrainz while it can't be read. Shorter
    /// than `SeenLivePlays.period`, so plays seen here before the outage
    /// are still remembered when the wait ends, and aren't stored.
    public static let listenbrainzWaitLimit: TimeInterval = 5 * 60 * 60
    /// The share of the compared window (`RecentPlaysPoller.pages` × 30
    /// tracks) that may be new plays waiting for ListenBrainz.
    public static let windowShareLimit = 0.75
    static let failingSinceKey = "recentPlays.listenbrainzFailingSince"
    /// What both apps show under the setting while `listenbrainzFailingSince` is set.
    nonisolated public static let listenbrainzUnreachableNote = "Can't reach ListenBrainz to check other devices. Plays still count."

    private let poller: RecentPlaysPoller
    private let queue: ScrobbleQueue
    private let listenbrainz: ListenBrainzClient
    /// The pause before ListenBrainz is read once more, when a failed read
    /// would end the wait.
    private let rereadPause: Duration

    public init(poller: RecentPlaysPoller, queue: ScrobbleQueue, listenbrainz: ListenBrainzClient = ListenBrainzClient(),
                rereadPause: Duration = .seconds(2)) {
        self.poller = poller
        self.queue = queue
        self.listenbrainz = listenbrainz
        self.rereadPause = rereadPause
    }

    /// When ListenBrainz reads started failing, while they still do. Kept
    /// beside the poller's state, so an app relaunched in the background
    /// knows how long plays have waited.
    public var listenbrainzFailingSince: Date? {
        poller.defaults.object(forKey: Self.failingSinceKey) as? Date
    }

    private func setListenBrainzFailingSince(_ date: Date?) {
        if let date {
            poller.defaults.set(date, forKey: Self.failingSinceKey)
        } else {
            poller.defaults.removeObject(forKey: Self.failingSinceKey)
        }
    }

    /// - Parameters:
    ///   - listenbrainzUser: when set and `checkListenBrainz` is on, plays in
    ///     the user's ListenBrainz history (sent by another device) are skipped.
    ///   - captureCheck: notes which of this Mac's exact plays were listed.
    ///   - extra: plays to treat as already in history: the live tracker's
    ///     current track and ones it saw recently (even if skipped before they
    ///     counted), and plays the user deleted. See
    ///     `OtherDeviceFilter.isSeenHere` for how they match.
    ///   - playingHere: the live play that hasn't counted yet
    ///     (`PlaybackTracker.playInProgress`). A play that matches it is
    ///     neither stored nor remembered as seen: if the app stops following
    ///     it before it counts, a later check stores it, with its live start
    ///     time when Apple gives none.
    ///   - resolvingMBIDs: false skips the MusicBrainz lookups (a second per
    ///     new track), for a background run with little time; the plays are
    ///     sent without them.
    public func run(
        listenbrainzUser: String?, checkListenBrainz: Bool, captureCheck: CaptureCheck? = nil,
        skipping extra: [Scrobble] = [], playingHere: Scrobble? = nil, resolvingMBIDs: Bool = true, now: Date = Date()
    ) async throws -> Outcome {
        var records: [ScrobbleRecord] = []
        var saveError: Error?
        var listenbrainzFailed = false
        let checksListenBrainz = checkListenBrainz && listenbrainzUser != nil
        // Nothing is read from ListenBrainz, so there's no outage to time.
        if !checksListenBrainz { setListenBrainzFailingSince(nil) }
        // The poller saves what it saw only after this returns, so plays
        // aren't counted as seen before they're stored.
        let result = try await poller.poll(now: now) { result in
            guard let start = OtherDeviceFilter.historyStart(for: result.plays, previousCheck: result.previousCheck) else {
                return []
            }
            let stored = queue.scrobbles(from: start, to: now)
            let exact = queue.scrobbles(from: start, to: now, sources: [.mac, .foreground, .manual])
            captureCheck?.note(detected: result.plays, exactPlays: queue.scrobbles(from: start, to: now, sources: [.mac]),
                               previousCheck: result.previousCheck, now: now)

            var history = exact
            var waitsForOtherDevices = checksListenBrainz
            if checkListenBrainz, let listenbrainzUser {
                func read() async -> Result<[Scrobble], Error> {
                    do {
                        return .success(try await listenbrainz.listens(user: listenbrainzUser, from: start, to: now))
                    } catch {
                        return .failure(error)
                    }
                }
                // Plays another device already sent can't be told apart
                // without ListenBrainz: they wait, until the outage has
                // lasted `listenbrainzWaitLimit` or the window is filling up.
                let window = Double(poller.pages * AppleMusicHistory.pageSize)
                let failingSince = listenbrainzFailingSince ?? now
                let waitIsOver = now.timeIntervalSince(failingSince) >= Self.listenbrainzWaitLimit
                    || Double(result.plays.count) >= window * Self.windowShareLimit
                var answer = await read()
                if case .failure = answer, waitIsOver, !Task.isCancelled {
                    // The outage time can come from a read hours ago: a
                    // short failure now doesn't end the wait on its own.
                    try? await Task.sleep(for: rereadPause)
                    if !Task.isCancelled { answer = await read() }
                }
                switch answer {
                case .success(let listens):
                    history += Self.otherDevicesListens(listens, storedHere: stored, exactHere: exact)
                    setListenBrainzFailingSince(nil)
                case .failure(let error):
                    // Cancelled: store nothing, and the plays are found
                    // again next time.
                    if Task.isCancelled { return result.plays }
                    listenbrainzFailed = true
                    setListenBrainzFailingSince(failingSince)
                    guard waitIsOver else {
                        Log.capture.error("ListenBrainz listens didn't load, so no plays were stored: \(error.localizedDescription, privacy: .public)")
                        return result.plays
                    }
                    Log.capture.error("ListenBrainz listens didn't load; storing plays without them: \(error.localizedDescription, privacy: .public)")
                    waitsForOtherDevices = false
                }
            }
            var held: [DetectedPlay] = []
            var plays: [DetectedPlay] = []
            for var play in OtherDeviceFilter.removingAlreadyScrobbled(
                result.plays, history: history, previousCheck: result.previousCheck, now: now
            ) {
                if let playingHere,
                   OtherDeviceFilter.isSeenHere(play, seen: [playingHere], previousCheck: result.previousCheck, now: now) {
                    if play.source == .inferred { play.scrobble.listenedAt = playingHere.listenedAt }
                    held.append(play)
                } else if !OtherDeviceFilter.isSeenHere(play, seen: extra, previousCheck: result.previousCheck, now: now) {
                    plays.append(play)
                }
            }

            // Cancelled (the app's time ran out, or the check was turned off):
            // store nothing, and the plays are found again next time.
            if Task.isCancelled { return held + plays }
            let waiting = waitsForOtherDevices ? plays.filter { $0.mayBeUnsent(now: now) } : []
            // Store every play first, then look up MusicBrainz, which takes a
            // second per new track. Plays that fail to store are found again
            // next time; one with a blank artist or track never can be, so
            // it's skipped for good.
            var unsaved = held + waiting
            for play in plays where !waiting.contains(play) {
                do {
                    records.append(try await queue.enqueue(play.scrobble, source: play.source, now: now, resolvingMBID: false))
                } catch ScrobbleQueueError.missingArtistOrTrack {
                    continue
                } catch {
                    unsaved.append(play)
                    saveError = saveError ?? error
                }
            }
            return unsaved
        }
        if resolvingMBIDs { await queue.resolveMissingMBIDs(records, now: now) }
        if let saveError { throw SaveError(underlying: saveError) }
        return Outcome(found: result.plays.count, stored: records.count, listenbrainzFailed: listenbrainzFailed)
    }

    /// ListenBrainz listens minus the ones this device sent from earlier
    /// Recently Played checks. Without this, a song replayed later would be
    /// matched against its own earlier listen and dropped.
    static func otherDevicesListens(_ listens: [Scrobble], storedHere: [Scrobble], exactHere: [Scrobble]) -> [Scrobble] {
        let exactKeys = Set(exactHere.map(Self.key))
        let polledHere = Set(storedHere.map(Self.key)).subtracting(exactKeys)
        return listens.filter { !polledHere.contains(Self.key($0)) }
    }

    private static func key(_ play: Scrobble) -> String {
        Dedup.key(artist: play.artist, track: play.track, listenedAt: play.listenedAt)
    }
}
