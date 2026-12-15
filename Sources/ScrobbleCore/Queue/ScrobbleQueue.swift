import Foundation
import Observation
import SwiftData

public struct Credentials: Sendable {
    public var lastfmSessionKey: String?
    /// The API key the Last.fm session was made with. When set, the session
    /// is only used while the queue sends with that key.
    public var lastfmSessionAPIKey: String?
    public var listenbrainzToken: String?

    public init(lastfmSessionKey: String?, lastfmSessionAPIKey: String? = nil, listenbrainzToken: String?) {
        self.lastfmSessionKey = lastfmSessionKey
        self.lastfmSessionAPIKey = lastfmSessionAPIKey
        self.listenbrainzToken = listenbrainzToken
    }
}

public enum ServiceState: Sendable, Equatable {
    /// Nothing sent yet since launch.
    case unknown
    /// The last send succeeded.
    case ok
    /// No session key or token stored.
    case notConnected
    /// The service rejected the stored credentials; log in again. Nothing is
    /// sent to it until `credentialsChanged()`.
    case needsLogin
    /// Last.fm stopped accepting the API key: error 10 (invalid key), 13 (the
    /// shared secret doesn't match the key), 26 (suspended key) or 33 (the
    /// method needs Pro on the key's account, which Last.fm says scrobbling
    /// doesn't). Sending to Last.fm has stopped until the user turns it back on.
    case keyRejected(code: Int)
    /// The last send failed and will be retried.
    case failing(String)
}

public struct QueueStatus: Sendable, Equatable {
    public var lastfm: ServiceState
    public var listenbrainz: ServiceState
    public var lastFlush: Date?
}

public enum ScrobbleQueueError: Error, Equatable {
    /// The play's artist or track name is empty or only spaces. Last.fm
    /// refuses such a play, so it isn't stored.
    case missingArtistOrTrack
}

extension ScrobbleQueueError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingArtistOrTrack: "The play has no artist or track name."
        }
    }
}

public struct FlushReport: Sendable, Equatable {
    public var lastfmSent = 0
    public var listenbrainzSent = 0
    public var failed = 0

    public init() {}
}

/// Stores plays and sends them to Last.fm and ListenBrainz.
///
/// Runs on the main actor with the container's main context, so SwiftUI
/// `@Query` views see changes immediately. Network calls are awaited and
/// don't block the main thread.
@MainActor
@Observable
public final class ScrobbleQueue {
    public private(set) var status: QueueStatus

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var lastfm: LastFMClient?
    @ObservationIgnored private let listenbrainz: ListenBrainzClient
    @ObservationIgnored private let resolver: MBIDResolver?
    @ObservationIgnored private let credentials: @Sendable () -> Credentials
    @ObservationIgnored private let defaults: UserDefaults
    /// The flush in progress. Whoever asks for a flush meanwhile waits for
    /// this one and gets its report.
    @ObservationIgnored private var running: Task<FlushReport, Never>?
    /// A flush was asked for while one ran; it runs again when that ends, so
    /// a new login or key isn't left waiting for the next trigger.
    @ObservationIgnored private var flushAgain = false
    /// That flush asked to retry waits.
    @ObservationIgnored private var retryWaitsAgain = false
    /// Played times that arrived before their play was stored, by dedup key.
    @ObservationIgnored private var earlyPlayedTimes: [String: Int] = [:]

    static let lastfmBatchSize = LastFMClient.maxBatchSize
    static let listenbrainzBatchSize = 100
    /// How long a deleted play is remembered, so Recently Played doesn't
    /// bring it back.
    static let deletedPlayMemory: TimeInterval = 30 * 24 * 60 * 60
    /// Recently Played lists a few hundred plays at most; more deletions
    /// than this only lose the oldest.
    static let deletedPlayLimit = 1000
    private static let deletedPlaysKey = "queue.deletedPlays"
    /// The Last.fm error code that stopped sending, kept across launches.
    private static let rejectedCodeKey = "lastfm.apiKeyRejectedCode"
    /// Written by 0.1.0 for error 26; read once and replaced by `rejectedCodeKey`.
    private static let legacySuspendedKey = "lastfm.apiKeySuspended"
    /// Last.fm ignored-message code for the daily scrobble limit, the one
    /// ignore reason worth retrying.
    private static let dailyLimitCode = 5
    /// How long plays over Last.fm's daily limit wait before Last.fm is
    /// asked again.
    private static let dailyLimitWait: TimeInterval = 60 * 60

    /// `lastfm` is nil when no API key is configured; Last.fm is then skipped.
    public init(
        context: ModelContext,
        lastfm: LastFMClient?,
        listenbrainz: ListenBrainzClient,
        resolver: MBIDResolver?,
        credentials: @escaping @Sendable () -> Credentials,
        defaults: UserDefaults = .standard
    ) {
        self.context = context
        self.lastfm = lastfm
        self.listenbrainz = listenbrainz
        self.resolver = resolver
        self.credentials = credentials
        self.defaults = defaults
        if defaults.bool(forKey: Self.legacySuspendedKey) {
            defaults.set(26, forKey: Self.rejectedCodeKey)
            defaults.removeObject(forKey: Self.legacySuspendedKey)
        }
        let rejectedCode = defaults.integer(forKey: Self.rejectedCodeKey)
        status = QueueStatus(
            lastfm: rejectedCode != 0 ? .keyRejected(code: rejectedCode) : .unknown,
            listenbrainz: .unknown, lastFlush: nil
        )
    }

    // MARK: Adding plays

    /// Inserts the play, or merges it into an existing record for the same
    /// play, and saves it. Then, when a resolver is set and the play has no
    /// MBID, looks up its MusicBrainz recording and adds it; a failed lookup
    /// is logged and the play keeps no MBID.
    ///
    /// The play is saved before the lookup, which waits for its turn (one a
    /// second) and the network, up to a minute: an app suspended or quit
    /// meanwhile doesn't lose it. A flush during the lookup can send the play
    /// without its MBID.
    ///
    /// With `resolvingMBID` false the lookup is left to `resolveMissingMBIDs`.
    /// Recently Played checks do that, so a burst of plays is saved before
    /// the 1-per-second lookups start.
    ///
    /// Throws `ScrobbleQueueError.missingArtistOrTrack`, storing nothing,
    /// when the artist or track is empty or only spaces.
    @discardableResult
    public func enqueue(
        _ scrobble: Scrobble, source: ScrobbleSource, now: Date = Date(), resolvingMBID: Bool = true
    ) async throws -> ScrobbleRecord {
        guard !scrobble.artist.isBlank, !scrobble.track.isBlank else { throw ScrobbleQueueError.missingArtistOrTrack }
        let record = try Dedup.insertOrMerge(scrobble, source: source, into: context, now: now).record
        if record.playedSec == nil, let played = earlyPlayedTimes.removeValue(forKey: record.dedupKey) {
            record.playedSec = played
        }
        try context.save()
        if resolvingMBID {
            await resolveMissingMBIDs([record], now: now)
        }
        return record
    }

    /// Looks up the MusicBrainz recording for stored plays that have none
    /// and haven't been sent yet. Stops early when the task is cancelled;
    /// what's done so far is saved. Plays deleted meanwhile are skipped.
    public func resolveMissingMBIDs(_ records: [ScrobbleRecord], now: Date = Date()) async {
        guard let resolver else { return }
        for record in records {
            if Task.isCancelled { break }
            guard isStored(record), record.recordingMBID == nil, !record.isFullySent else { continue }
            do {
                let match = try await resolver.resolve(
                    artist: record.artist, track: record.track, album: record.album,
                    durationSec: record.durationSec > 0 ? record.durationSec : nil, now: now
                ).match
                // The user may have deleted the play while MusicBrainz answered.
                guard isStored(record) else { continue }
                if record.recordingMBID == nil { record.recordingMBID = match?.recordingMBID }
                if record.releaseMBID == nil { record.releaseMBID = match?.releaseMBID }
                save()
            } catch {
                if Self.isCancellation(error) { break }
                Log.queue.error("MusicBrainz lookup failed, keeping the play without MBID: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Stores how long a live play actually played, once it has ended
    /// (`PlaybackTracker.Event.finished`). ListenBrainz gets the play after
    /// this, with the played time; Last.fm has already had it.
    public func recordPlayedTime(_ scrobble: Scrobble) {
        guard let played = scrobble.playedSec else { return }
        let key = Dedup.key(artist: scrobble.artist, track: scrobble.track, listenedAt: scrobble.listenedAt)
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.dedupKey == key })
        // Repeat One can leave two plays of a short track in one minute.
        guard let record = Dedup.closest(to: scrobble.listenedAt, in: (try? context.fetch(descriptor)) ?? []) else {
            earlyPlayedTimes[key] = played
            return
        }
        if record.playedSec == nil {
            record.playedSec = played
            save()
        }
    }

    /// Grace after a live play's expected end before ListenBrainz gets it
    /// without a played time (the app quit, or iOS suspended it mid-track).
    static let playedTimeGrace: TimeInterval = 2 * 60
    /// Assumed length when a live play's length is unknown.
    static let unknownLengthHold: TimeInterval = 10 * 60

    /// True while a live play may still be playing: ListenBrainz waits for
    /// its played time instead of getting the listen without one.
    static func awaitsPlayedTime(_ record: ScrobbleRecord, now: Date) -> Bool {
        guard record.source.isLive, record.playedSec == nil, !record.listenbrainzSent else { return false }
        let length = record.durationSec > 0 ? TimeInterval(record.durationSec) : unknownLengthHold
        return now < record.listenedAt.addingTimeInterval(length + playedTimeGrace)
    }

    // MARK: Sending

    /// Sends now-playing to both services. Failures are logged, not retried:
    /// a now-playing update is only useful while the track plays. An error
    /// for a login replaced meanwhile is ignored.
    public func sendNowPlaying(_ scrobble: Scrobble) async {
        if let lastfm, let sessionKey = lastfmSession(credentials()), !status.lastfm.waitsForUser {
            do {
                try await lastfm.updateNowPlaying(scrobble, sessionKey: sessionKey)
            } catch {
                if Self.isCancellation(error) { return }
                var problem: Error? = error
                if (error as? LastFMError) == .invalidSignature {
                    // Only a wrong secret turns Last.fm off, not one track's text.
                    problem = await signatureErrorRejectsKey(lastfm)
                }
                if let problem, !Self.isCancellation(problem), lastfmSession(credentials()) == sessionKey {
                    handleLastFM(problem, from: lastfm)
                }
            }
        }
        if let token = credentials().listenbrainzToken, status.listenbrainz != .needsLogin {
            do {
                try await listenbrainz.submit([scrobble], as: .playingNow, token: token)
            } catch {
                if Self.isCancellation(error) { return }
                if credentials().listenbrainzToken == token { handleListenBrainz(error) }
            }
        }
    }

    /// Sends every due record to each service it hasn't reached yet, saving
    /// after each batch a service accepts. A record gets at most one failure
    /// per flush, even if both services fail; it counts toward giving up
    /// unless every error was transient (`RetryPolicy.isTransient`). Missing
    /// credentials, expired logins and cancellation aren't failures. Plays
    /// waiting only on transient errors go out too once a service takes a
    /// request, so a sync right after the connection is back sends them.
    ///
    /// Each batch goes with the login the flush started with. Once that
    /// login is gone or replaced (log out, another account), the flush stops
    /// sending to that service: a batch already out stays sent, the rest
    /// waits for the next flush and the new login, and an error about the
    /// old login is ignored.
    ///
    /// Once a service takes a play, the plays waiting on it only because of
    /// transient errors go to it in the same flush, server-asked waits
    /// (Retry-After, Last.fm's daily limit) included: the service just showed
    /// it's back. A wait after a counted try is kept.
    ///
    /// With `retryingWaits` (Sync Now, pull to refresh, the Sync intent),
    /// plays waiting only on transient errors are due now instead of when
    /// their backoff ends: right after the connection is back, nothing may
    /// be due yet. A wait the server asked for is kept until it ends or the
    /// service takes a play, and a wait after a counted try is kept.
    ///
    /// Asked for while a flush runs, it waits for that flush, which then runs
    /// once more so a new login or key isn't left waiting, and returns the
    /// report of both. Cancelling any caller (an iOS background task running
    /// out of time) stops the flush for all of them: what was sent stays
    /// sent, and the rest waits for the next flush.
    @discardableResult
    public func flush(now: Date = Date(), retryingWaits: Bool = false) async -> FlushReport {
        let task: Task<FlushReport, Never>
        if let running {
            flushAgain = true
            if retryingWaits { retryWaitsAgain = true }
            task = running
        } else {
            task = Task { await self.flushUntilSettled(now: now, retryingWaits: retryingWaits) }
            running = task
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func flushUntilSettled(now: Date, retryingWaits: Bool) async -> FlushReport {
        defer {
            running = nil
            flushAgain = false
            retryWaitsAgain = false
        }
        let started = Date()
        var report = await flushOnce(now: now, retryingWaits: retryingWaits)
        while flushAgain, !Task.isCancelled {
            flushAgain = false
            let retrying = retryWaitsAgain
            retryWaitsAgain = false
            let more = await flushOnce(now: now.addingTimeInterval(Date().timeIntervalSince(started)), retryingWaits: retrying)
            report.lastfmSent += more.lastfmSent
            report.listenbrainzSent += more.listenbrainzSent
            report.failed += more.failed
        }
        return report
    }

    private func flushOnce(now: Date, retryingWaits: Bool) async -> FlushReport {
        var report = FlushReport()
        guard !Task.isCancelled else { return report }
        let credentials = credentials()
        let sessionKey = lastfmSession(credentials)
        let wantsLastFM = lastfm != nil && sessionKey != nil && !status.lastfm.waitsForUser
        let wantsListenBrainz = credentials.listenbrainzToken != nil && status.listenbrainz != .needsLogin
        let unsent: [ScrobbleRecord]
        do {
            unsent = try unsentRecords(lastfm: wantsLastFM, listenbrainz: wantsListenBrainz)
        } catch {
            Log.queue.error("Couldn't read the queue: \(error.localizedDescription, privacy: .public)")
            return report
        }
        /// The plays due now, and the plays waiting only because a service
        /// couldn't be reached. Those go out too once the service takes a
        /// request in this flush, so the queue empties as soon as the
        /// connection is back, not as each wait runs out.
        func dueAndWaiting(_ records: [ScrobbleRecord]) -> (due: [ScrobbleRecord], waiting: [ScrobbleRecord]) {
            let isDue = { RetryPolicy.isDue($0, now: now, retryingWaits: retryingWaits) }
            return (records.filter(isDue), records.filter { !isDue($0) && RetryPolicy.waitsOnlyOnTransientErrors($0) })
        }

        var failures: [ObjectIdentifier: Failure] = [:]
        func fail(_ batch: [ScrobbleRecord], _ failure: Failure) {
            for record in batch {
                let id = ObjectIdentifier(record)
                failures[id] = failures[id].map { $0.combined(with: failure) } ?? failure
            }
        }
        // Plays a service answered for but won't take: ListenBrainz refused
        // them, or Last.fm ignored them.
        var refused: Set<ObjectIdentifier> = []
        func refuse(_ record: ScrobbleRecord, _ reason: String) {
            record.listenbrainzRefusal = reason
            record.lastError = reason
            refused.insert(ObjectIdentifier(record))
        }
        func ignore(_ record: ScrobbleRecord, _ code: Int) {
            record.lastfmIgnored = code
            accepted(record)
            refused.insert(ObjectIdentifier(record))
        }

        let forLastFM = dueAndWaiting(wantsLastFM ? unsent.filter(\.owesLastFM) : [])
        await flushLastFM(forLastFM.due, waiting: forLastFM.waiting, sessionKey: sessionKey,
                          report: &report, fail: fail, ignore: ignore)
        // Plays deleted while Last.fm answered are left out. A play Last.fm
        // took in this flush is due for ListenBrainz now.
        let forListenBrainz = dueAndWaiting(wantsListenBrainz
            ? unsent.filter { isStored($0) && $0.owesListenBrainz && !Self.awaitsPlayedTime($0, now: now) } : [])
        await flushListenBrainz(forListenBrainz.due, waiting: forListenBrainz.waiting, token: credentials.listenbrainzToken,
                                report: &report, fail: fail, refuse: refuse)

        for record in unsent where isStored(record) {
            let id = ObjectIdentifier(record)
            if let failure = failures[id] {
                RetryPolicy.recordFailure(on: record, error: failure.message, transient: failure.transient, now: now,
                                          minimumDelay: failure.minimumDelay)
            }
            if failures[id] != nil || refused.contains(id) { report.failed += 1 }
        }
        status.lastFlush = now
        save()
        return report
    }

    private func flushLastFM(
        _ due: [ScrobbleRecord], waiting: [ScrobbleRecord], sessionKey: String?,
        report: inout FlushReport, fail: ([ScrobbleRecord], Failure) -> Void, ignore: (ScrobbleRecord, Int) -> Void
    ) async {
        guard !status.lastfm.waitsForUser else { return }
        guard let lastfm, let sessionKey else {
            status.lastfm = .notConnected
            return
        }
        /// The key and the login are still the ones this flush started with.
        func isCurrent() -> Bool {
            self.lastfm?.apiKey == lastfm.apiKey && lastfmSession(credentials()) == sessionKey
        }
        /// Last.fm took a request without plays in this flush, so error 13
        /// is about a play, not the key (`signatureErrorRejectsKey`).
        var keyWorks = false
        var plan = SendPlan(due: due, waiting: waiting, size: Self.lastfmBatchSize)
        sending: while let next = plan.next() {
            if Task.isCancelled { return }
            // The key or the login changed mid-flush: the next flush sends
            // the rest with the new one.
            guard isCurrent() else { return }
            // Plays deleted while an earlier batch was out are left out.
            var batch = next
            batch.plays = batch.plays.filter(isStored)
            let plays = batch.plays
            guard !plays.isEmpty else { continue }
            do {
                let result = try await lastfm.scrobble(plays.map(\.scrobble), sessionKey: sessionKey)
                var tookSome = false
                for (index, record) in plays.enumerated() where isStored(record) {
                    let code = index < result.ignoredCodes.count ? result.ignoredCodes[index] : 0
                    switch code {
                    case 0:
                        record.lastfmSent = true
                        accepted(record)
                        report.lastfmSent += 1
                        tookSome = true
                    case Self.dailyLimitCode:
                        // Not the play's fault; Last.fm isn't asked again for a while.
                        fail([record], Failure(message: "Last.fm daily scrobble limit reached", transient: true,
                                               minimumDelay: Self.dailyLimitWait))
                    default:
                        // Ignored for a reason a retry won't change.
                        ignore(record, code)
                        tookSome = true
                    }
                }
                if isCurrent() { status.lastfm = .ok }
                // Saved now, so an app killed before the flush ends doesn't
                // send this batch again.
                save()
                // Over the daily limit Last.fm takes nothing, and the plays
                // waiting on it keep waiting.
                if let found = plan.noteAnswer(releasingWaits: tookSome) {
                    fail([found.play], Failure(message: found.message))
                }
            } catch {
                if Self.isCancellation(error) { return }
                // An answer about a key or login no longer in use.
                guard isCurrent() else { return }
                var error = error
                if (error as? LastFMError) == .invalidSignature, !keyWorks {
                    if let keyError = await signatureErrorRejectsKey(lastfm) {
                        error = keyError
                    } else {
                        keyWorks = true
                    }
                    if Task.isCancelled || !isCurrent() { return }
                }
                let lastfmError = error as? LastFMError
                if lastfmError?.code == 6 || (lastfmError == .invalidSignature && keyWorks) {
                    if let found = plan.noteAnswer(releasingWaits: false) {
                        fail([found.play], Failure(message: found.message))
                        status.lastfm = .ok
                    }
                    // Last.fm won't take something in this batch. Halves are
                    // sent until the play it won't take is alone; the rest
                    // go through.
                    if plays.count > 1 {
                        plan.split(plays)
                    } else {
                        fail(plays, Failure(message: Self.describe(error)))
                        // Last.fm answered and took the login: the problem
                        // is this play, which shows on it.
                        status.lastfm = .ok
                    }
                    continue
                }
                var waitingPlays = plays
                if RetryPolicy.mayBeCausedByAPlay(error) {
                    switch await handleServerError(error, on: batch, plan: &plan, fail: fail, isCurrent: isCurrent,
                                                   serviceAnswers: { await self.signatureErrorRejectsKey(lastfm) == nil },
                                                   serviceWorks: { self.status.lastfm = .ok }) {
                    case .keepSending: continue sending
                    case .quit: return
                    case .wait(let stopped): waitingPlays = stopped
                    }
                }
                if case .failing(let message)? = handleLastFM(error, from: lastfm) {
                    fail(waitingPlays, Failure(message: message, transient: RetryPolicy.isTransient(error)))
                }
                break sending
            }
        }
        if let held = plan.takeHeld() {
            fail(held.plays, Failure(message: held.message, transient: true))
        }
    }

    /// Error 13 says Last.fm's signature didn't match: the shared secret
    /// isn't the key's, or a play's text is signed differently on Last.fm's
    /// side. `auth.getToken` carries no play, so it tells which. Returns nil
    /// when the key works, else the check's error: 13 again for a wrong
    /// secret, or why the check couldn't run (offline). Also tells whether
    /// Last.fm answers at all.
    private func signatureErrorRejectsKey(_ client: LastFMClient) async -> Error? {
        do {
            _ = try await client.getToken()
            return nil
        } catch {
            return error
        }
    }

    private func flushListenBrainz(
        _ due: [ScrobbleRecord], waiting: [ScrobbleRecord], token: String?, report: inout FlushReport,
        fail: ([ScrobbleRecord], Failure) -> Void, refuse: (ScrobbleRecord, String) -> Void
    ) async {
        guard status.listenbrainz != .needsLogin else { return }
        guard let token else {
            status.listenbrainz = .notConnected
            return
        }
        /// The token is still the one this flush started with.
        func isCurrent() -> Bool { credentials().listenbrainzToken == token }
        var plan = SendPlan(due: due, waiting: waiting, size: Self.listenbrainzBatchSize)
        sending: while let next = plan.next() {
            if Task.isCancelled { return }
            // Disconnected or connected to another account mid-flush: the
            // next flush sends the rest with the new token.
            guard isCurrent() else { return }
            // Plays deleted while an earlier batch was out are left out.
            var batch = next
            batch.plays = batch.plays.filter(isStored)
            let plays = batch.plays
            guard !plays.isEmpty else { continue }
            do {
                let type: ListenType = plays.count == 1 ? .single : .import
                try await listenbrainz.submit(plays.map(\.scrobble), as: type, token: token)
                for record in plays where isStored(record) {
                    record.listenbrainzSent = true
                    accepted(record)
                    report.listenbrainzSent += 1
                }
                if isCurrent() { status.listenbrainz = .ok }
                save()
                if let found = plan.noteAnswer(releasingWaits: true) {
                    fail([found.play], Failure(message: found.message))
                }
            } catch ListenBrainzError.badRequest(let message) where isCurrent() {
                if let found = plan.noteAnswer(releasingWaits: false) {
                    fail([found.play], Failure(message: found.message))
                    status.listenbrainz = .ok
                }
                if plays.count > 1 {
                    // One listen ListenBrainz won't take refuses the whole
                    // request. Halves are sent until each refused listen is
                    // alone; the rest go through.
                    plan.split(plays)
                } else if isStored(plays[0]) {
                    refuse(plays[0], Self.describe(ListenBrainzError.badRequest(message: message)))
                    // ListenBrainz answered and took the token: the problem
                    // is this listen, which shows on the play.
                    status.listenbrainz = .ok
                    save()
                }
            } catch {
                if Self.isCancellation(error) { return }
                // An answer about a token no longer in use.
                guard isCurrent() else { return }
                var waitingPlays = plays
                if RetryPolicy.mayBeCausedByAPlay(error) {
                    switch await handleServerError(error, on: batch, plan: &plan, fail: fail, isCurrent: isCurrent,
                                                   serviceAnswers: { await self.listenbrainzAnswers(token) },
                                                   serviceWorks: { self.status.listenbrainz = .ok }) {
                    case .keepSending: continue sending
                    case .quit: return
                    case .wait(let stopped): waitingPlays = stopped
                    }
                }
                if case .failing(let message) = handleListenBrainz(error) {
                    let delay: TimeInterval? = if case ListenBrainzError.rateLimited(let after) = error { after } else { nil }
                    fail(waitingPlays, Failure(message: message, transient: RetryPolicy.isTransient(error), minimumDelay: delay))
                }
                break sending
            }
        }
        if let held = plan.takeHeld() {
            fail(held.plays, Failure(message: held.message, transient: true))
        }
    }

    /// Whether ListenBrainz answers a request that carries no listen.
    private func listenbrainzAnswers(_ token: String) async -> Bool {
        do {
            _ = try await listenbrainz.validateToken(token)
            return true
        } catch {
            return false
        }
    }

    private enum AfterServerError {
        /// Go on with the next batch.
        case keepSending
        /// The service may be down: these plays wait, and sending stops.
        case wait([ScrobbleRecord])
        /// Cancelled, or the login changed: stop without blaming anything.
        case quit
    }

    /// A server error on `batch` (`RetryPolicy.mayBeCausedByAPlay`). Until
    /// its plays have waited the longest transient wait it's the service's
    /// problem. After that, if the service answers (a request this flush, or
    /// one that carries no play: `serviceAnswers`), the batch is split in
    /// halves to find the play the server fails on, which counts a try and
    /// leaves the service working (`serviceWorks`). If it doesn't answer,
    /// it's down and nothing counts.
    private func handleServerError(
        _ error: Error, on batch: SendPlan.Batch, plan: inout SendPlan, fail: ([ScrobbleRecord], Failure) -> Void,
        isCurrent: () -> Bool, serviceAnswers: () async -> Bool, serviceWorks: () -> Void
    ) async -> AfterServerError {
        let message = Self.describe(error)
        var step = plan.serverError(on: batch, message: message)
        if case .askService = step {
            let answers = await serviceAnswers()
            if Task.isCancelled || !isCurrent() { return .quit }
            guard answers else { return .wait(batch.plays) }
            plan.noteServiceAnswered()
            step = plan.serverError(on: batch, message: message)
        }
        switch step {
        case .keepGoing:
            return .keepSending
        case .badPlays(let plays, let waiting):
            fail(plays, Failure(message: message))
            fail(waiting, Failure(message: message, transient: true))
            if !plays.isEmpty { serviceWorks() }
            return .keepSending
        case .askService, .serviceDown:
            return .wait(batch.plays)
        }
    }

    /// What one flush sends to one service, in order: the due plays in
    /// batches, then, once the service takes a request, the plays that only
    /// waited because it couldn't be reached. A batch refused as a whole is
    /// split in halves to find the play it's about.
    private struct SendPlan {
        struct Batch {
            enum Role { case plain, firstHalf, secondHalf }
            var plays: [ScrobbleRecord]
            /// The halves of a batch split to find the play a server error
            /// is about.
            var role = Role.plain
        }

        enum ServerErrorStep {
            /// The batch was split, or set aside until its other half answers.
            case keepGoing
            /// The server error is about `plays`; `waiting` holds another
            /// one, searched in a later flush.
            case badPlays([ScrobbleRecord], waiting: [ScrobbleRecord])
            /// Whether the service answers decides: if it does, ask again
            /// after `noteServiceAnswered()`.
            case askService
            /// The service may be down: the batch waits.
            case serviceDown
        }

        private var batches: [Batch]
        private var waiting: [ScrobbleRecord]
        private let size: Int
        /// A first half that got a server error, until its other half
        /// answers.
        private var held: (plays: [ScrobbleRecord], message: String)?
        /// The service answered a request in this flush.
        private var serviceAnswered = false

        init(due: [ScrobbleRecord], waiting: [ScrobbleRecord], size: Int) {
            batches = due.chunked(into: size).map { Batch(plays: $0) }
            self.waiting = waiting
            self.size = size
        }

        mutating func next() -> Batch? {
            batches.isEmpty ? nil : batches.removeFirst()
        }

        /// Sends `plays` (two or more) in halves before anything else.
        mutating func split(_ plays: [ScrobbleRecord], findingServerError: Bool = false) {
            let half = plays.count / 2
            batches.insert(contentsOf: [
                Batch(plays: Array(plays[..<half]), role: findingServerError ? .firstHalf : .plain),
                Batch(plays: Array(plays[half...]), role: findingServerError ? .secondHalf : .plain),
            ], at: 0)
        }

        /// The service answered a request: it works. With `releasingWaits`
        /// (it took plays), the plays waiting on it go out too. Returns the
        /// play a held server error turns out to be about, once it's alone.
        mutating func noteAnswer(releasingWaits: Bool) -> (play: ScrobbleRecord, message: String)? {
            serviceAnswered = true
            if releasingWaits, !waiting.isEmpty {
                batches.append(contentsOf: waiting.chunked(into: size).map { Batch(plays: $0) })
                waiting = []
            }
            guard let held else { return nil }
            self.held = nil
            return isolate(held.plays).map { ($0, held.message) }
        }

        /// A request that carried no play got an answer: the service works.
        mutating func noteServiceAnswered() {
            serviceAnswered = true
        }

        /// A search starts only once the service answered in this flush, so
        /// within one a failing half holds a play the server fails on.
        mutating func serverError(on batch: Batch, message: String) -> ServerErrorStep {
            switch batch.role {
            case .firstHalf:
                held = ((held?.plays ?? []) + batch.plays, message)
                return .keepGoing
            case .secondHalf:
                guard let held else {
                    return isolate(batch.plays).map { .badPlays([$0], waiting: []) } ?? .keepGoing
                }
                self.held = nil
                return bothHalvesFailed(held.plays, batch.plays)
            case .plain:
                guard batch.plays.contains(where: RetryPolicy.reachedTransientCap) else { return .serviceDown }
                guard serviceAnswered else { return .askService }
                if batch.plays.count > 1 {
                    split(batch.plays, findingServerError: true)
                    return .keepGoing
                }
                return .badPlays(batch.plays, waiting: [])
            }
        }

        /// Each half holds a play the server fails on. A half of one play is
        /// that play. Of two larger halves the first is searched now and the
        /// second waits for a later flush, so each flush pins at least one
        /// play and the search costs a few requests, not one a play.
        private mutating func bothHalvesFailed(_ first: [ScrobbleRecord], _ second: [ScrobbleRecord]) -> ServerErrorStep {
            var bad: [ScrobbleRecord] = []
            var waiting: [ScrobbleRecord] = []
            var searching = false
            for half in [first, second] {
                if half.count == 1 {
                    bad.append(half[0])
                } else if !searching {
                    split(half, findingServerError: true)
                    searching = true
                } else {
                    waiting += half
                }
            }
            return .badPlays(bad, waiting: waiting)
        }

        /// A held half nothing resolved: it waits like the service was down.
        mutating func takeHeld() -> (plays: [ScrobbleRecord], message: String)? {
            defer { held = nil }
            return held
        }

        /// Splits `plays` to find the one a server error is about, or
        /// returns it once it's alone.
        private mutating func isolate(_ plays: [ScrobbleRecord]) -> ScrobbleRecord? {
            guard plays.count > 1 else { return plays.first }
            split(plays, findingServerError: true)
            return nil
        }
    }

    /// A service took the play, or answered that it never will. Its earlier
    /// failures stop counting, so they don't use up the tries of a service
    /// that still owes it, and its error goes away unless ListenBrainz
    /// refused it or Last.fm ignored it.
    private func accepted(_ record: ScrobbleRecord) {
        record.attempts = 0
        record.transientFailures = 0
        record.nextAttemptAt = nil
        record.retryAfter = nil
        record.lastError = record.listenbrainzRefusal ?? record.lastfmIgnoredReason
    }

    /// Why sending a play to a service failed in this flush.
    private struct Failure {
        var message: String
        /// The error wasn't the play's fault (`RetryPolicy.isTransient`).
        var transient = false
        /// A server's Retry-After.
        var minimumDelay: TimeInterval?

        /// One failure for a play both services failed: transient only if
        /// both were, showing the error that counts toward giving up.
        func combined(with other: Failure) -> Failure {
            Failure(
                message: transient || !other.transient ? other.message : message,
                transient: transient && other.transient,
                minimumDelay: max(minimumDelay ?? 0, other.minimumDelay ?? 0)
            )
        }
    }

    /// False once the record was deleted, saved or not. A deleted record's
    /// properties mustn't be read or written: SwiftData can crash.
    private func isStored(_ record: ScrobbleRecord) -> Bool {
        !record.isDeleted && record.modelContext != nil
    }

    /// The task was cancelled (an iOS background task ran out of time). Not
    /// the play's fault, and not a problem to show.
    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
    }

    /// The session to send with, if it belongs to the key in use.
    private func lastfmSession(_ credentials: Credentials) -> String? {
        guard let session = credentials.lastfmSessionKey else { return nil }
        if let madeWith = credentials.lastfmSessionAPIKey, madeWith != lastfm?.apiKey { return nil }
        return session
    }

    /// Updates the Last.fm status for an error and returns it. Returns nil,
    /// changing nothing, when the error came from a key that has since been
    /// replaced: it says nothing about the key in use now.
    @discardableResult
    private func handleLastFM(_ error: Error, from client: LastFMClient) -> ServiceState? {
        guard client.apiKey == lastfm?.apiKey else { return nil }
        let state: ServiceState
        switch error as? LastFMError {
        case .invalidSession:
            state = .needsLogin
        case let lastfmError? where lastfmError.rejectsAPIKey:
            let code = lastfmError.code ?? 10
            defaults.set(code, forKey: Self.rejectedCodeKey)
            state = .keyRejected(code: code)
            Log.queue.fault("Last.fm rejected the API key (error \(code)); Last.fm scrobbling is off")
        default:
            state = .failing(Self.describe(error))
        }
        status.lastfm = state
        return state
    }

    @discardableResult
    private func handleListenBrainz(_ error: Error) -> ServiceState {
        let state: ServiceState = (error as? ListenBrainzError) == .invalidToken
            ? .needsLogin
            : .failing(Self.describe(error))
        status.listenbrainz = state
        return state
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as LastFMError:
            switch error {
            case .serviceOffline: "Last.fm is offline"
            case .temporaryError: "Last.fm had a temporary error"
            case .invalidSignature: "Last.fm error 13: invalid signature"
            case .rateLimitExceeded: "Last.fm rate limit reached"
            case .api(let code, let message): "Last.fm error \(code): \(message)"
            case .httpStatus(let code): "Last.fm HTTP \(code)"
            default: "Last.fm: \(error)"
            }
        case let error as ListenBrainzError:
            switch error {
            case .rateLimited: "ListenBrainz rate limit reached"
            case .badRequest(let message):
                message.isEmpty ? "ListenBrainz rejected the listen" : "ListenBrainz rejected the listen: \(message)"
            case .httpStatus(let code): "ListenBrainz HTTP \(code)"
            default: "ListenBrainz: \(error)"
            }
        default:
            error.localizedDescription
        }
    }

    // MARK: Managing records

    /// Records still owed to a service that has credentials and hasn't given
    /// up. A live play whose ListenBrainz send is only waiting for the track
    /// to end doesn't count: nothing is wrong.
    public func pendingCount(now: Date = Date()) -> Int {
        let credentials = credentials()
        let wantsLastFM = lastfm != nil && lastfmSession(credentials) != nil && !status.lastfm.isKeyRejected
        let wantsListenBrainz = credentials.listenbrainzToken != nil
        let unsent = (try? unsentRecords(lastfm: wantsLastFM, listenbrainz: wantsListenBrainz)) ?? []
        return unsent.filter {
            (wantsLastFM && $0.owesLastFM)
                || (wantsListenBrainz && $0.owesListenBrainz && !Self.awaitsPlayedTime($0, now: now))
        }.count
    }

    /// Plays given up on. A play ListenBrainz refused or Last.fm ignored
    /// shows why on the play itself; it isn't counted here, since Retry All
    /// can't change it.
    public func failedCount() -> Int {
        let failed = #Predicate<ScrobbleRecord> { $0.permanentlyFailed == true }
        return (try? context.fetchCount(FetchDescriptor(predicate: failed))) ?? 0
    }

    /// Clears the failure state, a ListenBrainz refusal and a Last.fm
    /// ignore, so the next flush sends the record again.
    public func retryNow(_ record: ScrobbleRecord) {
        guard isStored(record) else { return }
        record.attempts = 0
        record.transientFailures = 0
        record.permanentlyFailed = false
        record.nextAttemptAt = nil
        record.retryAfter = nil
        record.lastError = nil
        record.listenbrainzRefusal = nil
        record.lastfmIgnored = nil
        save()
    }

    /// Deletes the play and remembers it for 30 days (`recentlyDeleted`), so
    /// a Recently Played check can tell it from a new play. Safe while a
    /// flush or MusicBrainz lookup runs: they leave deleted plays alone.
    public func delete(_ record: ScrobbleRecord, now: Date = Date()) {
        guard isStored(record) else { return }
        var deleted = deletedPlays(now: now)
        deleted.append(DeletedPlay(record.scrobble, deletedAt: now))
        if let data = try? JSONEncoder().encode(Array(deleted.suffix(Self.deletedPlayLimit))) {
            defaults.set(data, forKey: Self.deletedPlaysKey)
        }
        context.delete(record)
        save()
    }

    /// Plays deleted in the last 30 days, oldest deletion first. Recently
    /// Played only compares against stored plays, so without these it would
    /// store and send a deleted play again.
    public func recentlyDeleted(now: Date = Date()) -> [Scrobble] {
        deletedPlays(now: now).map(\.scrobble)
    }

    private func deletedPlays(now: Date) -> [DeletedPlay] {
        guard let data = defaults.data(forKey: Self.deletedPlaysKey),
              let plays = try? JSONDecoder().decode([DeletedPlay].self, from: data)
        else { return [] }
        return plays.filter { now.timeIntervalSince($0.deletedAt) < Self.deletedPlayMemory }
    }

    /// What's kept of a deleted play: enough to recognise it in Recently Played.
    private struct DeletedPlay: Codable {
        var artist: String
        var track: String
        var album: String?
        var albumArtist: String?
        var durationSec: Int?
        var listenedAt: Date
        var deletedAt: Date

        init(_ scrobble: Scrobble, deletedAt: Date) {
            artist = scrobble.artist
            track = scrobble.track
            album = scrobble.album
            albumArtist = scrobble.albumArtist
            durationSec = scrobble.durationSec
            listenedAt = scrobble.listenedAt
            self.deletedAt = deletedAt
        }

        var scrobble: Scrobble {
            Scrobble(artist: artist, track: track, album: album, albumArtist: albumArtist,
                     durationSec: durationSec, listenedAt: listenedAt)
        }
    }

    /// Turns Last.fm back on after it rejected the API key, for example once
    /// Last.fm fixed a problem on its side or the key was replaced. If Last.fm
    /// still rejects it, the next send turns it off again.
    public func resumeLastFM() {
        defaults.removeObject(forKey: Self.rejectedCodeKey)
        status.lastfm = .unknown
    }

    /// Switches to another API key (the user saved their own, or removed it
    /// and the build's key takes over). A different key gets a fresh start,
    /// so a rejection of the old one no longer applies.
    public func useLastFM(_ client: LastFMClient?) {
        lastfm = client
        defaults.removeObject(forKey: Self.rejectedCodeKey)
        status.lastfm = .unknown
    }

    /// Call when a Last.fm login or key check with `client` fails, so a
    /// rejected key is reported the same way as when sending.
    public func lastfmLoginFailed(_ error: Error, client: LastFMClient) {
        if (error as? LastFMError)?.rejectsAPIKey == true { handleLastFM(error, from: client) }
    }

    /// Call after a login, log out, connect or disconnect. A service whose
    /// login had expired is sent to again.
    public func credentialsChanged() {
        if !status.lastfm.isKeyRejected { status.lastfm = .unknown }
        status.listenbrainz = .unknown
    }

    /// Stored plays with `from <= listenedAt <= to`, optionally only from some
    /// capture paths. For the recap, the Siri questions and duplicate checks.
    public func scrobbles(from: Date, to: Date, sources: Set<ScrobbleSource>? = nil) -> [Scrobble] {
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.listenedAt >= from && $0.listenedAt <= to },
            sortBy: [SortDescriptor(\.listenedAt, order: .reverse)]
        )
        let records = (try? context.fetch(descriptor)) ?? []
        return records.filter { sources?.contains($0.source) ?? true }.map(\.scrobble)
    }

    /// The most recent stored play, with its MusicBrainz recording when known.
    public func latestScrobble() -> Scrobble? {
        var descriptor = FetchDescriptor<ScrobbleRecord>(sortBy: [SortDescriptor(\.listenedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.scrobble
    }

    /// Records not given up on that a service asked for still owes, oldest
    /// first. Only those services are asked about: with one service
    /// connected, every play stays unsent to the other, and reading that
    /// whole history every minute on the main actor is slow.
    private func unsentRecords(lastfm: Bool, listenbrainz: Bool) throws -> [ScrobbleRecord] {
        let predicate: Predicate<ScrobbleRecord>
        switch (lastfm, listenbrainz) {
        case (true, true):
            predicate = #Predicate {
                $0.permanentlyFailed == false
                    && (($0.lastfmSent == false && $0.lastfmIgnored == nil)
                        || ($0.listenbrainzSent == false && $0.listenbrainzRefusal == nil))
            }
        case (true, false):
            predicate = #Predicate { $0.permanentlyFailed == false && $0.lastfmSent == false && $0.lastfmIgnored == nil }
        case (false, true):
            predicate = #Predicate {
                $0.permanentlyFailed == false && $0.listenbrainzSent == false && $0.listenbrainzRefusal == nil
            }
        case (false, false):
            return []
        }
        return try context.fetch(FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.listenedAt)]))
    }

    private func save() {
        do {
            try context.save()
        } catch {
            Log.queue.error("Couldn't save the queue: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

private extension ServiceState {
    /// Sending is off until the user acts: the API key was refused, or the
    /// login expired.
    var waitsForUser: Bool { isKeyRejected || self == .needsLogin }
}
