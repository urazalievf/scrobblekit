import SwiftData
import XCTest
@testable import ScrobbleCore

/// Sending under bad conditions: no connection for days, accounts changing
/// mid-send, plays a service won't take.
@MainActor
final class QueueReliabilityTests: XCTestCase {
    private var container: ModelContainer!
    private var defaults: UserDefaults!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private nonisolated static var lbOK: StubTransport.Response { .json(#"{"status":"ok"}"#) }
    private nonisolated static var offline: StubTransport.Response { .failure(URLError(.notConnectedToInternet)) }

    override func setUpWithError() throws {
        container = try ModelContainerFactory.inMemory()
        defaults = MemoryDefaults()
    }

    private func queue(
        lastfm: any HTTPTransport, listenbrainz: any HTTPTransport,
        sessionKey: LockedBox<String?> = LockedBox("SK"), token: LockedBox<String?> = LockedBox("TOKEN")
    ) -> ScrobbleQueue {
        ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: listenbrainz),
            resolver: nil,
            credentials: { Credentials(lastfmSessionKey: sessionKey.value, listenbrainzToken: token.value) },
            defaults: defaults
        )
    }

    /// Stores `count` plays found in Recently Played, five minutes apart,
    /// oldest first, named "Track 1" to "Track <count>".
    private func store(_ count: Int) throws -> [ScrobbleRecord] {
        let records = (1...count).map { index in
            ScrobbleRecord(
                Scrobble(artist: "Artist", track: "Track \(index)", durationSec: 200,
                         listenedAt: now - Double((count - index + 1) * 300)),
                source: .poll, createdAt: now
            )
        }
        records.forEach(container.mainContext.insert)
        try container.mainContext.save()
        return records
    }

    // MARK: Q1: transient errors

    // Offline (or a service down) for days used to give every waiting play
    // up for good after its 10th try, about four days in.
    func testOfflineForAWeekNeverGivesUp() async throws {
        let clock = FakeClock(start: now)
        let online = LockedBox(false)
        let lastfm = ClosureTransport { request in
            online.value ? Self.lastfmAnswer(request.scrobbledTracks.count) : Self.offline
        }
        let lb = ClosureTransport { _ in online.value ? Self.lbOK : Self.offline }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try store(1)[0]

        let weekLater = clock.now() + 7 * 24 * 3600
        var flushes = 0
        var longestWait: TimeInterval = 0
        while clock.now() < weekLater {
            _ = await queue.flush(now: clock.now())
            flushes += 1
            guard !record.permanentlyFailed, let next = record.nextAttemptAt else { break }
            longestWait = max(longestWait, next.timeIntervalSince(clock.now()))
            clock.advance(by: next.timeIntervalSince(clock.now()) + 1)
        }

        XCTAssertFalse(record.permanentlyFailed)
        XCTAssertEqual(record.attempts, 0, "being offline isn't the play's fault")
        XCTAssertGreaterThanOrEqual(flushes, 30)
        XCTAssertLessThanOrEqual(longestWait, 3600, "tried at least once an hour")
        XCTAssertEqual(record.lastError, URLError(.notConnectedToInternet).localizedDescription)

        online.value = true
        _ = await queue.flush(now: clock.now())
        XCTAssertTrue(record.lastfmSent)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertNil(record.lastError)
        XCTAssertNil(record.nextAttemptAt)
    }

    // An error that says something is wrong with the play still gives it up
    // after ten tries, as before.
    func testPlayErrorsStillGiveUpAfterTen() async throws {
        let invalid = StubTransport.Response.json(#"{"error":6,"message":"Invalid parameters"}"#, status: 400)
        let lastfm = StubTransport(Array(repeating: invalid, count: 10))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let record = try store(1)[0]

        var clock = now
        for _ in 0..<10 {
            _ = await queue.flush(now: clock)
            clock = (record.nextAttemptAt ?? clock) + 1
        }
        XCTAssertEqual(lastfm.requests.count, 10)
        XCTAssertEqual(record.attempts, 10)
        XCTAssertTrue(record.permanentlyFailed)
        XCTAssertEqual(queue.failedCount(), 1)
    }

    func testTransientClassification() {
        let transient: [Error] = [
            URLError(.notConnectedToInternet), URLError(.timedOut), URLError(.networkConnectionLost),
            URLError(.cannotFindHost), URLError(.dnsLookupFailed),
            LastFMError.httpStatus(500), LastFMError.httpStatus(503),
            LastFMError(code: 11, message: "Service Offline"), LastFMError(code: 16, message: "Temporary error"),
            LastFMError(code: 29, message: "Rate limit exceeded"),
            ListenBrainzError.rateLimited(retryAfter: nil), ListenBrainzError.httpStatus(500), ListenBrainzError.httpStatus(503),
        ]
        for error in transient {
            XCTAssertTrue(RetryPolicy.isTransient(error), "\(error)")
        }
        let playErrors: [Error] = [
            LastFMError(code: 6, message: "Invalid parameters"), LastFMError.httpStatus(404), LastFMError.unexpectedResponse,
            ListenBrainzError.badRequest(message: "Value for track_name is too long."), ListenBrainzError.unexpectedResponse,
            URLError(.badServerResponse),
        ]
        for error in playErrors {
            XCTAssertFalse(RetryPolicy.isTransient(error), "\(error)")
        }
    }

    // Each failure that isn't the play's fault waits a little longer, up to
    // an hour; a Retry-After still lengthens it.
    func testTransientFailuresBackOffToAnHour() {
        let record = ScrobbleRecord(Scrobble(artist: "A", track: "B", listenedAt: now - 600), source: .poll, createdAt: now)
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            RetryPolicy.recordFailure(on: record, error: "offline", transient: true, now: now)
            waits.append(record.nextAttemptAt!.timeIntervalSince(now))
        }
        XCTAssertEqual(waits, [30, 120, 600, 3600, 3600, 3600])
        XCTAssertEqual(record.attempts, 0)
        XCTAssertFalse(record.permanentlyFailed)

        RetryPolicy.recordFailure(on: record, error: "busy", transient: true, now: now, minimumDelay: 7200)
        XCTAssertEqual(record.nextAttemptAt, now + 7200)
    }

    // MARK: Q2: plays Last.fm ignored

    // A play Last.fm answered but didn't count (too old, an ignored artist)
    // used to get a green "sent" badge without being on Last.fm.
    func testIgnoredTooOldIsNotSentButStopsRetrying() async throws {
        let lastfm = StubTransport(Self.lastfmAnswer(2, ignoredCodes: [0, 3]))
        let lb = StubTransport(Self.lbOK)
        let token = LockedBox<String?>(nil)
        let queue = queue(lastfm: lastfm, listenbrainz: lb, token: token)
        let records = try store(2)

        let report = await queue.flush(now: now)
        let ignored = records[1]
        XCTAssertTrue(records[0].lastfmSent)
        XCTAssertFalse(ignored.lastfmSent, "Last.fm didn't count it")
        XCTAssertEqual(ignored.lastfmIgnored, 3)
        XCTAssertTrue(ignored.lastfmGaveUp)
        XCTAssertFalse(ignored.owesLastFM)
        XCTAssertEqual(ignored.lastError, "Last.fm ignored it: too old")
        XCTAssertEqual(ignored.attempts, 0)
        XCTAssertNil(ignored.nextAttemptAt)
        XCTAssertTrue(RetryPolicy.isDue(ignored, now: now), "still owed to ListenBrainz")
        XCTAssertEqual(report.lastfmSent, 1)
        XCTAssertEqual(queue.pendingCount(now: now), 0, "nothing left for Last.fm")
        XCTAssertEqual(queue.failedCount(), 0)

        _ = await queue.flush(now: now + 3600)
        XCTAssertEqual(lastfm.requests.count, 1, "not sent to Last.fm again")

        token.value = "TOKEN"
        _ = await queue.flush(now: now + 7200)
        XCTAssertTrue(ignored.listenbrainzSent, "ListenBrainz still gets it")
        XCTAssertEqual(lastfm.requests.count, 1)
        XCTAssertEqual(ignored.lastError, "Last.fm ignored it: too old", "the reason still shows")
        XCTAssertFalse(RetryPolicy.isDue(ignored, now: now + 7200), "nothing left to send")

        queue.retryNow(ignored)
        XCTAssertNil(ignored.lastfmIgnored, "Retry asks Last.fm again")
        XCTAssertTrue(ignored.owesLastFM)
    }

    func testIgnoredReasons() {
        let record = ScrobbleRecord(Scrobble(artist: "A", track: "B", listenedAt: now), source: .poll, createdAt: now)
        XCTAssertNil(record.lastfmIgnoredReason)
        let reasons = [1, 2, 3, 4, 9].map { code -> String? in
            record.lastfmIgnored = code
            return record.lastfmIgnoredReason
        }
        XCTAssertEqual(reasons, [
            "Last.fm ignored it: artist ignored", "Last.fm ignored it: track ignored",
            "Last.fm ignored it: too old", "Last.fm ignored it: too new", "Last.fm ignored it (code 9)",
        ])
    }

    // MARK: Q3: accounts changing mid-send

    // Disconnecting ListenBrainz while a backlog went out used to send the
    // rest to the old account and mark it sent. The batch already out stays
    // sent; nothing more goes with the old token, and the rest waits for the
    // next account.
    func testDisconnectMidFlushStopsListenBrainzBatches() async throws {
        let token = LockedBox<String?>("OLD")
        let lb = GatedTransport(StubTransport(Self.lbOK, Self.lbOK, Self.lbOK))
        let queue = queue(lastfm: StubTransport(), listenbrainz: lb, sessionKey: LockedBox(nil), token: token)
        let records = try store(250)

        let flushing = Task { await queue.flush(now: now) }
        await lb.waitUntilHeld()
        token.value = nil
        queue.credentialsChanged()
        lb.release()
        let report = await flushing.value

        XCTAssertEqual(lb.inner.requests.map(\.authorization), ["Token OLD"], "no batch after the change")
        XCTAssertEqual(report.listenbrainzSent, 100, "the batch already out went to the old account")
        let rest = records.filter { !$0.listenbrainzSent }
        XCTAssertEqual(rest.count, 150)
        XCTAssertTrue(rest.allSatisfy { $0.attempts == 0 && $0.transientFailures == 0 && $0.lastError == nil })
        XCTAssertEqual(queue.status.listenbrainz, .unknown, "the old account's answer isn't the new state")

        token.value = "NEW"
        queue.credentialsChanged()
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(lb.inner.requests.map(\.authorization), ["Token OLD", "Token NEW", "Token NEW"])
        XCTAssertTrue(records.allSatisfy(\.listenbrainzSent))
    }

    func testLastFMLogoutMidFlushStops() async throws {
        let session = LockedBox<String?>("OLD")
        let lastfm = GatedTransport(StubTransport(Self.lastfmAnswer(50), Self.lastfmAnswer(50), Self.lastfmAnswer(20)))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), sessionKey: session, token: LockedBox(nil))
        let records = try store(120)

        let flushing = Task { await queue.flush(now: now) }
        await lastfm.waitUntilHeld()
        session.value = nil
        queue.credentialsChanged()
        lastfm.release()
        let report = await flushing.value

        XCTAssertEqual(lastfm.inner.requests.map { $0.formParameters["sk"] }, ["OLD"], "no batch after the logout")
        XCTAssertEqual(report.lastfmSent, 50)
        let rest = records.filter { !$0.lastfmSent }
        XCTAssertEqual(rest.count, 70)
        XCTAssertTrue(rest.allSatisfy { $0.attempts == 0 && $0.lastError == nil })
        XCTAssertEqual(queue.status.lastfm, .unknown)

        session.value = "NEW"
        queue.credentialsChanged()
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(lastfm.inner.requests.map { $0.formParameters["sk"] }, ["OLD", "NEW", "NEW"])
        XCTAssertTrue(records.allSatisfy(\.lastfmSent))
    }

    // The old login's "log in again" arriving after the user logged in anew
    // used to flag the new login as expired and stop sending.
    func testStaleLoginErrorDoesNotFlagNewLogin() async throws {
        let token = LockedBox<String?>("OLD")
        let lbUnauthorized = StubTransport.Response.json(#"{"code":401,"error":"Invalid token"}"#, status: 401)
        let lb = GatedTransport(StubTransport(lbUnauthorized, Self.lbOK))
        let listenbrainzOnly = queue(lastfm: StubTransport(), listenbrainz: lb, sessionKey: LockedBox(nil), token: token)
        let record = try store(1)[0]

        let flushing = Task { await listenbrainzOnly.flush(now: now) }
        await lb.waitUntilHeld()
        token.value = "NEW"
        listenbrainzOnly.credentialsChanged()
        lb.release()
        _ = await flushing.value
        XCTAssertNotEqual(listenbrainzOnly.status.listenbrainz, .needsLogin)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertNil(record.lastError)
        _ = await listenbrainzOnly.flush(now: now + 60)
        XCTAssertTrue(record.listenbrainzSent, "the new login sends it")

        let session = LockedBox<String?>("OLD")
        let expired = StubTransport.Response.json(#"{"error":9,"message":"Invalid session key"}"#, status: 403)
        let lastfm = GatedTransport(StubTransport(expired, Self.lastfmAnswer(1)))
        let lastfmOnly = queue(lastfm: lastfm, listenbrainz: StubTransport(), sessionKey: session, token: LockedBox(nil))

        let sending = Task { await lastfmOnly.flush(now: now) }
        await lastfm.waitUntilHeld()
        session.value = "NEW"
        lastfmOnly.credentialsChanged()
        lastfm.release()
        _ = await sending.value
        XCTAssertNotEqual(lastfmOnly.status.lastfm, .needsLogin)
        XCTAssertEqual(record.attempts, 0)
        _ = await lastfmOnly.flush(now: now + 60)
        XCTAssertTrue(record.lastfmSent, "the new login sends it")
    }

    // The same for now playing, which also goes to the current account.
    func testStaleNowPlayingErrorDoesNotFlagNewLogin() async throws {
        let token = LockedBox<String?>("OLD")
        let session = LockedBox<String?>("OLD")
        let lastfm = GatedTransport(StubTransport(.json(#"{"error":9,"message":"Invalid session key"}"#, status: 403)))
        let lb = StubTransport(Self.lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb, sessionKey: session, token: token)
        let playing = Scrobble(artist: "Artist", track: "Track", durationSec: 200, listenedAt: now)

        let sending = Task { await queue.sendNowPlaying(playing) }
        await lastfm.waitUntilHeld()
        token.value = "NEW"
        session.value = "NEW"
        queue.credentialsChanged()
        lastfm.release()
        await sending.value
        XCTAssertEqual(queue.status.lastfm, .unknown, "the old session's answer is ignored")
        XCTAssertEqual(lb.requests.map(\.authorization), ["Token NEW"])
    }

    // MARK: Q4: one bad play in a Last.fm batch

    private nonisolated static var invalidParameters: StubTransport.Response {
        .json(#"{"error":6,"message":"Invalid parameters"}"#, status: 400)
    }
    private nonisolated static var invalidSignature: StubTransport.Response {
        .json(#"{"error":13,"message":"Invalid method signature supplied"}"#, status: 403)
    }
    private nonisolated static var token: StubTransport.Response { .json(#"{"token":"t"}"#) }

    // One play Last.fm won't take used to fail its whole batch of 50, ten
    // times over, and then all 50 were given up on.
    func testLastFMError6SplitsBatch() async throws {
        let lastfm = ClosureTransport { request in
            let tracks = request.scrobbledTracks
            return tracks.contains("Track 17") ? Self.invalidParameters : Self.lastfmAnswer(tracks.count)
        }
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let records = try store(50)

        let report = await queue.flush(now: now)
        let bad = records[16]
        XCTAssertEqual(report.lastfmSent, 49)
        XCTAssertEqual(records.filter(\.lastfmSent).count, 49)
        XCTAssertFalse(bad.lastfmSent)
        XCTAssertEqual(bad.attempts, 1, "one failed attempt, for this play only")
        XCTAssertEqual(bad.lastError, "Last.fm error 6: Invalid parameters")
        XCTAssertFalse(bad.permanentlyFailed)
        XCTAssertTrue(records.filter { $0 !== bad }.allSatisfy { $0.attempts == 0 && $0.lastError == nil })
        XCTAssertLessThanOrEqual(lastfm.requests.count, 13, "halves, not one request per play")
        XCTAssertEqual(queue.status.lastfm, .ok, "Last.fm works; one play has a problem")
    }

    // Error 13 means the signature didn't match: a wrong shared secret, or
    // text in one play that Last.fm signs differently. It used to switch
    // Last.fm off for good either way.
    func testError13OnScrobbleChecksKeyBeforeStopping() async throws {
        let lastfm = ClosureTransport { request in
            if request.lastfmMethod == "auth.getToken" { return Self.token }
            let tracks = request.scrobbledTracks
            return tracks.contains("Track 17") ? Self.invalidSignature : Self.lastfmAnswer(tracks.count)
        }
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let records = try store(50)

        _ = await queue.flush(now: now)
        XCTAssertNotEqual(queue.status.lastfm, .keyRejected(code: 13))
        XCTAssertEqual(defaults.integer(forKey: "lastfm.apiKeyRejectedCode"), 0)
        XCTAssertEqual(lastfm.requests.filter { $0.lastfmMethod == "auth.getToken" }.count, 1, "the key is checked once")
        XCTAssertEqual(records.filter(\.lastfmSent).count, 49, "the batch was split")
        XCTAssertFalse(records[16].lastfmSent)
        XCTAssertEqual(records[16].attempts, 1, "a single play still answering 13 fails alone")
        XCTAssertFalse(records[16].permanentlyFailed)
    }

    // The key check can't run while offline: nothing is switched off, and
    // the plays are tried again later without using up their tries.
    func testError13WhileOfflineIsRetriedLater() async throws {
        let lastfm = StubTransport(Self.invalidSignature, Self.offline)
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let record = try store(1)[0]

        _ = await queue.flush(now: now)
        XCTAssertNotEqual(queue.status.lastfm, .keyRejected(code: 13))
        XCTAssertFalse(record.lastfmSent)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertNotNil(record.nextAttemptAt)
    }

    func testError13OnNowPlayingChecksKey() async throws {
        let playing = Scrobble(artist: "Artist", track: "Track", durationSec: 200, listenedAt: now)
        let keyWorks = StubTransport(Self.invalidSignature, Self.token)
        let one = queue(lastfm: keyWorks, listenbrainz: StubTransport(), token: LockedBox(nil))
        await one.sendNowPlaying(playing)
        XCTAssertEqual(keyWorks.requests.count, 2)
        XCTAssertFalse(one.status.lastfm.isKeyRejected, "one track's text, not the key")

        let wrongSecret = StubTransport(Self.invalidSignature, Self.invalidSignature)
        let other = queue(lastfm: wrongSecret, listenbrainz: StubTransport(), token: LockedBox(nil))
        await other.sendNowPlaying(playing)
        XCTAssertEqual(other.status.lastfm, .keyRejected(code: 13))
    }

    // A blank artist or track makes Last.fm refuse the play (error 6); it's
    // not stored at all.
    func testEnqueueRejectsBlankArtistOrTrack() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        for (artist, track) in [("  ", "Track"), ("Artist", " \n"), ("", "")] {
            do {
                try await queue.enqueue(Scrobble(artist: artist, track: track, listenedAt: now), source: .mac, now: now)
                XCTFail("stored a play without \(artist.isEmpty ? "an artist" : "a track")")
            } catch {
                XCTAssertEqual(error as? ScrobbleQueueError, .missingArtistOrTrack)
            }
        }
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<ScrobbleRecord>()), 0)
    }

    // MARK: Q5: the failed headline, and short Repeat One plays

    // One play ListenBrainz refused kept "1 scrobble failed" in red for good,
    // and Retry All (which retries given-up plays) couldn't clear it. The
    // refusal shows on the play instead.
    func testRefusedPlayNotCountedAsFailed() async throws {
        let refused = StubTransport.Response.json(#"{"code":400,"error":"Value for track_name is too long."}"#, status: 400)
        let queue = queue(lastfm: StubTransport(Self.lastfmAnswer(1)), listenbrainz: StubTransport(refused))
        let records = try store(2)
        records[0].permanentlyFailed = true

        _ = await queue.flush(now: now)
        XCTAssertNotNil(records[1].listenbrainzRefusal)
        XCTAssertTrue(records[1].lastfmSent)
        XCTAssertEqual(queue.failedCount(), 1, "only the play given up on")
    }

    /// 12:00:00 in some minute: `now` is a whole minute.
    private var minuteStart: Date { now }

    private func live(at seconds: TimeInterval, duration: Int? = 45) -> Scrobble {
        Scrobble(artist: "Artist", track: "Short", durationSec: duration, listenedAt: minuteStart + seconds)
    }

    private func storedCount() throws -> Int {
        try container.mainContext.fetchCount(FetchDescriptor<ScrobbleRecord>())
    }

    // Repeat One on a 30-59 s track plays it twice in one minute; the two
    // plays used to merge into one.
    func testTwoLivePlaysOfShortTrackInSameMinuteBothKept() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        XCTAssertEqual(Int(minuteStart.timeIntervalSince1970) % 60, 0)

        try await queue.enqueue(live(at: 5), source: .mac, now: now)
        try await queue.enqueue(live(at: 50), source: .mac, now: now)
        XCTAssertEqual(try storedCount(), 2, "two plays, 45 s apart")

        // The same play reported again, a few seconds off, is still one play.
        try await queue.enqueue(live(at: 8), source: .mac, now: now)
        XCTAssertEqual(try storedCount(), 2)
        // A replay starts a bit under the stored length after the first: the
        // length is rounded to whole seconds.
        try await queue.enqueue(live(at: 0.4, duration: 30).renamed("Thirty"), source: .foreground, now: now)
        try await queue.enqueue(live(at: 29.9, duration: 30).renamed("Thirty"), source: .foreground, now: now)
        XCTAssertEqual(try storedCount(), 4)
    }

    func testPollAndLivePlayInSameMinuteStillMerge() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let first = try await queue.enqueue(live(at: 5), source: .mac, now: now)
        let found = try await queue.enqueue(live(at: 50), source: .poll, now: now)
        XCTAssertTrue(found === first, "Recently Played found the play already captured")
        XCTAssertEqual(try storedCount(), 1)

        // Unknown length: live plays under 30 s apart are one play.
        try await queue.enqueue(live(at: 0, duration: nil).renamed("Unknown"), source: .mac, now: now)
        try await queue.enqueue(live(at: 20, duration: nil).renamed("Unknown"), source: .mac, now: now)
        try await queue.enqueue(live(at: 55, duration: nil).renamed("Unknown"), source: .mac, now: now)
        XCTAssertEqual(try storedCount(), 3)
    }

    // With two plays of one track in a minute, a played time goes to the
    // play it belongs to.
    func testPlayedTimeGoesToTheRightRepeat() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let first = try await queue.enqueue(live(at: 5), source: .mac, now: now)
        let second = try await queue.enqueue(live(at: 50), source: .mac, now: now)

        var ended = live(at: 50)
        ended.playedSec = 44
        queue.recordPlayedTime(ended)
        XCTAssertNil(first.playedSec)
        XCTAssertEqual(second.playedSec, 44)
    }
}

// MARK: - Helpers

extension QueueReliabilityTests {
    /// Last.fm's answer to a `track.scrobble` of `count` plays: each accepted,
    /// or ignored with its code in `ignoredCodes`.
    nonisolated static func lastfmAnswer(_ count: Int, ignoredCodes: [Int]? = nil) -> StubTransport.Response {
        let codes = ignoredCodes ?? Array(repeating: 0, count: count)
        let items = codes.map { ##"{"ignoredMessage":{"code":"\##($0)","#text":""}}"## }.joined(separator: ",")
        let ignored = codes.filter { $0 != 0 }.count
        return .json(##"{"scrobbles":{"@attr":{"accepted":\##(count - ignored),"ignored":\##(ignored)},"scrobble":[\##(items)]}}"##)
    }
}

/// Answers each request with what `respond` returns for it, for tests whose
/// answer depends on the request (which plays it carries, whether the
/// network is up).
private final class ClosureTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let respond: @Sendable (URLRequest) -> StubTransport.Response

    var requests: [URLRequest] { lock.withLock { recorded } }

    init(_ respond: @escaping @Sendable (URLRequest) -> StubTransport.Response) {
        self.respond = respond
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        let response = respond(request)
        if let error = response.error { throw error }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers
        )!
        return (response.body, http)
    }
}

private extension Scrobble {
    func renamed(_ track: String) -> Scrobble {
        var copy = self
        copy.track = track
        return copy
    }
}

private extension URLRequest {
    /// The track names in a Last.fm `track.scrobble` request, in order.
    var scrobbledTracks: [String] {
        let parameters = formParameters
        return (0..<LastFMClient.maxBatchSize).compactMap { parameters["track[\($0)]"] }
    }

    /// The Last.fm method the request calls.
    var lastfmMethod: String? { formParameters["method"] }

    var authorization: String? { value(forHTTPHeaderField: "Authorization") }
}
