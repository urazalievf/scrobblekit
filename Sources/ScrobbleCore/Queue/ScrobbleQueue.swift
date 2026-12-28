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
    /// The last send failed and will be retried; the text says why in plain
    /// words, for the account screen.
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
    /// How long after a service took a play a server error on a play sent
    /// alone is still that play's, not an outage (`SendPlan`).
    static let recentlyTookWindow: TimeInterval = 15 * 60
    /// How long after a play sent alone failed, with nothing taken, a
    /// service counts as down without sending another (`SendPlan.probe`).
    private static let probeRest: TimeInterval = 60 * 60
    /// The longest a server's Retry-After holds all of a service's plays.
    private static let longestServiceHold: TimeInterval = 24 * 60 * 60
    /// How long Last.fm's rate limit holds all its plays. Last.fm gives no
    /// time. Its API terms average requests over 5 minutes.
    static let lastfmRateLimitHold: TimeInterval = 5 * 60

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
    /// for a login replaced meanwhile is ignored. A service that asked the
    /// queue to wait (`isHeld`) isn't sent one, and a now-playing update it
    /// answers that way holds its plays too.
    public func sendNowPlaying(_ scrobble: Scrobble, now: Date = Date()) async {
        if let lastfm, let sessionKey = lastfmSession(credentials()), !status.lastfm.waitsForUser,
           !isHeld(.lastfm, now: now) {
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
                    if Self.isLastFMRateLimit(problem) { hold(.lastfm, for: Self.lastfmRateLimitHold, now: now) }
                }
            }
        }
        if let token = credentials().listenbrainzToken, status.listenbrainz != .needsLogin,
           !isHeld(.listenbrainz, now: now) {
            do {
                try await listenbrainz.submit([scrobble], as: .playingNow, token: token)
            } catch {
                if Self.isCancellation(error) { return }
                if credentials().listenbrainzToken == token {
                    handleListenBrainz(error)
                    if case ListenBrainzError.rateLimited(let after?) = error, after > 0 {
                        hold(.listenbrainz, for: after, now: now)
                    }
                }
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
    /// old login is ignored. A login stored while the flush ran doesn't show
    /// as not connected once it ends.
    ///
    /// Once a service takes a play, the plays waiting on it only because of
    /// transient errors go to it in the same flush, server-asked waits
    /// (Retry-After, Last.fm's daily limit) included: the service just showed
    /// it's back. A wait after a counted try is kept. ListenBrainz's
    /// Retry-After holds all its plays, not only the batch it answered: it
    /// isn't sent anything until the wait ends. Last.fm's rate limit (error
    /// 29) holds all of Last.fm's plays the same way, for 5 minutes.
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
        await flushLastFM(forLastFM.due, waiting: forLastFM.waiting, sessionKey: sessionKey, now: now,
                          report: &report, fail: fail, ignore: ignore)
        // Plays deleted while Last.fm answered are left out. A play Last.fm
        // took in this flush is due for ListenBrainz now.
        let forListenBrainz = dueAndWaiting(wantsListenBrainz
            ? unsent.filter { isStored($0) && $0.owesListenBrainz && !Self.awaitsPlayedTime($0, now: now) } : [])
        await flushListenBrainz(forListenBrainz.due, waiting: forListenBrainz.waiting, token: credentials.listenbrainzToken,
                                now: now, report: &report, fail: fail, refuse: refuse)

        for record in unsent where isStored(record) {
            let id = ObjectIdentifier(record)
            if let failure = failures[id] {
                RetryPolicy.recordFailure(on: record, error: failure.message, givenUpError: failure.givenUpMessage,
                                          transient: failure.transient, now: now, minimumDelay: failure.minimumDelay)
            }
            if failures[id] != nil || refused.contains(id) { report.failed += 1 }
        }
        clearStaleNotConnected()
        status.lastFlush = now
        save()
        return report
    }

    /// The flush read the logins when it started. One stored since (a login
    /// or connect that finished while it sent) means the account is
    /// connected, whatever the flush found.
    private func clearStaleNotConnected() {
        let current = credentials()
        if status.lastfm == .notConnected, lastfm != nil, lastfmSession(current) != nil { status.lastfm = .unknown }
        if status.listenbrainz == .notConnected, current.listenbrainzToken != nil { status.listenbrainz = .unknown }
    }

    private func flushLastFM(
        _ due: [ScrobbleRecord], waiting: [ScrobbleRecord], sessionKey: String?, now: Date,
        report: inout FlushReport, fail: ([ScrobbleRecord], Failure) -> Void, ignore: (ScrobbleRecord, Int) -> Void
    ) async {
        guard !status.lastfm.waitsForUser else { return }
        guard let lastfm, let sessionKey else {
            status.lastfm = .notConnected
            return
        }
        // Last.fm said too many requests came from here: none of its plays
        // go until the wait ends, and Sync Now doesn't change that.
        guard !isHeld(.lastfm, now: now) else { return }
        /// The key and the login are still the ones this flush started with.
        func isCurrent() -> Bool {
            self.lastfm?.apiKey == lastfm.apiKey && lastfmSession(credentials()) == sessionKey
        }
        /// Last.fm took a request without plays in this flush, so error 13
        /// is about a play, not the key (`signatureErrorRejectsKey`).
        var keyWorks = false
        var plan = SendPlan(due: due, waiting: waiting, size: Self.lastfmBatchSize,
                            tookRecently: tookRecently(.lastfm, now: now), probeTurn: failedProbes(.lastfm),
                            probeFailedRecently: probeFailedRecently(.lastfm, now: now))
        sending: while let next = plan.next() {
            if Task.isCancelled { return }
            // The key or the login changed mid-flush: the next flush sends
            // the rest with the new one.
            guard isCurrent() else { return }
            // Plays deleted while an earlier batch was out are left out.
            var batch = next
            batch.plays = batch.plays.filter(isStored)
            let plays = batch.plays
            guard !plays.isEmpty else {
                plan.skipped(next)
                continue
            }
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
                        // Ignored for a reason a retry won't change. Not a
                        // play taken: Last.fm ignores a play this way even
                        // over its daily limit.
                        ignore(record, code)
                    }
                }
                if isCurrent() { status.lastfm = .ok }
                if tookSome { noteTookPlay(.lastfm, now: now) }
                // Saved now, so an app killed before the flush ends doesn't
                // send this batch again.
                save()
                // Over the daily limit Last.fm takes nothing, and the plays
                // waiting on it keep waiting, even when it ignored some.
                plan.noteAnswer(tookPlays: tookSome)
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
                // Plays deleted while the request or the key check was out
                // mustn't be read from here on: SwiftData can crash.
                batch.plays = plays.filter(isStored)
                let lastfmError = error as? LastFMError
                if lastfmError?.code == 6 || (lastfmError == .invalidSignature && keyWorks) {
                    plan.noteAnswer(tookPlays: false)
                    // Last.fm won't take something in this batch. Halves are
                    // sent until the play it won't take is alone; the rest
                    // go through. It's split as it was sent: deleted plays
                    // drop out of the halves when those are sent.
                    if plays.count > 1 {
                        plan.split(plays)
                    } else {
                        fail(plays, Failure(Self.describe(error, service: "Last.fm")))
                        // Last.fm answered and took the login: the problem
                        // is this play, which shows on it.
                        status.lastfm = .ok
                    }
                    continue
                }
                var waitingPlays = batch.plays
                if RetryPolicy.mayBeCausedByAPlay(error) {
                    switch plan.serverError(on: batch, message: Self.describe(error, service: "Last.fm")) {
                    case .keepGoing: continue sending
                    // Plays held from earlier batches may be gone too.
                    case .outage(let stopped): waitingPlays = stopped.filter(isStored)
                    }
                }
                if Self.isRetryOfBadPlays(waitingPlays, error) {
                    fail(waitingPlays, Failure(Self.describe(error, service: "Last.fm"), transient: true))
                } else if case .failing(let message)? = handleLastFM(error, from: lastfm) {
                    let delay: TimeInterval? = Self.isLastFMRateLimit(error) ? Self.lastfmRateLimitHold : nil
                    if let delay { hold(.lastfm, for: delay, now: now) }
                    fail(waitingPlays, Failure(Self.describe(error, service: "Last.fm", status: message),
                                               transient: RetryPolicy.isTransient(error), minimumDelay: delay))
                }
                break sending
            }
        }
        plan.finish(fail)
        if plan.probeFailed { noteFailedProbe(.lastfm, now: now) }
        if plan.newPlayFailedUnanswered { noteNewPlayFailed(.lastfm, now: now) }
    }

    /// Error 13 says Last.fm's signature didn't match: the shared secret
    /// isn't the key's, or a play's text is signed differently on Last.fm's
    /// side. `auth.getToken` carries no play, so it tells which. Returns nil
    /// when the key works, else the check's error: 13 again for a wrong
    /// secret, or why the check couldn't run (offline).
    private func signatureErrorRejectsKey(_ client: LastFMClient) async -> Error? {
        do {
            _ = try await client.getToken()
            return nil
        } catch {
            return error
        }
    }

    private func flushListenBrainz(
        _ due: [ScrobbleRecord], waiting: [ScrobbleRecord], token: String?, now: Date, report: inout FlushReport,
        fail: ([ScrobbleRecord], Failure) -> Void, refuse: (ScrobbleRecord, String) -> Void
    ) async {
        guard status.listenbrainz != .needsLogin else { return }
        guard let token else {
            status.listenbrainz = .notConnected
            return
        }
        /// The token is still the one this flush started with.
        func isCurrent() -> Bool { credentials().listenbrainzToken == token }
        // ListenBrainz asked to wait: none of its plays go until then, not
        // only the batch it answered, and Sync Now doesn't change that.
        guard !isHeld(.listenbrainz, now: now) else { return }
        var plan = SendPlan(due: due, waiting: waiting, size: Self.listenbrainzBatchSize,
                            tookRecently: tookRecently(.listenbrainz, now: now),
                            probeTurn: failedProbes(.listenbrainz),
                            probeFailedRecently: probeFailedRecently(.listenbrainz, now: now))
        sending: while let next = plan.next() {
            if Task.isCancelled { return }
            // Disconnected or connected to another account mid-flush: the
            // next flush sends the rest with the new token.
            guard isCurrent() else { return }
            // Plays deleted while an earlier batch was out are left out.
            var batch = next
            batch.plays = batch.plays.filter(isStored)
            let plays = batch.plays
            guard !plays.isEmpty else {
                plan.skipped(next)
                continue
            }
            do {
                let type: ListenType = plays.count == 1 ? .single : .import
                try await listenbrainz.submit(plays.map(\.scrobble), as: type, token: token)
                // Plays deleted while the request was out don't show the
                // service takes plays, as on Last.fm.
                var tookSome = false
                for record in plays where isStored(record) {
                    record.listenbrainzSent = true
                    accepted(record)
                    report.listenbrainzSent += 1
                    tookSome = true
                }
                if isCurrent() { status.listenbrainz = .ok }
                if tookSome { noteTookPlay(.listenbrainz, now: now) }
                save()
                plan.noteAnswer(tookPlays: tookSome)
            } catch ListenBrainzError.badRequest(let message) where isCurrent() {
                plan.noteAnswer(tookPlays: false)
                if plays.count > 1 {
                    // One listen ListenBrainz won't take refuses the whole
                    // request. Halves are sent until each refused listen is
                    // alone; the rest go through.
                    plan.split(plays)
                } else if isStored(plays[0]) {
                    Log.queue.error("ListenBrainz refused a listen: \(message, privacy: .public)")
                    refuse(plays[0], Self.describe(ListenBrainzError.badRequest(message: message), service: "ListenBrainz").waiting)
                    // ListenBrainz answered and took the token: the problem
                    // is this listen, which shows on the play.
                    status.listenbrainz = .ok
                    save()
                }
            } catch {
                if Self.isCancellation(error) { return }
                // An answer about a token no longer in use.
                guard isCurrent() else { return }
                // Plays deleted while the request was out mustn't be read
                // from here on: SwiftData can crash.
                batch.plays = plays.filter(isStored)
                var waitingPlays = batch.plays
                if RetryPolicy.mayBeCausedByAPlay(error) {
                    switch plan.serverError(on: batch, message: Self.describe(error, service: "ListenBrainz")) {
                    case .keepGoing: continue sending
                    // Plays held from earlier batches may be gone too.
                    case .outage(let stopped): waitingPlays = stopped.filter(isStored)
                    }
                }
                if Self.isRetryOfBadPlays(waitingPlays, error) {
                    fail(waitingPlays, Failure(Self.describe(error, service: "ListenBrainz"), transient: true))
                } else if case .failing(let message) = handleListenBrainz(error) {
                    let delay: TimeInterval? = if case ListenBrainzError.rateLimited(let after) = error { after } else { nil }
                    if let delay, delay > 0 { hold(.listenbrainz, for: delay, now: now) }
                    fail(waitingPlays, Failure(Self.describe(error, service: "ListenBrainz", status: message),
                                               transient: RetryPolicy.isTransient(error), minimumDelay: delay))
                }
                break sending
            }
        }
        plan.finish(fail)
        if plan.probeFailed { noteFailedProbe(.listenbrainz, now: now) }
        if plan.newPlayFailedUnanswered { noteNewPlayFailed(.listenbrainz, now: now) }
    }

    /// A server error, with nothing in this flush to show the service
    /// works, on plays that all counted a try before: most likely those
    /// plays again, so the service's status stays as it was instead of
    /// showing it failing while it works.
    private static func isRetryOfBadPlays(_ plays: [ScrobbleRecord], _ error: Error) -> Bool {
        RetryPolicy.mayBeCausedByAPlay(error) && !plays.isEmpty && plays.allSatisfy { $0.attempts > 0 }
    }

    /// What one flush sends to one service, in order: the due plays in
    /// batches, then, once the service takes a play, the plays that only
    /// waited because it couldn't be reached. A batch refused as a whole is
    /// split in halves to find the play it's about.
    ///
    /// A server error (`RetryPolicy.mayBeCausedByAPlay`) on plays that have
    /// waited the longest transient wait is searched the same way. A play
    /// it's pinned on counts a try only if the service took another play in
    /// this flush (`finish`): a request without plays being answered doesn't
    /// show the scrobble endpoint works. With nothing taken in the flush yet,
    /// one play of the batch goes alone first (`probe`): if it fails too,
    /// the service looks down, and its plays wait and sending stops after
    /// two requests. For an hour after that, until the service takes a play,
    /// a batch's server error is taken for the outage without another play
    /// alone. A search that ends before any play went through looks like an
    /// outage the same way.
    ///
    /// The exception is a play that counted a try before, sent alone: once
    /// pinned, a bad play is mostly retried on its own, and if that never
    /// counted it would take weeks to give up. It counts when the service
    /// took a play in the 15 minutes before this flush (`tookRecently`) and
    /// no play that never counted a try has had a server error since, in a
    /// flush where nothing was taken: that's an outage that began after the
    /// take, and an outage never counts a try.
    private struct SendPlan {
        struct Batch {
            enum Role { case plain, probe, firstHalf, secondHalf }
            var plays: [ScrobbleRecord]
            /// A play sent alone to tell a bad play from an outage, or the
            /// halves of a batch split to find the play a server error is
            /// about.
            var role = Role.plain
        }

        enum ServerErrorStep {
            /// The batch was split or set aside, or the play was pinned.
            case keepGoing
            /// No play went through in this flush, so the service may be
            /// down: these plays wait, and sending stops.
            case outage([ScrobbleRecord])
        }

        private var batches: [Batch]
        private var waiting: [ScrobbleRecord]
        private let size: Int
        /// The service took a play in the 15 minutes before this flush, and
        /// no outage was seen since (`ScrobbleQueue.tookRecently`).
        private let tookRecently: Bool
        /// The plays that had counted a try when the flush started. Read
        /// once, here: a play deleted later in the flush mustn't be read.
        private let countedBefore: Set<ObjectIdentifier>
        /// How many flushes in a row the play sent alone failed for this
        /// service; `probe` picks another play each time.
        private let probeTurn: Int
        /// A play sent alone failed in the hour before this flush, and the
        /// service took nothing since.
        private let probeFailedRecently: Bool
        /// The play sent alone failed too, with nothing taken in this flush.
        private(set) var probeFailed = false
        /// A batch with a play that never counted a try got a server error.
        private var newPlayFailed = false
        /// The rest of a batch whose play is out alone, until it answers.
        private var probing: (plays: [ScrobbleRecord], message: SendText)?
        /// A first half that got a server error, until its other half
        /// answers.
        private var held: (plays: [ScrobbleRecord], message: SendText)?
        /// The service took a play in this flush.
        private var tookAPlay = false
        /// Plays a server error was pinned on.
        private var pinned: [(play: ScrobbleRecord, message: SendText)] = []
        /// Halves holding a play a server error is about, searched in a
        /// later flush.
        private var setAside: [(plays: [ScrobbleRecord], message: SendText)] = []

        init(
            due: [ScrobbleRecord], waiting: [ScrobbleRecord], size: Int, tookRecently: Bool, probeTurn: Int,
            probeFailedRecently: Bool
        ) {
            batches = due.chunked(into: size).map { Batch(plays: $0) }
            self.waiting = waiting
            self.size = size
            self.tookRecently = tookRecently
            self.probeTurn = probeTurn
            self.probeFailedRecently = probeFailedRecently
            countedBefore = Set((due + waiting).filter { $0.attempts > 0 }.map(ObjectIdentifier.init))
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

        /// The service answered a request that carried plays, and took some
        /// that are still stored (`tookPlays`) or none. Taking plays shows
        /// it's back, so the plays waiting on it go out too. Any answer means
        /// the rest of a batch whose play went alone, or a held half, is what
        /// a server error is about.
        mutating func noteAnswer(tookPlays: Bool) {
            if tookPlays {
                tookAPlay = true
                if !waiting.isEmpty {
                    batches.append(contentsOf: waiting.chunked(into: size).map { Batch(plays: $0) })
                    waiting = []
                }
            }
            if let probing {
                self.probing = nil
                search(probing.plays, probing.message)
            }
            guard let held else { return }
            self.held = nil
            search(held.plays, held.message)
        }

        /// Every play of `batch` was deleted before it was sent. When it's
        /// a second half, the play a server error is about is in the first
        /// half, if it's still stored. The other batches leave nothing open:
        /// after a first half the second is searched, and a play sent alone
        /// goes out as soon as it's picked.
        mutating func skipped(_ batch: Batch) {
            guard batch.role == .secondHalf, let held else { return }
            self.held = nil
            search(held.plays, held.message)
        }

        mutating func serverError(on batch: Batch, message: SendText) -> ServerErrorStep {
            if batch.plays.contains(where: { !countedBefore.contains(ObjectIdentifier($0)) }) { newPlayFailed = true }
            /// Plays of the batch whose play went alone and failed.
            var resting: [ScrobbleRecord] = []
            switch batch.role {
            case .probe:
                probeFailed = true
                resting = probing?.plays ?? []
                probing = nil
                search(batch.plays, message)
            case .firstHalf:
                held = ((held?.plays ?? []) + batch.plays, message)
                return .keepGoing
            case .secondHalf:
                if let held {
                    self.held = nil
                    bothHalvesFailed(held, (batch.plays, message))
                } else {
                    search(batch.plays, message)
                }
            case .plain:
                guard batch.plays.contains(where: RetryPolicy.reachedTransientCap) else { return .outage(batch.plays) }
                if tookAPlay || batch.plays.count == 1 {
                    search(batch.plays, message)
                } else if probeFailedRecently {
                    return .outage(batch.plays)
                } else {
                    probe(batch.plays, message)
                }
            }
            guard !tookAPlay, !isSearching else { return .keepGoing }
            // The search is over and nothing went through. A pinned play
            // that still counts stays pinned for `finish`; the rest wait.
            let waits = pinned.filter { !counts($0.play) }.map(\.play) + resting + setAside.flatMap(\.plays)
            pinned = pinned.filter { counts($0.play) }
            setAside = []
            return waits.isEmpty ? .keepGoing : .outage(waits)
        }

        /// Sends one play of `plays` alone before anything else, to tell a
        /// play the server fails on from the service being down without a
        /// whole search: the newest play that never counted a try, the least
        /// likely to be the bad one. Each flush in a row whose play alone
        /// failed picks the next one (`probeTurn`), so a bad play can't pass
        /// for an outage for good.
        private mutating func probe(_ plays: [ScrobbleRecord], _ message: SendText) {
            let fresh = plays.filter { !countedBefore.contains(ObjectIdentifier($0)) }
            let candidates = Array((fresh.isEmpty ? plays : fresh).reversed())
            let play = candidates[probeTurn % candidates.count]
            probing = (plays.filter { $0 !== play }, message)
            batches.insert(Batch(plays: [play], role: .probe), at: 0)
        }

        /// A play a server error was pinned on counts a try if the service
        /// took a play in this flush, or if it took one in the 15 minutes
        /// before, this play had counted a try already and no play that
        /// never counted got a server error since.
        private func counts(_ play: ScrobbleRecord) -> Bool {
            tookAPlay || (tookRecently && !newPlayFailed && countedBefore.contains(ObjectIdentifier(play)))
        }

        /// A play that never counted a try got a server error and the
        /// service took nothing in this flush: it looks down.
        var newPlayFailedUnanswered: Bool { newPlayFailed && !tookAPlay }

        /// Ends the flush for this service. A pinned play counts a try
        /// (`counts`) or waits. Halves set aside, and a held half or the
        /// rest of a batch nothing resolved, wait like the service was down.
        mutating func finish(_ fail: ([ScrobbleRecord], Failure) -> Void) {
            for pin in pinned {
                fail([pin.play], Failure(pin.message, transient: !counts(pin.play)))
            }
            var unresolved = setAside
            if let held { unresolved.append(held) }
            if let probing { unresolved.append(probing) }
            for half in unresolved {
                fail(half.plays, Failure(half.message, transient: true))
            }
            pinned = []
            setAside = []
            held = nil
            probing = nil
        }

        /// Each half holds a play the server fails on, or the service is
        /// down. A half of one play is pinned. Of two larger halves the first
        /// is searched now and the second is set aside for a later flush, so
        /// each flush pins at least one play and the search costs a few
        /// requests, not one a play. A half whose plays were deleted while it
        /// was out is empty and holds nothing.
        private mutating func bothHalvesFailed(
            _ first: (plays: [ScrobbleRecord], message: SendText), _ second: (plays: [ScrobbleRecord], message: SendText)
        ) {
            var searching = false
            for half in [first, second] where !half.plays.isEmpty {
                if half.plays.count == 1 {
                    pinned.append((half.plays[0], half.message))
                } else if !searching {
                    split(half.plays, findingServerError: true)
                    searching = true
                } else {
                    setAside.append(half)
                }
            }
        }

        /// Splits `plays` to find the one a server error is about, or pins
        /// it once it's alone.
        private mutating func search(_ plays: [ScrobbleRecord], _ message: SendText) {
            if plays.count > 1 {
                split(plays, findingServerError: true)
            } else if let play = plays.first {
                pinned.append((play, message))
            }
        }

        /// A search still has a play alone or halves to send.
        private var isSearching: Bool {
            held != nil || probing != nil || batches.contains { $0.role != .plain }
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

    /// What a failed send says on a play: while the queue sends it again by
    /// itself, and once it's given up and waits for the user's Retry.
    private struct SendText {
        var waiting: String
        var givenUp: String
    }

    /// Why sending a play to a service failed in this flush.
    private struct Failure {
        var message: String
        /// What the play says once this failure gives it up, when that
        /// differs: it waits for the user then, not for the queue.
        var givenUpMessage: String?
        /// The error wasn't the play's fault (`RetryPolicy.isTransient`).
        var transient = false
        /// A server's Retry-After.
        var minimumDelay: TimeInterval?

        init(message: String, givenUpMessage: String? = nil, transient: Bool = false, minimumDelay: TimeInterval? = nil) {
            self.message = message
            self.givenUpMessage = givenUpMessage
            self.transient = transient
            self.minimumDelay = minimumDelay
        }

        init(_ text: SendText, transient: Bool = false, minimumDelay: TimeInterval? = nil) {
            self.init(message: text.waiting, givenUpMessage: text.givenUp, transient: transient, minimumDelay: minimumDelay)
        }

        /// One failure for a play both services failed: transient only if
        /// both were, showing the error that counts toward giving up.
        func combined(with other: Failure) -> Failure {
            let showsOther = transient || !other.transient
            return Failure(
                message: showsOther ? other.message : message,
                givenUpMessage: showsOther ? other.givenUpMessage : givenUpMessage,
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
            state = .failing(Self.describe(error, service: "Last.fm").waiting)
        }
        status.lastfm = state
        return state
    }

    @discardableResult
    private func handleListenBrainz(_ error: Error) -> ServiceState {
        let state: ServiceState = (error as? ListenBrainzError) == .invalidToken
            ? .needsLogin
            : .failing(Self.describe(error, service: "ListenBrainz").waiting)
        status.listenbrainz = state
        return state
    }

    /// What a play and the account screens say about a failed send: one
    /// plain line, without status codes or system error text. The queue
    /// sends again by itself, so it doesn't ask the user to.
    private static func describe(_ error: Error, service: String, status: String? = nil) -> SendText {
        SendText(waiting: status ?? ConnectionMessage.sendText(for: error, service: service),
                 givenUp: ConnectionMessage.text(for: error, service: service))
    }

    /// Last.fm said too many requests came from this address: error 29, or
    /// HTTP 429 without a Last.fm error.
    private static func isLastFMRateLimit(_ error: Error) -> Bool {
        guard let error = error as? LastFMError else { return false }
        return error == .rateLimitExceeded || error == .httpStatus(429)
    }

    private static func lastTookPlayKey(_ service: ServiceKind) -> String { "queue.lastTookPlay.\(service.rawValue)" }

    private static func newPlayFailedKey(_ service: ServiceKind) -> String { "queue.newPlayFailed.\(service.rawValue)" }

    /// The service took a play in the 15 minutes before `now`, and no play
    /// that never counted a try got a server error since in a flush where
    /// it took nothing (an outage that began after the take). Kept across
    /// launches; a time after `now` (the clock was set back) doesn't count.
    private func tookRecently(_ service: ServiceKind, now: Date) -> Bool {
        guard let last = defaults.object(forKey: Self.lastTookPlayKey(service)) as? Date else { return false }
        let age = now.timeIntervalSince(last)
        guard age >= 0 && age < Self.recentlyTookWindow else { return false }
        guard let failed = defaults.object(forKey: Self.newPlayFailedKey(service)) as? Date else { return true }
        // A failure dated after `now` was noted before the clock was set
        // back, so it came before the take, which is dated after it.
        return failed > now || last > failed
    }

    private func noteNewPlayFailed(_ service: ServiceKind, now: Date) {
        defaults.set(now, forKey: Self.newPlayFailedKey(service))
    }

    private func noteTookPlay(_ service: ServiceKind, now: Date) {
        defaults.set(now, forKey: Self.lastTookPlayKey(service))
        defaults.removeObject(forKey: Self.failedProbesKey(service))
        defaults.removeObject(forKey: Self.probeFailedKey(service))
    }

    private static func failedProbesKey(_ service: ServiceKind) -> String { "queue.failedProbes.\(service.rawValue)" }

    /// Flushes in a row in which the service failed the play sent alone to
    /// tell a bad play from an outage (`SendPlan.probe`), until it takes a
    /// play. Kept across launches, so each send probes another play even
    /// when the app is relaunched between sends.
    private func failedProbes(_ service: ServiceKind) -> Int {
        defaults.integer(forKey: Self.failedProbesKey(service))
    }

    private static func probeFailedKey(_ service: ServiceKind) -> String { "queue.probeFailed.\(service.rawValue)" }

    /// A play sent alone failed in the `probeRest` before `now`, and the
    /// service took nothing since. Kept across launches; a time after `now`
    /// (the clock was set back) doesn't count.
    private func probeFailedRecently(_ service: ServiceKind, now: Date) -> Bool {
        guard let failed = defaults.object(forKey: Self.probeFailedKey(service)) as? Date else { return false }
        let age = now.timeIntervalSince(failed)
        return age >= 0 && age < Self.probeRest
    }

    private func noteFailedProbe(_ service: ServiceKind, now: Date) {
        defaults.set(failedProbes(service) + 1, forKey: Self.failedProbesKey(service))
        defaults.set(now, forKey: Self.probeFailedKey(service))
    }

    private static func notBeforeKey(_ service: ServiceKind) -> String { "queue.notBefore.\(service.rawValue)" }

    /// The service asked (Retry-After) not to be sent plays before a time
    /// after `now`. Kept across launches; a time more than a day away (the
    /// clock was set back) doesn't hold.
    private func isHeld(_ service: ServiceKind, now: Date) -> Bool {
        guard let notBefore = defaults.object(forKey: Self.notBeforeKey(service)) as? Date else { return false }
        let left = notBefore.timeIntervalSince(now)
        return left > 0 && left <= Self.longestServiceHold
    }

    private func hold(_ service: ServiceKind, for delay: TimeInterval, now: Date) {
        let notBefore = now.addingTimeInterval(min(delay, Self.longestServiceHold))
        defaults.set(notBefore, forKey: Self.notBeforeKey(service))
    }

    /// Forgets what the queue learned about a service's health with the
    /// login it had: none of it is about the new one.
    private func forgetHealth(_ service: ServiceKind) {
        for key in [Self.lastTookPlayKey(service), Self.newPlayFailedKey(service), Self.failedProbesKey(service),
                    Self.probeFailedKey(service), Self.notBeforeKey(service)] {
            defaults.removeObject(forKey: key)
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

    /// Plays saved here that some service hasn't had yet and may still
    /// take: not given up on, and not ignored by Last.fm or refused by
    /// ListenBrainz there. Unlike `pendingCount`, which only counts what a
    /// connected account is owed, this includes plays waiting for an
    /// account to be connected.
    public func unsentCount() -> Int {
        let unsent = #Predicate<ScrobbleRecord> {
            $0.permanentlyFailed == false
                && (($0.lastfmSent == false && $0.lastfmIgnored == nil)
                    || ($0.listenbrainzSent == false && $0.listenbrainzRefusal == nil))
        }
        return (try? context.fetchCount(FetchDescriptor(predicate: unsent))) ?? 0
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

    /// Call after a login, log out, connect or disconnect on `service`. If
    /// its login had expired, it is sent to again. What the queue learned
    /// about the service with the old login is forgotten: a Retry-After
    /// wait, a play sent alone that failed, the time it last took a play.
    /// The new login starts fresh, so its plays don't wait up to an hour,
    /// or a day for a Retry-After, before the first send: the waits of the
    /// plays it's owed end too (`endWaits`).
    public func credentialsChanged(_ service: ServiceKind) {
        switch service {
        case .lastfm:
            if !status.lastfm.isKeyRejected { status.lastfm = .unknown }
        case .listenbrainz:
            status.listenbrainz = .unknown
        }
        forgetHealth(service)
        endWaits(service)
    }

    /// Makes the plays owed to `service` due now. A wait after a counted try
    /// is about the play, not the login, and is kept. A play has one wait
    /// for both services, so one that also waits on the other may be sent
    /// there once before its time. A wait that service asked for holds
    /// anyway (`isHeld`).
    private func endWaits(_ service: ServiceKind) {
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.nextAttemptAt != nil && $0.permanentlyFailed == false }
        )
        let waiting = ((try? context.fetch(descriptor)) ?? []).filter {
            (service == .lastfm ? $0.owesLastFM : $0.owesListenBrainz) && RetryPolicy.waitsOnlyOnTransientErrors($0)
        }
        guard !waiting.isEmpty else { return }
        for record in waiting {
            record.nextAttemptAt = nil
            record.retryAfter = nil
        }
        save()
    }

    /// Stored plays with `from <= listenedAt <= to`, optionally only from some
    /// capture paths. For the other-devices check: duplicates, and which of
    /// this Mac's plays Recently Played listed.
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
