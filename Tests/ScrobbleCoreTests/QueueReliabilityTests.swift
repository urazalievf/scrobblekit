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
    private nonisolated static var serverError: StubTransport.Response {
        StubTransport.Response(status: 500, body: Data("<html>Internal Server Error</html>".utf8))
    }
    private nonisolated static var validToken: StubTransport.Response {
        .json(#"{"code":200,"valid":true,"user_name":"me"}"#)
    }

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

    /// Stores a play heard five minutes before `time`, found in Recently
    /// Played.
    @discardableResult
    private func listen(_ track: String, at time: Date) -> ScrobbleRecord {
        let record = ScrobbleRecord(Scrobble(artist: "Artist", track: track, durationSec: 200, listenedAt: time - 300),
                                    source: .poll, createdAt: time)
        container.mainContext.insert(record)
        return record
    }

    // MARK: Plain error text

    // What a play and the account screens show about a failed send says what
    // happened in plain words: no HTTP status, error code or system text.
    func testSendErrorsAreSaidPlainly() async throws {
        let unavailable = StubTransport.Response(status: 503, body: Data("<html>Service Unavailable</html>".utf8))
        let refused = StubTransport.Response.json(
            #"{"code":400,"error":"Value for track_name is too long: 1,000 characters is over the 500 allowed."}"#, status: 400
        )
        let cases: [(lastfm: StubTransport.Response, listenbrainz: StubTransport.Response, said: String?)] = [
            (Self.offline, Self.offline, "You're offline. Plays are saved and send when you're back online."),
            (Self.serverError, unavailable, nil),
            (Self.invalidParameters, refused, nil),
            (.failure(URLError(.timedOut)), .failure(URLError(.cannotFindHost)), nil),
            (.json(#"{"error":29,"message":"Rate Limit Exceeded"}"#, status: 429), .json(#"{"code":429}"#, status: 429), nil),
        ]
        for (lastfm, listenbrainz, said) in cases {
            container = try ModelContainerFactory.inMemory()
            let queue = queue(lastfm: StubTransport(lastfm), listenbrainz: StubTransport(listenbrainz))
            let record = try store(1)[0]
            _ = await queue.flush(now: now)

            var texts = [record.lastError, record.listenbrainzRefusal].compactMap { $0 }
            for state in [queue.status.lastfm, queue.status.listenbrainz] {
                if case .failing(let message) = state { texts.append(message) }
            }
            XCTAssertFalse(texts.isEmpty)
            for text in texts {
                XCTAssertLessThanOrEqual(text.count, 90, text)
                XCTAssertFalse(text.contains("HTTP"), text)
                XCTAssertFalse(text.contains("error"), text)
                XCTAssertNil(text.range(of: #"\d"#, options: .regularExpression), "shows a code: \(text)")
            }
            if let said { XCTAssertEqual(record.lastError, said) }
        }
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
        XCTAssertEqual(record.lastError, "You're offline. Plays are saved and send when you're back online.")

        online.value = true
        _ = await queue.flush(now: clock.now())
        XCTAssertTrue(record.lastfmSent)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertNil(record.lastError)
        XCTAssertNil(record.nextAttemptAt)
        XCTAssertEqual(record.transientFailures, 0)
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
            LastFMError(code: 29, message: "Rate limit exceeded"), LastFMError(code: 8, message: "Operation failed"),
            URLError(.secureConnectionFailed),
            ListenBrainzError.rateLimited(retryAfter: nil), ListenBrainzError.httpStatus(500), ListenBrainzError.httpStatus(503),
            // A success the app can't read: a maintenance page.
            LastFMError.unexpectedResponse, ListenBrainzError.unexpectedResponse,
        ]
        for error in transient {
            XCTAssertTrue(RetryPolicy.isTransient(error), "\(error)")
        }
        let playErrors: [Error] = [
            LastFMError(code: 6, message: "Invalid parameters"), LastFMError.httpStatus(404),
            ListenBrainzError.badRequest(message: "Value for track_name is too long."), URLError(.badServerResponse),
        ]
        for error in playErrors {
            XCTAssertFalse(RetryPolicy.isTransient(error), "\(error)")
        }
    }

    // HTTP 500 and Last.fm's error 8 are transient, but one play can cause
    // them, so they're looked into once the plays have waited the longest
    // wait. A service that says it's offline or busy is believed, and so is
    // a gateway or maintenance page (502, 503, 504).
    func testServerErrors() {
        let serverErrors: [Error] = [
            LastFMError.httpStatus(500), LastFMError(code: 8, message: "Operation failed"), ListenBrainzError.httpStatus(500),
        ]
        XCTAssertTrue(serverErrors.allSatisfy(RetryPolicy.mayBeCausedByAPlay))
        let outages: [Error] = [502, 503, 504].flatMap { [LastFMError.httpStatus($0), ListenBrainzError.httpStatus($0)] as [Error] }
        XCTAssertTrue(outages.allSatisfy(RetryPolicy.isTransient))
        let others: [Error] = outages + [
            LastFMError(code: 11, message: ""), LastFMError(code: 16, message: ""), LastFMError(code: 29, message: ""),
            LastFMError.httpStatus(429), ListenBrainzError.rateLimited(retryAfter: nil), URLError(.notConnectedToInternet),
            LastFMError(code: 6, message: ""), ListenBrainzError.badRequest(message: ""),
        ]
        for error in others {
            XCTAssertFalse(RetryPolicy.mayBeCausedByAPlay(error), "\(error)")
        }

        let record = ScrobbleRecord(Scrobble(artist: "A", track: "B", listenedAt: now - 600), source: .poll, createdAt: now)
        XCTAssertFalse(RetryPolicy.waitsOnlyOnTransientErrors(record), "never failed")
        for failure in 1...RetryPolicy.transientSchedule.count {
            XCTAssertFalse(RetryPolicy.reachedTransientCap(record))
            RetryPolicy.recordFailure(on: record, error: "HTTP 500", transient: true, now: now)
            XCTAssertEqual(record.transientFailures, failure)
        }
        XCTAssertTrue(RetryPolicy.reachedTransientCap(record))
        XCTAssertTrue(RetryPolicy.waitsOnlyOnTransientErrors(record))
        RetryPolicy.recordFailure(on: record, error: "bad play", now: now)
        XCTAssertFalse(RetryPolicy.waitsOnlyOnTransientErrors(record), "a failure that counts keeps its wait")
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

    // A play both services failed in one flush gets one failure; it counts
    // as an attempt when either error was about the play, with that error.
    func testPlayErrorAndOfflineInOneFlushCountOneAttempt() async throws {
        let queue = queue(lastfm: StubTransport(Self.invalidParameters), listenbrainz: StubTransport(Self.offline))
        let record = try store(1)[0]
        _ = await queue.flush(now: now)
        XCTAssertEqual(record.attempts, 1)
        XCTAssertEqual(record.transientFailures, 0)
        XCTAssertEqual(record.lastError, "Last.fm refused this request.")
        XCTAssertEqual(record.nextAttemptAt, now + 30)
    }

    // A server error (HTTP 5xx) caused by one play used to fail its whole
    // batch every hour, for good, without ever giving it up. Once the plays
    // have waited the longest transient wait, the batch is split to find it.
    func testServerErrorOnOnePlayIsFoundAfterTheCap() async throws {
        let lastfm = ClosureTransport { request in
            if request.lastfmMethod == "auth.getToken" { return Self.token }
            let tracks = request.scrobbledTracks
            return tracks.contains("Track 17") ? Self.serverError : Self.lastfmAnswer(tracks.count)
        }
        let lb = ClosureTransport { request in
            if request.url?.lastPathComponent == "validate-token" { return Self.validToken }
            return request.listenedTracks.contains("Track 17") ? Self.serverError : Self.lbOK
        }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try store(100)
        let bad = records[16]
        var clock = now

        for _ in 1...RetryPolicy.transientSchedule.count {
            _ = await queue.flush(now: clock)
            clock = bad.nextAttemptAt! + 1
        }
        XCTAssertTrue(records.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent && $0.attempts == 0 },
                      "until the longest wait, a server error is the service's")

        _ = await queue.flush(now: clock)
        let others = records.filter { $0 !== bad }
        XCTAssertTrue(others.allSatisfy { $0.lastfmSent && $0.listenbrainzSent }, "the other 99 are sent")
        XCTAssertEqual(bad.attempts, 1, "the play the server fails on counts a try")
        XCTAssertFalse(bad.lastfmSent)

        // Alone, with nothing taken in the last 15 minutes, it can't be told
        // from an outage: it waits without counting.
        let sixteenMinutes: TimeInterval = 16 * 60
        clock = clock + sixteenMinutes
        _ = await queue.flush(now: clock)
        XCTAssertEqual(bad.attempts, 1, "nothing else went through")

        // With other plays going out in the same flush, it keeps counting
        // until it's given up after the usual ten.
        var flushes = 0
        while !bad.permanentlyFailed, flushes < 30 {
            clock = bad.nextAttemptAt! + 1
            listen("Fresh \(flushes)", at: clock)
            _ = await queue.flush(now: clock)
            flushes += 1
        }
        XCTAssertTrue(bad.permanentlyFailed)
        XCTAssertEqual(bad.attempts, RetryPolicy.maxAttempts)
    }

    // A service that answers every request with a server error is down:
    // nothing counts against the plays, however long it lasts, and looking
    // for a bad play costs at most one request more a flush (`probeCost`).
    func testServiceDownNeverCountsAttempts() async throws {
        let lastfm = ClosureTransport { _ in Self.serverError }
        let lb = ClosureTransport { _ in Self.serverError }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        var records = try store(10)
        var clock = now
        let end = now + 3 * 24 * 3600
        var flushes = 0
        while clock < end {
            if flushes == 20 {
                // A play heard during the outage, waiting on its own.
                let late = ScrobbleRecord(Scrobble(artist: "Artist", track: "Late", durationSec: 200, listenedAt: clock - 300),
                                          source: .poll, createdAt: clock)
                container.mainContext.insert(late)
                records.append(late)
            }
            _ = await queue.flush(now: clock)
            flushes += 1
            clock = records.compactMap(\.nextAttemptAt).min()! + 1
        }
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.permanentlyFailed })
        XCTAssertTrue(records.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent })
        XCTAssertLessThanOrEqual(lastfm.requests.count, flushes * Self.probeCost)
        XCTAssertLessThanOrEqual(lb.requests.count, flushes * Self.probeCost)
    }

    /// The most requests one flush sends to a service whose every send
    /// fails with HTTP 500, for plays that fit in one batch: the batch, then
    /// one play alone.
    private static let probeCost = 2

    // Some outages hit only the scrobble endpoint: ListenBrainz has answered
    // submit-listens with 500 while validate-token worked. A request without
    // plays answering proves nothing, so nothing counts until the endpoint
    // takes a play.
    func testScrobbleEndpointDownWhileCheckWorksNeverCounts() async throws {
        let lastfm = ClosureTransport { request in
            request.lastfmMethod == "auth.getToken" ? Self.token : Self.serverError
        }
        let lb = ClosureTransport { request in
            request.url?.lastPathComponent == "validate-token" ? Self.validToken : Self.serverError
        }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        var records = try store(30)
        var clock = now
        var flushes = 0
        while clock < now + 5 * 24 * 3600 {
            // A play heard about once a day.
            if flushes % 24 == 23 { records.append(listen("Heard \(flushes)", at: clock)) }
            _ = await queue.flush(now: clock)
            flushes += 1
            clock = records.compactMap(\.nextAttemptAt).min()! + 1
        }
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.permanentlyFailed }, "nothing counts")
        XCTAssertTrue(records.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent })
        XCTAssertLessThanOrEqual(lastfm.requests.count, flushes * Self.probeCost)
        XCTAssertLessThanOrEqual(lb.requests.count, flushes * Self.probeCost)
        XCTAssertEqual(queue.status.lastfm, .failing("Last.fm isn't answering. ScrobbleKit will try again."))
        XCTAssertEqual(queue.status.listenbrainz, .failing("ListenBrainz isn't answering. ScrobbleKit will try again."))
    }

    // Two plays the server fails on in one batch used to look like an outage
    // at every split, so the batch, good plays and all, waited hourly for
    // good. While the service answers, each flush searches on until it pins
    // a play; down, nothing counts.
    func testTwoServerErrorPlaysInOneBatchAreBothFound() async throws {
        let badTracks: Set = ["Track 3", "Track 40"]
        let down = LockedBox(true)
        let lastfm = ClosureTransport { request in
            if down.value { return Self.serverError }
            if request.lastfmMethod == "auth.getToken" { return Self.token }
            let tracks = request.scrobbledTracks
            return badTracks.isDisjoint(with: tracks) ? Self.lastfmAnswer(tracks.count) : Self.serverError
        }
        let lb = ClosureTransport { request in
            if down.value { return Self.serverError }
            if request.url?.lastPathComponent == "validate-token" { return Self.validToken }
            return badTracks.isDisjoint(with: request.listenedTracks) ? Self.lbOK : Self.serverError
        }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try store(50)
        let bad = records.filter { badTracks.contains($0.track) }
        let good = records.filter { !badTracks.contains($0.track) }
        /// Every play still waiting is due: the plays the server fails on
        /// rejoin the rest at each flush.
        func afterEveryWait() -> Date {
            records.filter { !$0.permanentlyFailed }.compactMap(\.nextAttemptAt).max().map { $0 + 1 } ?? now
        }

        var clock = now
        for _ in 0..<40 {
            _ = await queue.flush(now: clock)
            clock = afterEveryWait()
        }
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.lastfmSent && !$0.listenbrainzSent },
                      "the service is down: nothing counts")

        down.value = false
        var flushes = 0
        while !good.allSatisfy({ $0.lastfmSent && $0.listenbrainzSent }), flushes < 6 {
            _ = await queue.flush(now: clock)
            flushes += 1
            XCTAssertTrue(good.allSatisfy { $0.attempts == 0 }, "a good play never counts a try")
            clock = afterEveryWait()
        }
        XCTAssertTrue(good.allSatisfy { $0.lastfmSent && $0.listenbrainzSent }, "the 48 good plays are sent, a play pinned at each flush")
        XCTAssertTrue(bad.allSatisfy { $0.attempts > 0 }, "both pinned")

        // Alone, the two can't be told from an outage: they wait.
        let counted = bad.map(\.attempts)
        _ = await queue.flush(now: clock)
        XCTAssertEqual(bad.map(\.attempts), counted)

        // With other plays going out, both count until they're given up.
        var fresh: [ScrobbleRecord] = []
        while bad.contains(where: { !$0.permanentlyFailed }), fresh.count < 40 {
            clock = afterEveryWait()
            fresh.append(listen("Fresh \(fresh.count)", at: clock))
            _ = await queue.flush(now: clock)
        }
        XCTAssertTrue(bad.allSatisfy { $0.permanentlyFailed && $0.attempts == RetryPolicy.maxAttempts })
        XCTAssertTrue(bad.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent })
        XCTAssertTrue(fresh.allSatisfy { $0.lastfmSent && $0.listenbrainzSent && $0.attempts == 0 })
    }

    // A gateway or maintenance page (502, 503, 504) is the service being
    // down, however long it lasts: the batch isn't split and nothing counts,
    // even when the service answers other requests.
    func testGatewayErrorsNeverSplitOrCount() async throws {
        let gateway = StubTransport.Response(status: 503, body: Data("<html>Service Unavailable</html>".utf8))
        let lastfm = ClosureTransport { request in request.lastfmMethod == "auth.getToken" ? Self.token : gateway }
        let lb = ClosureTransport { request in
            request.url?.lastPathComponent == "validate-token" ? Self.validToken : gateway
        }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try store(10)
        var clock = now
        var flushes = 0
        while clock < now + 2 * 24 * 3600 {
            _ = await queue.flush(now: clock)
            flushes += 1
            clock = records.compactMap(\.nextAttemptAt).min()! + 1
        }
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.permanentlyFailed })
        XCTAssertEqual(lastfm.requests.count, flushes, "one request a flush")
        XCTAssertEqual(lb.requests.count, flushes)
        XCTAssertEqual(queue.status.lastfm, .failing("Last.fm isn't answering. ScrobbleKit will try again."))
    }

    // Once a server error is pinned on a play, the service works: the
    // headline used to keep saying "Retrying: HTTP 500" for days while the
    // play showed the error, also while the play was retried on its own.
    func testPinnedServerErrorLeavesTheServiceOK() async throws {
        let lastfm = ClosureTransport { request in
            let tracks = request.scrobbledTracks
            return tracks.contains("Track 1") ? Self.serverError : Self.lastfmAnswer(tracks.count)
        }
        let lb = ClosureTransport { request in
            request.listenedTracks.contains("Track 1") ? Self.serverError : Self.lbOK
        }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try store(1)[0]
        var clock = now
        for _ in 1...RetryPolicy.transientSchedule.count {
            _ = await queue.flush(now: clock)
            clock = record.nextAttemptAt! + 1
        }
        XCTAssertEqual(queue.status.lastfm, .failing("Last.fm isn't answering. ScrobbleKit will try again."))
        XCTAssertEqual(queue.status.listenbrainz, .failing("ListenBrainz isn't answering. ScrobbleKit will try again."))

        listen("Next", at: clock)
        _ = await queue.flush(now: clock)
        XCTAssertEqual(record.attempts, 1, "pinned on the play")
        XCTAssertEqual(queue.status.lastfm, .ok)
        XCTAssertEqual(queue.status.listenbrainz, .ok)

        // Retried on its own with nothing taken in the last 15 minutes, it
        // waits without counting, and the service it was pinned on doesn't
        // show as failing.
        let sixteenMinutes: TimeInterval = 16 * 60
        _ = await queue.flush(now: clock + sixteenMinutes)
        XCTAssertEqual(record.attempts, 1)
        XCTAssertEqual(queue.status.lastfm, .ok)
        XCTAssertEqual(queue.status.listenbrainz, .ok)
    }

    // Back online, the plays waiting only because the service couldn't be
    // reached go out in the same flush, instead of each waiting out its own
    // backoff (up to an hour).
    func testComingBackOnlineSendsEveryWaitingPlay() async throws {
        let online = LockedBox(false)
        let lastfm = ClosureTransport { request in
            online.value ? Self.lastfmAnswer(request.scrobbledTracks.count) : Self.offline
        }
        let lb = ClosureTransport { _ in online.value ? Self.lbOK : Self.offline }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        var records: [ScrobbleRecord] = []
        var clock = now
        // A day offline: a play every 48 minutes, a flush every 5.
        for minute in stride(from: 0, to: 24 * 60, by: 5) {
            clock = now + Double(minute * 60)
            if minute >= records.count * 48 {
                let play = ScrobbleRecord(
                    Scrobble(artist: "Artist", track: "Track \(records.count + 1)", durationSec: 200, listenedAt: clock - 300),
                    source: .poll, createdAt: clock
                )
                container.mainContext.insert(play)
                records.append(play)
            }
            _ = await queue.flush(now: clock)
        }
        XCTAssertEqual(records.count, 30)
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 })

        online.value = true
        clock = records.compactMap(\.nextAttemptAt).min()!
        let due = records.filter { RetryPolicy.isDue($0, now: clock) }.count
        XCTAssertLessThan(due, 30, "most plays are still waiting out their backoff")
        let report = await queue.flush(now: clock)
        XCTAssertEqual(report.lastfmSent, 30)
        XCTAssertEqual(report.listenbrainzSent, 30)
        XCTAssertTrue(records.allSatisfy { $0.lastfmSent && $0.listenbrainzSent })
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
        XCTAssertEqual(ignored.lastError, "Last.fm didn't count it: the play is too old.")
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
        XCTAssertEqual(ignored.lastError, "Last.fm didn't count it: the play is too old.", "the reason still shows")
        XCTAssertFalse(RetryPolicy.isDue(ignored, now: now + 7200), "nothing left to send")

        queue.retryNow(ignored)
        XCTAssertNil(ignored.lastfmIgnored, "Retry asks Last.fm again")
        XCTAssertTrue(ignored.owesLastFM)
    }

    // Sync Now right after the connection is back: nothing is due yet (each
    // play waits out its backoff), so a plain flush sends nothing. Asked to
    // retry waits, it sends every play that was only waiting on the network.
    func testRetryingWaitsSendsPlaysWaitingOnTheNetwork() async throws {
        let online = LockedBox(false)
        let lastfm = ClosureTransport { request in
            online.value ? Self.lastfmAnswer(request.scrobbledTracks.count) : Self.offline
        }
        let lb = ClosureTransport { _ in online.value ? Self.lbOK : Self.offline }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try store(30)
        var clock = now
        for _ in 1...RetryPolicy.transientSchedule.count {
            _ = await queue.flush(now: clock)
            clock = records[0].nextAttemptAt! + 1
        }
        clock = records[0].nextAttemptAt! - 600
        XCTAssertTrue(records.allSatisfy { !RetryPolicy.isDue($0, now: clock) }, "every play is waiting")

        online.value = true
        let requestsBefore = lastfm.requests.count + lb.requests.count
        let plain = await queue.flush(now: clock)
        XCTAssertEqual(plain.lastfmSent + plain.listenbrainzSent, 0)
        XCTAssertEqual(lastfm.requests.count + lb.requests.count, requestsBefore, "nothing due, nothing sent")

        let retried = await queue.flush(now: clock, retryingWaits: true)
        XCTAssertEqual(retried.lastfmSent, 30)
        XCTAssertEqual(retried.listenbrainzSent, 30)
        XCTAssertTrue(records.allSatisfy { $0.lastfmSent && $0.listenbrainzSent })
    }

    // Retrying waits skips plays the server asked to wait (Retry-After,
    // Last.fm's daily limit) and plays whose wait comes from a counted try.
    func testRetryingWaitsKeepsServerWaitsAndCountedTries() async throws {
        let limited = LockedBox(true)
        let lastfm = ClosureTransport { request in
            let count = request.scrobbledTracks.count
            return limited.value ? Self.lastfmAnswer(count, ignoredCodes: Array(repeating: 5, count: count))
                : Self.lastfmAnswer(count)
        }
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let records = try store(3)
        let (offline, overLimit, playError) = (records[0], records[1], records[2])
        RetryPolicy.recordFailure(on: offline, error: "offline", transient: true, now: now)
        RetryPolicy.recordFailure(on: overLimit, error: "Last.fm daily scrobble limit reached", transient: true, now: now,
                                  minimumDelay: 3600)
        RetryPolicy.recordFailure(on: playError, error: "Last.fm error 6: Invalid parameters", now: now)
        XCTAssertEqual(overLimit.retryAfter, now + 3600)
        XCTAssertNil(offline.retryAfter)

        let soon = now + 10
        XCTAssertTrue(RetryPolicy.isDue(offline, now: soon, retryingWaits: true))
        XCTAssertFalse(RetryPolicy.isDue(overLimit, now: soon, retryingWaits: true), "the server asked to wait")
        XCTAssertFalse(RetryPolicy.isDue(playError, now: soon, retryingWaits: true), "a counted try keeps its wait")

        _ = await queue.flush(now: soon, retryingWaits: true)
        XCTAssertEqual(lastfm.requests.map(\.scrobbledTracks), [["Track 1"]])

        // Once Last.fm takes a play in a flush, it isn't over its limit: the
        // plays waiting only on it go too. The counted try keeps its wait.
        limited.value = false
        let fresh = ScrobbleRecord(Scrobble(artist: "Artist", track: "Fresh", durationSec: 200, listenedAt: now),
                                   source: .poll, createdAt: now)
        container.mainContext.insert(fresh)
        _ = await queue.flush(now: soon + 10, retryingWaits: true)
        XCTAssertEqual(lastfm.requests.dropFirst().map(\.scrobbledTracks), [["Fresh"], ["Track 1", "Track 2"]])
        XCTAssertTrue(offline.lastfmSent && overLimit.lastfmSent)
        XCTAssertNil(overLimit.retryAfter)
        XCTAssertFalse(playError.lastfmSent)
    }

    // ListenBrainz releases its own waits: with Last.fm not connected, the
    // plays waiting on ListenBrainz go once it takes a listen.
    func testListenBrainzReleasesItsOwnWaits() async throws {
        let lastfm = StubTransport()
        let lb = ClosureTransport { _ in Self.lbOK }
        let queue = queue(lastfm: lastfm, listenbrainz: lb, sessionKey: LockedBox(nil))
        let records = try store(3)
        for record in records.prefix(2) {
            RetryPolicy.recordFailure(on: record, error: "offline", transient: true, now: now)
        }

        let report = await queue.flush(now: now + 10)
        XCTAssertEqual(lb.requests.map(\.listenedTracks), [["Track 3"], ["Track 1", "Track 2"]])
        XCTAssertEqual(report.listenbrainzSent, 3)
        XCTAssertTrue(records.allSatisfy(\.listenbrainzSent))
        XCTAssertTrue(lastfm.requests.isEmpty)
    }

    // A flush asked for while one runs, with retrying waits, makes the
    // follow-up flush retry them.
    func testRetryingWaitsJoinsARunningFlush() async throws {
        let lb = GatedTransport(StubTransport(.json(#"{"code":503}"#, status: 503), Self.lbOK))
        let queue = queue(lastfm: StubTransport(), listenbrainz: lb, sessionKey: LockedBox(nil))
        let records = try store(2)
        RetryPolicy.recordFailure(on: records[1], error: "offline", transient: true, now: now)

        // The running flush's request fails, so it sends nothing else.
        let first = Task { await queue.flush(now: now) }
        await lb.waitUntilHeld()
        let second = Task { await queue.flush(now: now, retryingWaits: true) }
        await Task.yield()
        lb.release()
        _ = await first.value
        let report = await second.value
        XCTAssertEqual(report.listenbrainzSent, 2, "the follow-up flush retried both waits")
        XCTAssertTrue(records.allSatisfy(\.listenbrainzSent))
    }

    // Last.fm's daily limit isn't the play's fault: plays over it wait an
    // hour without using up tries, and aren't resent at every flush.
    func testDailyLimitWaitsWithoutCountingOrRepeating() async throws {
        let limited = LockedBox(true)
        let lastfm = ClosureTransport { request in
            let count = request.scrobbledTracks.count
            return limited.value ? Self.lastfmAnswer(count, ignoredCodes: Array(repeating: 5, count: count))
                : Self.lastfmAnswer(count)
        }
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let first = try store(3)

        _ = await queue.flush(now: now)
        XCTAssertTrue(first.allSatisfy { $0.attempts == 0 && $0.transientFailures == 1 && $0.nextAttemptAt == now + 3600 })
        XCTAssertEqual(first[0].lastError, "Last.fm daily scrobble limit reached")

        let next = ScrobbleRecord(Scrobble(artist: "Artist", track: "Next", durationSec: 200, listenedAt: now),
                                  source: .poll, createdAt: now)
        container.mainContext.insert(next)
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Next"], "the waiting plays aren't resent")

        limited.value = false
        let later = ScrobbleRecord(Scrobble(artist: "Artist", track: "Later", durationSec: 200, listenedAt: now + 600),
                                   source: .poll, createdAt: now)
        container.mainContext.insert(later)
        _ = await queue.flush(now: now + 900)
        XCTAssertTrue((first + [next, later]).allSatisfy(\.lastfmSent), "once Last.fm takes plays again, all go")
        XCTAssertTrue(first.allSatisfy { $0.retryAfter == nil })
    }

    func testIgnoredReasons() {
        let record = ScrobbleRecord(Scrobble(artist: "A", track: "B", listenedAt: now), source: .poll, createdAt: now)
        XCTAssertNil(record.lastfmIgnoredReason)
        let reasons = [1, 2, 3, 4, 5, 9].map { code -> String? in
            record.lastfmIgnored = code
            return record.lastfmIgnoredReason
        }
        XCTAssertEqual(reasons, [
            "Last.fm didn't count it: it filters out this artist name.",
            "Last.fm didn't count it: it filters out this track name.",
            "Last.fm didn't count it: the play is too old.",
            "Last.fm didn't count it: its time is in the future.",
            "Last.fm didn't count it: the daily scrobble limit was reached.",
            "Last.fm didn't count it.",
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
        queue.credentialsChanged(.listenbrainz)
        lb.release()
        let report = await flushing.value

        XCTAssertEqual(lb.inner.requests.map(\.authorization), ["Token OLD"], "no batch after the change")
        XCTAssertEqual(report.listenbrainzSent, 100, "the batch already out went to the old account")
        let rest = records.filter { !$0.listenbrainzSent }
        XCTAssertEqual(rest.count, 150)
        XCTAssertTrue(rest.allSatisfy { $0.attempts == 0 && $0.transientFailures == 0 && $0.lastError == nil })
        XCTAssertEqual(queue.status.listenbrainz, .unknown, "the old account's answer isn't the new state")

        token.value = "NEW"
        queue.credentialsChanged(.listenbrainz)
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
        queue.credentialsChanged(.lastfm)
        lastfm.release()
        let report = await flushing.value

        XCTAssertEqual(lastfm.inner.requests.map { $0.formParameters["sk"] }, ["OLD"], "no batch after the logout")
        XCTAssertEqual(report.lastfmSent, 50)
        let rest = records.filter { !$0.lastfmSent }
        XCTAssertEqual(rest.count, 70)
        XCTAssertTrue(rest.allSatisfy { $0.attempts == 0 && $0.lastError == nil })
        XCTAssertEqual(queue.status.lastfm, .unknown)

        session.value = "NEW"
        queue.credentialsChanged(.lastfm)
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
        listenbrainzOnly.credentialsChanged(.listenbrainz)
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
        lastfmOnly.credentialsChanged(.lastfm)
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
        queue.credentialsChanged(.lastfm)
        queue.credentialsChanged(.listenbrainz)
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
        XCTAssertEqual(bad.lastError, "Last.fm refused this request.")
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

    // MARK: A play deleted while its failing send is out

    // On iPhone a play can be swiped away while its batch is out. When the
    // send then fails, the deleted play mustn't be read (SwiftData can
    // crash), and the play left is handled as it would be on its own.
    // Here the two plays differ in what the queue reads about them after a
    // failure: the deleted one had reached the longest wait (a server error
    // would be searched, one play at a time) or hadn't counted a try (a
    // server error would then be the service's, not a retry of bad plays).
    func testPlayDeletedWhileItsFailingSendIsOut() async throws {
        let lastfmError8 = StubTransport.Response.json(#"{"error":8,"message":"Operation failed"}"#)
        let cases: [(service: ServiceKind, failure: StubTransport.Response, name: String)] = [
            (.lastfm, Self.serverError, "Last.fm server error"),
            (.lastfm, lastfmError8, "Last.fm error 8"),
            (.lastfm, Self.offline, "Last.fm offline"),
            (.listenbrainz, Self.serverError, "ListenBrainz server error"),
            (.listenbrainz, Self.offline, "ListenBrainz offline"),
        ]
        for (service, failure, name) in cases {
            let isServerError = failure.error == nil
            for deletedAtLongestWait in [true, false] {
                let what = "\(name), the deleted play \(deletedAtLongestWait ? "at the longest wait" : "not tried before")"
                container = try ModelContainerFactory.inMemory()
                let failing = GatedTransport(StubTransport(Array(repeating: failure, count: 8)))
                let queue = service == .lastfm
                    ? queue(lastfm: failing, listenbrainz: StubTransport())
                    : queue(lastfm: StubTransport(), listenbrainz: failing)
                let records = try store(2)
                let (deleted, left) = (records[0], records[1])
                for record in records {
                    // The other service has them already.
                    if service == .lastfm { record.listenbrainzSent = true } else { record.lastfmSent = true }
                }
                if deletedAtLongestWait {
                    deleted.transientFailures = RetryPolicy.transientSchedule.count
                } else {
                    left.attempts = 1
                }
                try container.mainContext.save()
                let (attempts, transientFailures) = (left.attempts, left.transientFailures)

                let flush = Task { await queue.flush(now: now) }
                await failing.waitUntilHeld()
                queue.delete(deleted)
                failing.release()
                _ = await flush.value

                XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>()).map(\.track),
                               ["Track 2"], what)
                XCTAssertEqual(left.attempts, attempts, "\(what): no try counted")
                XCTAssertEqual(left.transientFailures, transientFailures + 1, "\(what): waits on the service")
                XCTAssertFalse(service == .lastfm ? left.lastfmSent : left.listenbrainzSent, what)
                XCTAssertEqual(failing.inner.requests.count, 1, "\(what): not searched; it hadn't waited that long")
                let state = service == .lastfm ? queue.status.lastfm : queue.status.listenbrainz
                if isServerError && !deletedAtLongestWait {
                    XCTAssertEqual(state, .unknown, "\(what): most likely the play that failed before, not the service")
                } else if case .failing = state {
                } else {
                    XCTFail("\(what): the service shows failing, not \(state)")
                }
            }
        }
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

    // MARK: A given-up play asks the user, a waiting one doesn't

    // After the 10th try a play is given up and waits for the Retry button.
    // Its row must not promise that ScrobbleKit will try again.
    func testGivenUpPlayAsksForARetryWhileAWaitingOneSaysItWillTryAgain() async throws {
        let lastfmError8 = StubTransport.Response.json(#"{"error":8,"message":"Operation failed"}"#)
        let cases: [(service: ServiceKind, failure: StubTransport.Response, error: Error, name: String)] = [
            (.lastfm, Self.serverError, LastFMError.httpStatus(500), "Last.fm server error"),
            (.lastfm, lastfmError8, LastFMError.api(code: 8, message: "Operation failed"), "Last.fm error 8"),
            (.listenbrainz, Self.serverError, ListenBrainzError.httpStatus(500), "ListenBrainz server error"),
        ]
        for (service, failure, error, name) in cases {
            container = try ModelContainerFactory.inMemory()
            let isLastFM = service == .lastfm
            let bad = ClosureTransport { request in
                if request.lastfmMethod == "auth.getToken" { return Self.token }
                let tracks = isLastFM ? request.scrobbledTracks : request.listenedTracks
                if tracks.contains("Track 1") { return failure }
                return isLastFM ? Self.lastfmAnswer(tracks.count) : Self.lbOK
            }
            let fine = ClosureTransport { request in
                isLastFM ? Self.lbOK : Self.lastfmAnswer(request.scrobbledTracks.count)
            }
            let queue = isLastFM ? queue(lastfm: bad, listenbrainz: fine) : queue(lastfm: fine, listenbrainz: bad)
            let record = try store(1)[0]
            // The other service has it already.
            if isLastFM { record.listenbrainzSent = true } else { record.lastfmSent = true }
            try container.mainContext.save()
            let serviceName = isLastFM ? "Last.fm" : "ListenBrainz"
            let waiting = ConnectionMessage.sendText(for: error, service: serviceName)
            let givenUp = ConnectionMessage.text(for: error, service: serviceName)
            XCTAssertNotEqual(waiting, givenUp, name)
            XCTAssertTrue(givenUp.hasSuffix("Try again later."), "\(name): \(givenUp)")

            // Other plays go out at each flush, so the server's failure is
            // this play's and every flush counts a try.
            var clock = now
            var fresh = 0
            while !record.permanentlyFailed, fresh < 20 {
                let other = listen("Fresh \(fresh)", at: clock)
                if isLastFM { other.listenbrainzSent = true } else { other.lastfmSent = true }
                fresh += 1
                _ = await queue.flush(now: clock)
                if !record.permanentlyFailed {
                    XCTAssertEqual(record.lastError, waiting, "\(name): still waiting, try \(record.attempts)")
                }
                clock = (record.nextAttemptAt ?? clock) + 1
            }
            XCTAssertTrue(record.permanentlyFailed, name)
            XCTAssertEqual(record.attempts, RetryPolicy.maxAttempts, name)
            XCTAssertEqual(record.lastError, givenUp, "\(name): given up")
        }
    }

    // MARK: A play the server keeps failing on, sent alone

    /// Last.fm and ListenBrainz, in that order: they fail with HTTP 500 on
    /// every request that carries `bad`, and take every other play, while
    /// `down` is false.
    private func choking(on bad: String, down: LockedBox<Bool> = LockedBox(false)) -> (ClosureTransport, ClosureTransport) {
        let lastfm = ClosureTransport { request in
            let tracks = request.scrobbledTracks
            return down.value || tracks.contains(bad) ? Self.serverError : Self.lastfmAnswer(tracks.count)
        }
        let lb = ClosureTransport { request in
            down.value || request.listenedTracks.contains(bad) ? Self.serverError : Self.lbOK
        }
        return (lastfm, lb)
    }

    /// Three plays, "Track 1" to "Track 3", sent once: the services fail on
    /// "Track 1", which had waited the longest wait, so it's pinned and
    /// counts a try while the other two go. Returns "Track 1".
    private func pinTrackOne(_ queue: ScrobbleQueue) async throws -> ScrobbleRecord {
        let records = try store(3)
        let bad = records[0]
        bad.transientFailures = RetryPolicy.transientSchedule.count
        try container.mainContext.save()
        _ = await queue.flush(now: now)
        XCTAssertTrue(records.dropFirst().allSatisfy { $0.lastfmSent && $0.listenbrainzSent })
        XCTAssertEqual(bad.attempts, 1, "pinned on the play while the others went")
        return bad
    }

    // A play the search pinned a server error on is then sent alone, and
    // alone a server error looked like an outage: it went back to the
    // hourly wait without counting. On a Mac, which sends each play as it
    // ends, it seldom shared a send with another play again, so giving it
    // up took weeks. When the service took a play in the 15 minutes before,
    // the failure is the play's.
    func testIsolatedBadPlayCountsWhenServiceRecentlyTookPlays() async throws {
        let (lastfm, lb) = choking(on: "Track 1")
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let bad = try await pinTrackOne(queue)

        let window: TimeInterval = 15 * 60
        var clock = bad.nextAttemptAt! + 1
        var counted = bad.attempts
        while clock < now + window {
            _ = await queue.flush(now: clock)
            counted += 1
            XCTAssertEqual(bad.attempts, counted, "alone \(Int(clock.timeIntervalSince(now))) s after the others went")
            XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Track 1"])
            XCTAssertEqual(lb.requests.last?.listenedTracks, ["Track 1"])
            clock = bad.nextAttemptAt! + 1
        }
        XCTAssertGreaterThan(counted, 2)
        XCTAssertEqual(queue.status.lastfm, .ok, "the services work; the play shows the problem")
        XCTAssertEqual(queue.status.listenbrainz, .ok)
    }

    // Alone with nothing taken in the last 15 minutes, a server error can't
    // be told from an outage: the play waits without counting, as before.
    func testLoneServerErrorDuringOutageDoesNotCount() async throws {
        let down = LockedBox(false)
        let (lastfm, lb) = choking(on: "Track 1", down: down)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let bad = try await pinTrackOne(queue)

        down.value = true
        let failures = bad.transientFailures
        let sixteenMinutes: TimeInterval = 16 * 60
        _ = await queue.flush(now: now + sixteenMinutes)
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Track 1"], "sent alone")
        XCTAssertEqual(bad.attempts, 1, "an outage isn't the play's fault")
        XCTAssertEqual(bad.transientFailures, failures + 1)
        XCTAssertFalse(bad.permanentlyFailed)
    }

    // An outage can start within 15 minutes of the service taking a play.
    // The pinned play, retried alone at 30 s, 2 and 10 minutes, counted a
    // try each time though new plays were failing the same way. Once a play
    // that never counted fails like that, the lone play doesn't count until
    // the service takes a play again.
    func testOutageSoonAfterATakeDoesNotCountTheLonePlay() async throws {
        let down = LockedBox(false)
        let (lastfm, lb) = choking(on: "Track 1", down: down)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let bad = try await pinTrackOne(queue)

        down.value = true
        let fresh = listen("Fresh", at: now + 5)
        _ = await queue.flush(now: now + 5)
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Fresh"])
        XCTAssertEqual(fresh.attempts, 0)

        let window: TimeInterval = 15 * 60
        var clock = now + 5
        var alone = 0
        while clock < now + window {
            clock = [bad, fresh].compactMap(\.nextAttemptAt).min()! + 1
            _ = await queue.flush(now: clock)
            if lastfm.requests.last?.scrobbledTracks == ["Track 1"] { alone += 1 }
        }
        XCTAssertGreaterThanOrEqual(alone, 1, "the play went alone")
        XCTAssertEqual(bad.attempts, 1, "an outage isn't the play's fault")
        XCTAssertEqual(fresh.attempts, 0)
        XCTAssertFalse(bad.permanentlyFailed)
    }

    // MARK: What an outage costs

    /// Stores `count` plays that have all waited the longest wait, due now.
    private func storeAtLongestWait(_ count: Int) throws -> [ScrobbleRecord] {
        let records = try store(count)
        for record in records { record.transientFailures = RetryPolicy.transientSchedule.count }
        try container.mainContext.save()
        return records
    }

    // During an outage the search for a bad play sent the batch, then halves
    // all the way down: about 13 requests an hour for 50 plays at the longest
    // wait, to each service. With nothing taken in the flush, one play goes
    // alone first, and when that fails too the service is down.
    func testOutageSearchSendsOneProbeWhenNothingWasTaken() async throws {
        let lastfm = ClosureTransport { _ in Self.serverError }
        let lb = ClosureTransport { _ in Self.serverError }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try storeAtLongestWait(50)

        _ = await queue.flush(now: now)
        XCTAssertEqual(lastfm.requests.map(\.scrobbledTracks.count), [50, 1], "the batch, then one play alone")
        XCTAssertEqual(lb.requests.map(\.listenedTracks.count), [50, 1])
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.permanentlyFailed }, "an outage isn't the plays' fault")
        XCTAssertTrue(records.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent })
        XCTAssertEqual(queue.status.lastfm, .failing("Last.fm isn't answering. ScrobbleKit will try again."))
        XCTAssertEqual(queue.status.listenbrainz, .failing("ListenBrainz isn't answering. ScrobbleKit will try again."))
    }

    // A backlog of several batches went out a batch a flush during an
    // outage, each with its own play sent alone: two requests a batch an
    // hour, about 40 an hour for 1,000 plays. Once a play sent alone failed,
    // the service counts as down for an hour without sending another, so an
    // hour costs one request a batch of due plays plus one.
    func testOutageCostsOnePlayAloneAnHour() async throws {
        let lastfm = ClosureTransport { _ in Self.serverError }
        let lb = ClosureTransport { _ in Self.serverError }
        let records = try storeAtLongestWait(150)
        var clock = now
        for _ in 0..<120 {
            // Every minute, as on a Mac, each time as after a relaunch.
            _ = await queue(lastfm: lastfm, listenbrainz: lb).flush(now: clock)
            clock = clock + 60
        }
        // Each hour: Last.fm's first batch and one play alone, then the
        // plays ListenBrainz's larger batch didn't already cover.
        XCTAssertEqual(lastfm.requests.map(\.scrobbledTracks.count), [50, 1, 50, 50, 1, 50])
        XCTAssertEqual(lb.requests.map(\.listenedTracks.count), [100, 1, 50, 100, 1, 50])
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.lastfmSent && !$0.listenbrainzSent })
    }

    // The play sent alone is the newest that never counted a try. When it's
    // the play the server fails on, the next flush sends another one alone,
    // so a bad play can't pass for an outage and hold the rest back for good.
    func testProbeMovesOnWhenItsPlayIsTheBadOne() async throws {
        let (lastfm, lb) = choking(on: "Track 10")
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try storeAtLongestWait(10)
        let bad = records[9]

        _ = await queue.flush(now: now)
        XCTAssertEqual(lastfm.requests.map(\.scrobbledTracks.count), [10, 1])
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Track 10"])
        XCTAssertEqual(lb.requests.last?.listenedTracks, ["Track 10"])
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && !$0.lastfmSent && !$0.listenbrainzSent },
                      "alone, it looks like an outage")

        _ = await queue.flush(now: records.compactMap(\.nextAttemptAt).max()! + 1)
        XCTAssertEqual(lastfm.requests[3].scrobbledTracks, ["Track 9"], "another play alone")
        XCTAssertEqual(lb.requests[3].listenedTracks, ["Track 9"])
        XCTAssertTrue(records.dropLast().allSatisfy { $0.lastfmSent && $0.listenbrainzSent }, "the other nine are sent")
        XCTAssertEqual(bad.attempts, 1, "the play the server fails on counts a try")
    }

    // Which play goes alone next was kept in memory only. On an iPhone the
    // app is usually relaunched between hourly sends, so every send probed
    // the same bad play and the other plays never went.
    func testProbeMovesOnAcrossRelaunches() async throws {
        let (lastfm, lb) = choking(on: "Track 10")
        let records = try storeAtLongestWait(10)
        let bad = records[9]
        var clock = now
        for _ in 1...4 {
            // A new queue each time, as after a relaunch.
            _ = await queue(lastfm: lastfm, listenbrainz: lb).flush(now: clock)
            clock = records.compactMap(\.nextAttemptAt).max()! + 1
        }
        let alone = lastfm.requests.map(\.scrobbledTracks).filter { $0.count == 1 }
        XCTAssertEqual(alone.first, ["Track 10"])
        XCTAssertEqual(alone.dropFirst().first, ["Track 9"], "the next send probes another play")
        XCTAssertTrue(records.dropLast().allSatisfy { $0.lastfmSent && $0.listenbrainzSent }, "the other nine are sent")
        XCTAssertGreaterThanOrEqual(bad.attempts, 1, "the play the server fails on counts")
    }

    // MARK: An answer that can't be read

    // A maintenance page sent as a success can't be read as the service's
    // answer. It counted a try for every play in the batch, so a few hours
    // of it gave plays up. It's the service having trouble, like an outage.
    func testUnreadableSuccessBodyIsTransient() async throws {
        let page = StubTransport.Response(status: 200, body: Data("<html>Down for maintenance</html>".utf8))
        let lastfm = ClosureTransport { _ in page }
        let lb = ClosureTransport { _ in page }
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try store(3)

        _ = await queue.flush(now: now)
        XCTAssertEqual(lastfm.requests.count, 1)
        XCTAssertEqual(lb.requests.count, 1)
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 && $0.transientFailures == 1 }, "no play counts a try")
        XCTAssertTrue(records.allSatisfy { !$0.lastfmSent && !$0.listenbrainzSent && !$0.permanentlyFailed })
        XCTAssertTrue(RetryPolicy.isTransient(LastFMError.unexpectedResponse))
        XCTAssertTrue(RetryPolicy.isTransient(ListenBrainzError.unexpectedResponse))
    }

    // MARK: Logging in while a send runs

    // A flush reads the logins once, when it starts. A Last.fm login stored
    // while it sent to ListenBrainz, or a ListenBrainz connect while it sent
    // to Last.fm, left that account saying "Not connected" until the next
    // send.
    func testLoginDuringFlushIsNotOverwrittenByStaleStatus() async throws {
        let session = LockedBox<String?>(nil)
        let lb = GatedTransport(StubTransport(Self.lbOK))
        let lastfmLater = queue(lastfm: StubTransport(), listenbrainz: lb, sessionKey: session)
        _ = try store(1)

        let flushing = Task { await lastfmLater.flush(now: now) }
        await lb.waitUntilHeld()
        session.value = "SK"
        lb.release()
        _ = await flushing.value
        XCTAssertNotEqual(lastfmLater.status.lastfm, .notConnected, "a Last.fm login is stored now")

        container = try ModelContainerFactory.inMemory()
        let token = LockedBox<String?>(nil)
        let lastfm = GatedTransport(StubTransport(Self.lastfmAnswer(1)))
        let listenbrainzLater = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: token)
        _ = try store(1)

        let sending = Task { await listenbrainzLater.flush(now: now) }
        await lastfm.waitUntilHeld()
        token.value = "TOKEN"
        listenbrainzLater.credentialsChanged(.listenbrainz)
        lastfm.release()
        _ = await sending.value
        XCTAssertNotEqual(listenbrainzLater.status.listenbrainz, .notConnected, "a ListenBrainz token is stored now")
        XCTAssertEqual(listenbrainzLater.status.lastfm, .ok)
    }

    // MARK: Plays deleted during the search

    /// Sends `count` plays at the longest wait, "Track 1" to "Track <count>",
    /// to `service` alone. It fails on "Track 1" and takes every other play.
    /// The newest play, which goes alone first, is deleted while it's out.
    /// Returns "Track 1".
    private func deleteThePlaySentAlone(of count: Int, to service: ServiceKind) async throws -> ScrobbleRecord {
        container = try ModelContainerFactory.inMemory()
        defaults = MemoryDefaults()
        let container = self.container!
        let newest = "Track \(count)"
        let isLastFM = service == .lastfm
        let owner = LockedBox<ScrobbleQueue?>(nil)
        let transport = ClosureTransport({ request in
            let tracks = isLastFM ? request.scrobbledTracks : request.listenedTracks
            if tracks.contains("Track 1") { return Self.serverError }
            return isLastFM ? Self.lastfmAnswer(tracks.count) : Self.lbOK
        }, whileOut: { request in
            guard (isLastFM ? request.scrobbledTracks : request.listenedTracks) == [newest] else { return }
            await MainActor.run {
                let records = (try? container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>())) ?? []
                for record in records where record.track == newest { owner.value?.delete(record) }
            }
        })
        let queue = isLastFM
            ? queue(lastfm: transport, listenbrainz: StubTransport(), token: LockedBox(nil))
            : queue(lastfm: StubTransport(), listenbrainz: transport, sessionKey: LockedBox(nil))
        owner.value = queue
        let records = try storeAtLongestWait(count)

        _ = await queue.flush(now: now)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<ScrobbleRecord>()), count - 1)
        let sent = transport.requests.map { isLastFM ? $0.scrobbledTracks : $0.listenedTracks }
        XCTAssertEqual(sent.dropFirst().first, [newest], "\(service): the newest play goes alone first")
        return records[0]
    }

    /// Deletes the stored plays named `tracks`, as the user would.
    private static func delete(_ tracks: Set<String>, from container: ModelContainer, with queue: ScrobbleQueue?) async {
        await MainActor.run {
            let records = (try? container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>())) ?? []
            for record in records where tracks.contains(record.track) { queue?.delete(record) }
        }
    }

    // A batch that got a server error is sent in halves. The first half
    // failed, and the second was deleted before it went out. Nothing then
    // settled the first half, so its play never counted a try, even with
    // other plays taken in the same flush.
    func testHalfWhoseOtherHalfWasDeletedIsStillSearched() async throws {
        for service in [ServiceKind.lastfm, .listenbrainz] {
            container = try ModelContainerFactory.inMemory()
            defaults = MemoryDefaults()
            let container = self.container!
            let isLastFM = service == .lastfm
            let size = isLastFM ? ScrobbleQueue.lastfmBatchSize : ScrobbleQueue.listenbrainzBatchSize
            let bad = "Track \(size + 1)", deleted = "Track \(size + 2)"
            let owner = LockedBox<ScrobbleQueue?>(nil)
            let transport = ClosureTransport({ request in
                let tracks = isLastFM ? request.scrobbledTracks : request.listenedTracks
                if tracks.contains(bad) { return Self.serverError }
                return isLastFM ? Self.lastfmAnswer(tracks.count) : Self.lbOK
            }, whileOut: { request in
                guard (isLastFM ? request.scrobbledTracks : request.listenedTracks) == [bad] else { return }
                await Self.delete([deleted], from: container, with: owner.value)
            })
            let queue = isLastFM
                ? queue(lastfm: transport, listenbrainz: StubTransport(), token: LockedBox(nil))
                : queue(lastfm: StubTransport(), listenbrainz: transport, sessionKey: LockedBox(nil))
            owner.value = queue
            let records = try storeAtLongestWait(size + 2)

            _ = await queue.flush(now: now)
            let sent = transport.requests.map { (isLastFM ? $0.scrobbledTracks : $0.listenedTracks).count }
            XCTAssertEqual(sent, [size, 2, 1], "\(service): the deleted half isn't sent")
            XCTAssertEqual(records[size].attempts, 1, "\(service): the service took plays, so the failure is this play's")
        }
    }

    // The same while Last.fm is down. The unsettled half made the next
    // batch's failed test play look like part of a search, so sending went
    // on to the batch after it, and the plays that failed got no wait.
    func testOutageStopsSendingAfterADeletedHalf() async throws {
        let container = self.container!
        let owner = LockedBox<ScrobbleQueue?>(nil)
        let firstHalf = (1...24).map { "Track \($0)" }
        let transport = ClosureTransport({ request in
            // The play sent alone gets an answer; everything else fails.
            request.scrobbledTracks == ["Track 50"] ? Self.lastfmAnswer(1, ignoredCodes: [1]) : Self.serverError
        }, whileOut: { request in
            guard request.scrobbledTracks == firstHalf else { return }
            await Self.delete(Set((25...49).map { "Track \($0)" }), from: container, with: owner.value)
        })
        let queue = queue(lastfm: transport, listenbrainz: StubTransport(), token: LockedBox(nil))
        owner.value = queue
        _ = try storeAtLongestWait(120)

        _ = await queue.flush(now: now)
        let sent = transport.requests.map(\.scrobbledTracks)
        XCTAssertEqual(sent.prefix(3).map(\.count), [50, 1, 24])
        XCTAssertFalse(sent.joined().contains("Track 51"), "Last.fm takes nothing: the next batch isn't sent")
        let stored = try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>())
        let failed = stored.filter { $0.owesLastFM && sent.joined().contains($0.track) }
        XCTAssertEqual(failed.count, 24)
        XCTAssertTrue(failed.allSatisfy { ($0.nextAttemptAt ?? now) > now }, "every play that failed waits")
        XCTAssertTrue(stored.allSatisfy { $0.attempts == 0 }, "an outage isn't the plays' fault")
    }

    // The first half itself was deleted while it was out and failed. The
    // second half was then set aside for a later flush, not searched.
    func testHalfAfterADeletedFailedHalfIsSearched() async throws {
        let container = self.container!
        let owner = LockedBox<ScrobbleQueue?>(nil)
        let transport = ClosureTransport({ request in
            let tracks = request.scrobbledTracks
            return tracks.contains("Track 51") || tracks.contains("Track 53")
                ? Self.serverError : Self.lastfmAnswer(tracks.count)
        }, whileOut: { request in
            guard request.scrobbledTracks == ["Track 51", "Track 52"] else { return }
            await Self.delete(["Track 51", "Track 52"], from: container, with: owner.value)
        })
        let queue = queue(lastfm: transport, listenbrainz: StubTransport(), token: LockedBox(nil))
        owner.value = queue
        let records = try storeAtLongestWait(54)

        _ = await queue.flush(now: now)
        XCTAssertEqual(records[52].attempts, 1, "Track 53 is found in this flush")
        XCTAssertTrue(records[53].lastfmSent, "Track 54 goes out")
    }

    // The play sent alone was deleted while the service answered. A deleted
    // play's answer was taken as ListenBrainz taking a play, so the rest of
    // its batch, failing, counted a try. Only a play still stored counts as
    // taken.
    func testDeletedHalfIsNotTakenAsProofTheServiceWorks() async throws {
        for service in [ServiceKind.lastfm, .listenbrainz] {
            let bad = try await deleteThePlaySentAlone(of: 2, to: service)
            XCTAssertEqual(bad.attempts, 0, "\(service): nothing taken in this flush")
            XCTAssertEqual(bad.transientFailures, RetryPolicy.transientSchedule.count + 1, "\(service): it waits")

            // With another play taken in the flush, the failure is the play's.
            let found = try await deleteThePlaySentAlone(of: 3, to: service)
            XCTAssertEqual(found.attempts, 1, "\(service): Track 2 was taken")
        }
    }

    // MARK: Waits for Last.fm's daily limit

    // Last.fm ignoring a play for a reason of its own (code 3, too old)
    // counted as Last.fm taking a play, so the plays waiting out its daily
    // limit went again at once, only to hit the limit again.
    func testIgnoredCodesDoNotReleaseDailyLimitWait() async throws {
        let lastfm = ClosureTransport { request in
            let tracks = request.scrobbledTracks
            return Self.lastfmAnswer(tracks.count, ignoredCodes: tracks.map { $0 == "Old" ? 3 : 5 })
        }
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(), token: LockedBox(nil))
        let limited = try store(2)
        _ = await queue.flush(now: now)
        let limitEnds = now + 3600
        XCTAssertTrue(limited.allSatisfy { $0.retryAfter == limitEnds }, "they wait out the daily limit")

        let old = listen("Old", at: now)
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(lastfm.requests.map(\.scrobbledTracks), [["Track 1", "Track 2"], ["Old"]],
                       "the plays waiting on the limit aren't sent again")
        XCTAssertEqual(old.lastfmIgnored, 3)
        XCTAssertTrue(limited.allSatisfy { !$0.lastfmSent && $0.retryAfter == limitEnds && $0.attempts == 0 })
    }

    // MARK: A server's Retry-After

    // A Retry-After held only the plays of the batch it answered: the next
    // flush sent ListenBrainz the other batches at once, before the wait it
    // asked for was over.
    func testRetryAfterHoldsEveryPlayForThatService() async throws {
        let answers = LockedBox(0)
        let listenbrainz = ClosureTransport { _ in
            answers.value += 1
            if answers.value > 1 { return Self.lbOK }
            return .json(#"{"code":429}"#, status: 429, headers: ["Retry-After": "120"])
        }
        let lastfm = ClosureTransport { Self.lastfmAnswer($0.scrobbledTracks.count) }
        let queue = queue(lastfm: lastfm, listenbrainz: listenbrainz)
        let plays = try store(250)
        _ = await queue.flush(now: now)
        XCTAssertEqual(listenbrainz.requests.map(\.listenedTracks.count), [100], "sending stops at the 429")
        XCTAssertEqual(lastfm.requests.count, 5)

        // A minute later, even on Sync Now, ListenBrainz isn't asked yet;
        // Last.fm still gets the new play.
        let fresh = listen("Fresh", at: now + 60)
        _ = await queue.flush(now: now + 60, retryingWaits: true)
        XCTAssertEqual(listenbrainz.requests.count, 1, "the wait ListenBrainz asked for holds every play")
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Fresh"])
        XCTAssertTrue(fresh.lastfmSent)
        XCTAssertTrue(plays.allSatisfy { $0.attempts == 0 && !$0.listenbrainzSent })

        _ = await queue.flush(now: now + 121)
        XCTAssertEqual(listenbrainz.requests.map(\.listenedTracks.count), [100, 100, 100, 51])
        XCTAssertTrue(plays.allSatisfy(\.listenbrainzSent))
        XCTAssertTrue(fresh.listenbrainzSent)
    }

    /// ListenBrainz: asks to wait `seconds` on its first request, then takes
    /// every request.
    private func listenbrainzWaiting(_ seconds: Int) -> ClosureTransport {
        let answers = LockedBox(0)
        return ClosureTransport { _ in
            answers.value += 1
            if answers.value > 1 { return Self.lbOK }
            return .json(#"{"code":429}"#, status: 429, headers: ["Retry-After": "\(seconds)"])
        }
    }

    /// Last.fm: takes every play and every now-playing.
    private var lastfmTakingAll: ClosureTransport {
        ClosureTransport { request in
            request.lastfmMethod == "track.scrobble" ? Self.lastfmAnswer(request.scrobbledTracks.count) : .json("{}")
        }
    }

    // Now-playing went to ListenBrainz during the wait its Retry-After asked
    // for, and a Retry-After on now-playing held nothing.
    func testNowPlayingKeepsListenBrainzRetryAfter() async throws {
        let listenbrainz = listenbrainzWaiting(120)
        let queue = queue(lastfm: lastfmTakingAll, listenbrainz: listenbrainz)
        let playing = Scrobble(artist: "Artist", track: "Now", durationSec: 200, listenedAt: now)
        await queue.sendNowPlaying(playing, now: now)
        XCTAssertEqual(listenbrainz.requests.count, 1)

        let fresh = listen("Fresh", at: now + 60)
        await queue.sendNowPlaying(playing, now: now + 60)
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(listenbrainz.requests.count, 1, "the wait holds now-playing and plays")
        XCTAssertTrue(fresh.lastfmSent)
        XCTAssertFalse(fresh.listenbrainzSent)

        _ = await queue.flush(now: now + 121)
        XCTAssertTrue(fresh.listenbrainzSent)
    }

    // Last.fm's rate limit (error 29) held only the plays of the batch it
    // answered. The next play, and each now-playing, went to Last.fm at
    // once and kept the limit going.
    func testLastFMRateLimitHoldsEveryPlayForFiveMinutes() async throws {
        let answers = LockedBox(0)
        let lastfm = ClosureTransport { request in
            answers.value += 1
            if answers.value > 1 { return Self.lastfmAnswer(request.scrobbledTracks.count) }
            return .json(#"{"error":29,"message":"Rate Limit Exceeded"}"#, status: 429)
        }
        let queue = queue(lastfm: lastfm, listenbrainz: ClosureTransport { _ in Self.lbOK })
        let plays = try store(2)
        _ = await queue.flush(now: now)
        XCTAssertEqual(lastfm.requests.count, 1)
        XCTAssertTrue(plays.allSatisfy { !$0.lastfmSent && $0.attempts == 0 && $0.retryAfter == now + 300 })

        let fresh = listen("Fresh", at: now + 60)
        _ = await queue.flush(now: now + 60, retryingWaits: true)
        await queue.sendNowPlaying(fresh.scrobble, now: now + 60)
        XCTAssertEqual(lastfm.requests.count, 1, "the limit holds every play and now-playing, on Sync Now too")
        XCTAssertTrue(fresh.listenbrainzSent, "ListenBrainz still gets the new play")
        XCTAssertFalse(fresh.lastfmSent)

        _ = await queue.flush(now: now + 301)
        XCTAssertEqual(lastfm.requests.count, 2)
        XCTAssertTrue((plays + [fresh]).allSatisfy(\.lastfmSent))
    }

    // A new ListenBrainz login waited out the Retry-After the old one was
    // given, up to a day.
    func testNewLoginEndsTheOldLoginsWait() async throws {
        let listenbrainz = listenbrainzWaiting(86400)
        let token = LockedBox<String?>("OLD")
        let queue = queue(lastfm: lastfmTakingAll, listenbrainz: listenbrainz, token: token)
        let first = try store(1)[0]
        _ = await queue.flush(now: now)
        XCTAssertEqual(listenbrainz.requests.count, 1)

        let fresh = listen("Fresh", at: now + 60)
        queue.credentialsChanged(.lastfm)
        _ = await queue.flush(now: now + 60)
        XCTAssertEqual(listenbrainz.requests.count, 1, "a Last.fm login doesn't end ListenBrainz's wait")
        XCTAssertTrue(fresh.lastfmSent)

        token.value = "NEW"
        queue.credentialsChanged(.listenbrainz)
        let next = listen("Next", at: now + 120)
        _ = await queue.flush(now: now + 120)
        XCTAssertEqual(listenbrainz.requests.dropFirst().first?.authorization, "Token NEW")
        XCTAssertTrue([first, fresh, next].allSatisfy(\.listenbrainzSent), "the new login sends at once")
    }

    // The service's own wait ended with a new login, but each play kept its
    // wait from the old one, until a new play went through.
    func testNewLoginSendsThePlaysThatWaitedWithTheOldOne() async throws {
        let listenbrainz = listenbrainzWaiting(86400)
        let token = LockedBox<String?>("OLD")
        let listenbrainzQueue = queue(lastfm: lastfmTakingAll, listenbrainz: listenbrainz, token: token)
        let refusedPlays = try store(2)
        _ = await listenbrainzQueue.flush(now: now)
        XCTAssertTrue(refusedPlays.allSatisfy { $0.lastfmSent && $0.retryAfter == now + 86400 })
        token.value = "NEW"
        listenbrainzQueue.credentialsChanged(.listenbrainz)
        _ = await listenbrainzQueue.flush(now: now + 60)
        XCTAssertEqual(listenbrainz.requests.last?.authorization, "Token NEW")
        XCTAssertTrue(refusedPlays.allSatisfy(\.listenbrainzSent), "ListenBrainz's Retry-After was for the old login")

        // Last.fm's daily limit is the account's, so another account can send.
        let limited = LockedBox(true)
        let lastfm = ClosureTransport { request in
            let count = request.scrobbledTracks.count
            return Self.lastfmAnswer(count, ignoredCodes: limited.value ? Array(repeating: 5, count: count) : nil)
        }
        let sessionKey = LockedBox<String?>("OLD")
        let lastfmQueue = queue(lastfm: lastfm, listenbrainz: StubTransport(), sessionKey: sessionKey, token: LockedBox(nil))
        let limitedPlays = [listen("One", at: now + 120), listen("Two", at: now + 420)]
        _ = await lastfmQueue.flush(now: now + 800)
        XCTAssertTrue(limitedPlays.allSatisfy { !$0.lastfmSent && $0.nextAttemptAt! >= now + 800 + 3600 })
        limited.value = false
        sessionKey.value = "NEW"
        lastfmQueue.credentialsChanged(.lastfm)
        _ = await lastfmQueue.flush(now: now + 860)
        XCTAssertTrue(limitedPlays.allSatisfy(\.lastfmSent))
    }

    // What a new login doesn't end: the wait of a play that no longer owes
    // that service, and a wait after a counted try, which is about the play.
    func testNewLoginKeepsWaitsThatAreNotAboutIt() throws {
        let queue = queue(lastfm: lastfmTakingAll, listenbrainz: StubTransport())
        let plays = try store(3)
        for play in plays {
            play.transientFailures = 2
            play.nextAttemptAt = now + 3600
        }
        plays[0].lastfmSent = true
        plays[1].attempts = 1
        try container.mainContext.save()

        queue.credentialsChanged(.lastfm)
        XCTAssertEqual(plays[0].nextAttemptAt, now + 3600, "it waits for ListenBrainz")
        XCTAssertEqual(plays[1].nextAttemptAt, now + 3600, "the failure was the play's")
        XCTAssertNil(plays[2].nextAttemptAt)
        XCTAssertEqual(plays[2].transientFailures, 2, "if the service is still down, the next wait isn't shorter")
    }

    // A failure of a new play noted before the clock was set back is dated
    // after the takes that follow. The service then looked down until the
    // take was 15 minutes old, and a play alone never counted a try.
    func testFailureNotedBeforeTheClockWentBackCameFirst() async throws {
        let (lastfm, lb) = choking(on: "Track 1")
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let bad = try await pinTrackOne(queue)
        for service in ServiceKind.allCases {
            defaults.set(now + 3600, forKey: "queue.newPlayFailed.\(service.rawValue)")
        }

        _ = await queue.flush(now: bad.nextAttemptAt! + 1)
        XCTAssertEqual(lastfm.requests.last?.scrobbledTracks, ["Track 1"])
        XCTAssertEqual(bad.attempts, 2, "the service took a play after that failure")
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
/// network is up). `whileOut` runs before the answer, as the user would act
/// while the request is out.
private final class ClosureTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let respond: @Sendable (URLRequest) -> StubTransport.Response
    private let whileOut: (@Sendable (URLRequest) async -> Void)?

    var requests: [URLRequest] { lock.withLock { recorded } }

    init(_ respond: @escaping @Sendable (URLRequest) -> StubTransport.Response,
         whileOut: (@Sendable (URLRequest) async -> Void)? = nil) {
        self.respond = respond
        self.whileOut = whileOut
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        await whileOut?(request)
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

    /// The track names in a ListenBrainz `submit-listens` request.
    var listenedTracks: [String] {
        (jsonBody?["payload"] as? [NSDictionary] ?? []).compactMap {
            $0.value(forKeyPath: "track_metadata.track_name") as? String
        }
    }
}
