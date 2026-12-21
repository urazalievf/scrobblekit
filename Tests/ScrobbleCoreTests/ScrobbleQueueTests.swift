import SwiftData
import XCTest
@testable import ScrobbleCore

@MainActor
final class ScrobbleQueueTests: XCTestCase {
    private var container: ModelContainer!
    private var defaults: UserDefaults!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let lbOK = StubTransport.Response.json(#"{"status":"ok"}"#)

    override func setUpWithError() throws {
        container = try ModelContainerFactory.inMemory()
        defaults = MemoryDefaults()
    }

    private func lastfmAccepted(_ count: Int, ignoredCodes: [Int]? = nil) -> StubTransport.Response {
        let codes = ignoredCodes ?? Array(repeating: 0, count: count)
        let items = codes.map { ##"{"ignoredMessage":{"code":"\##($0)","#text":""}}"## }.joined(separator: ",")
        let ignored = codes.filter { $0 != 0 }.count
        return .json(##"{"scrobbles":{"@attr":{"accepted":\##(count - ignored),"ignored":\##(ignored)},"scrobble":[\##(items)]}}"##)
    }

    private func queue(
        lastfm: any HTTPTransport, listenbrainz: any HTTPTransport,
        sessionKey: String? = "SK", token: String? = "TOKEN", resolver: MBIDResolver? = nil
    ) -> ScrobbleQueue {
        ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: listenbrainz),
            resolver: resolver,
            credentials: { Credentials(lastfmSessionKey: sessionKey, listenbrainzToken: token) },
            defaults: defaults
        )
    }

    private func enqueue(_ queue: ScrobbleQueue, _ tracks: [String]) async throws -> [ScrobbleRecord] {
        var records: [ScrobbleRecord] = []
        for (index, track) in tracks.enumerated() {
            let scrobble = Scrobble(artist: "Artist", track: track, durationSec: 200,
                                    listenedAt: now - Double((tracks.count - index) * 300))
            records.append(try await queue.enqueue(scrobble, source: .poll, now: now))
        }
        return records
    }

    func testFlushSendsToBothServicesAndMarksBothFlags() async throws {
        let lastfm = StubTransport(lastfmAccepted(2))
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try await enqueue(queue, ["One", "Two"])

        let report = await queue.flush(now: now)

        XCTAssertEqual(report.lastfmSent, 2)
        XCTAssertEqual(report.listenbrainzSent, 2)
        XCTAssertTrue(records.allSatisfy { $0.lastfmSent && $0.listenbrainzSent })
        XCTAssertEqual(lastfm.requests.first?.formParameters["track[1]"], "Two")
        XCTAssertEqual(lb.requests.first?.jsonBody?["listen_type"] as? String, "import", "several listens go as import")
        XCTAssertEqual(queue.pendingCount(), 0)
    }

    func testSingleListenGoesToListenBrainzAsSingle() async throws {
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        _ = try await enqueue(queue, ["One"])
        _ = await queue.flush(now: now)
        XCTAssertEqual(lb.requests.first?.jsonBody?["listen_type"] as? String, "single")
    }

    func testPartialSuccessOnlyRetriesTheFailedService() async throws {
        let lastfm = StubTransport(lastfmAccepted(1))
        let lb = StubTransport(.json(#"{"code":503}"#, status: 503), lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]

        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertFalse(record.listenbrainzSent)
        XCTAssertEqual(record.attempts, 0, "a 503 isn't the play's fault")
        XCTAssertEqual(record.transientFailures, 1)
        XCTAssertEqual(record.nextAttemptAt, now + 30)

        _ = await queue.flush(now: now + 10)
        XCTAssertEqual(lb.requests.count, 1, "not due yet")

        _ = await queue.flush(now: now + 30)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertEqual(lastfm.requests.count, 1, "Last.fm isn't resent")
    }

    func testListenBrainzRetryAfterLengthensTheWait() async throws {
        let lb = StubTransport(.json(#"{"code":429}"#, status: 429, headers: ["Retry-After": "600"]))
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertEqual(record.nextAttemptAt, now + 600)
    }

    func testIgnoredByLastFMIsNotRetriedExceptDailyLimit() async throws {
        let lastfm = StubTransport(lastfmAccepted(2, ignoredCodes: [3, 5]))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(lbOK))
        let records = try await enqueue(queue, ["TooOld", "DailyLimit"])
        _ = await queue.flush(now: now)
        XCTAssertFalse(records[0].lastfmSent, "code 3 (timestamp too old): not on Last.fm")
        XCTAssertEqual(records[0].lastfmIgnored, 3)
        XCTAssertFalse(records[0].owesLastFM, "and it won't change on retry")
        XCTAssertFalse(records[1].lastfmSent, "code 5 (daily limit) is retried later")
        XCTAssertNil(records[1].lastfmIgnored)
        XCTAssertTrue(records[1].owesLastFM)
        XCTAssertEqual(records[1].attempts, 0, "the daily limit isn't the play's fault")
        XCTAssertEqual(records[1].transientFailures, 1)
        XCTAssertEqual(records[1].nextAttemptAt, now + 3600, "and Last.fm isn't asked again for an hour")
    }

    func testMissingCredentialsLeaveRecordsPendingWithoutCountingAttempts() async throws {
        let lastfm = StubTransport()
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb, sessionKey: nil)
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertTrue(lastfm.requests.isEmpty)
        XCTAssertFalse(record.lastfmSent)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertEqual(queue.status.lastfm, .notConnected)
    }

    func testInvalidSessionAsksForLoginWithoutCountingAttempts() async throws {
        let lastfm = StubTransport(.json(#"{"error":9,"message":"Invalid session key"}"#, status: 403))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(lbOK))
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertEqual(queue.status.lastfm, .needsLogin)
        XCTAssertEqual(record.attempts, 0)
    }

    // Edge case: a banned client (error 26) stops Last.fm scrobbling and says so.
    func testSuspendedAPIKeyDisablesLastFMUntilResumed() async throws {
        let lastfm = StubTransport(.json(#"{"error":26,"message":"Suspended API key"}"#, status: 403))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(lbOK, lbOK))
        _ = try await enqueue(queue, ["One"])
        _ = await queue.flush(now: now)
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 26))

        _ = try await enqueue(queue, ["Two"])
        _ = await queue.flush(now: now + 3600)
        XCTAssertEqual(lastfm.requests.count, 1, "no more Last.fm calls while the key is rejected")

        let reopened = self.queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        XCTAssertEqual(reopened.status.lastfm, .keyRejected(code: 26), "persists across launches")
        reopened.resumeLastFM()
        XCTAssertEqual(reopened.status.lastfm, .unknown)
    }

    // Since 1 December 2026 a key whose owner has no Last.fm Pro is refused;
    // error 10 must stop sending the same way, not retry every play.
    func testInvalidAPIKeyStopsLastFMWithoutCountingAttempts() async throws {
        let lastfm = StubTransport(.json(#"{"error":10,"message":"Invalid API key"}"#, status: 403))
        let queue = queue(lastfm: lastfm, listenbrainz: StubTransport(lbOK))
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 10))
        XCTAssertEqual(record.attempts, 0, "a rejected key isn't the play's fault")
        XCTAssertFalse(record.lastfmSent)
        XCTAssertTrue(record.listenbrainzSent, "ListenBrainz keeps working")
        XCTAssertEqual(queue.pendingCount(now: now), 0, "plays only owed to a refused Last.fm aren't waiting")
    }

    func testRejectedKeyAtLoginIsReported() {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let client = LastFMClient(apiKey: "key", sharedSecret: "secret", transport: StubTransport())
        queue.lastfmLoginFailed(LastFMError.invalidAPIKey, client: client)
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 10))
        queue.resumeLastFM()
        queue.lastfmLoginFailed(LastFMError.httpStatus(502), client: client)
        XCTAssertEqual(queue.status.lastfm, .unknown, "other login failures don't stop Last.fm")
    }

    // MARK: Key changes while a request is out

    // The old key's refusal arrives after the user saved a new key: it says
    // nothing about the new one, so Last.fm stays on.
    func testRefusalFromAReplacedKeyIsIgnored() async throws {
        let old = GatedTransport(StubTransport(.json(#"{"error":10,"message":"Invalid API key"}"#, status: 403)))
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "old", sharedSecret: "s", transport: old),
            listenbrainz: ListenBrainzClient(transport: StubTransport(lbOK)), resolver: nil,
            credentials: { Credentials(lastfmSessionKey: "SK", listenbrainzToken: "TOKEN") },
            defaults: defaults
        )
        let record = try await enqueue(queue, ["One"])[0]
        let flushing = Task { await queue.flush(now: now) }
        await old.waitUntilHeld()

        let new = StubTransport(lastfmAccepted(1))
        queue.useLastFM(LastFMClient(apiKey: "new", sharedSecret: "s", transport: new))
        old.release()
        _ = await flushing.value

        XCTAssertEqual(queue.status.lastfm, .unknown)
        XCTAssertEqual(defaults.integer(forKey: "lastfm.apiKeyRejectedCode"), 0)
        XCTAssertEqual(record.attempts, 0, "the old key's refusal isn't the play's fault")

        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent, "the new key sends it")
    }

    func testErrorFromAReplacedKeyAtLoginIsIgnored() {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let old = LastFMClient(apiKey: "key", sharedSecret: "secret", transport: StubTransport())
        queue.useLastFM(LastFMClient(apiKey: "new", sharedSecret: "s", transport: StubTransport()))
        queue.lastfmLoginFailed(LastFMError.invalidAPIKey, client: old)
        XCTAssertEqual(queue.status.lastfm, .unknown)
    }

    // A Last.fm session only works with the API key that made it.
    func testSessionMadeWithAnotherKeyIsNotUsed() async throws {
        let lastfm = StubTransport()
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: StubTransport(lbOK)), resolver: nil,
            credentials: { Credentials(lastfmSessionKey: "SK", lastfmSessionAPIKey: "other", listenbrainzToken: "TOKEN") },
            defaults: defaults
        )
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertTrue(lastfm.requests.isEmpty)
        XCTAssertFalse(record.lastfmSent)
        XCTAssertEqual(queue.status.lastfm, .notConnected)
        XCTAssertEqual(queue.pendingCount(now: now), 0)
    }

    func testSessionMadeWithTheKeyInUseIsUsed() async throws {
        let lastfm = StubTransport(lastfmAccepted(1))
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: StubTransport(lbOK)), resolver: nil,
            credentials: { Credentials(lastfmSessionKey: "SK", lastfmSessionAPIKey: "key", listenbrainzToken: "TOKEN") },
            defaults: defaults
        )
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent)
    }

    // MARK: Flushing while a flush runs

    // Logging in while a flush is out: the second request isn't dropped, the
    // flush runs once more when the first ends. The second caller (Sync Now,
    // the Sync Scrobbles shortcut) waits for that and gets what was sent,
    // instead of reading the counts before anything went out.
    func testFlushAskedForDuringAFlushWaitsForItAndRunsOnceMore() async throws {
        let session = LockedBox<String?>(nil)
        let lb = GatedTransport(StubTransport(lbOK))
        let lastfm = StubTransport(lastfmAccepted(1))
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: lb), resolver: nil,
            credentials: { Credentials(lastfmSessionKey: session.value, listenbrainzToken: "TOKEN") },
            defaults: defaults
        )
        let record = try await enqueue(queue, ["One"])[0]
        let first = Task { await queue.flush(now: now) }
        await lb.waitUntilHeld()

        session.value = "SK"
        let second = Task { await queue.flush(now: now) }
        await Task.yield() // the second caller joins the running flush

        lb.release()
        let report = await first.value
        let secondReport = await second.value
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertTrue(record.lastfmSent, "the follow-up flush sent it with the new login")
        XCTAssertEqual(report.lastfmSent, 1)
        XCTAssertEqual(report.listenbrainzSent, 1)
        XCTAssertEqual(secondReport, report, "the second caller gets the running flush's result")
        XCTAssertEqual(lastfm.requests.count, 1)
        XCTAssertEqual(lb.inner.requests.count, 1)
    }

    func testVersionZeroOneSuspensionCarriesOver() {
        defaults.set(true, forKey: "lastfm.apiKeySuspended")
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 26))
        XCTAssertNil(defaults.object(forKey: "lastfm.apiKeySuspended"))
    }

    // MARK: Played time

    private func livePlay(_ track: String, startedAt: Date, duration: Int = 200, played: Int? = nil) -> Scrobble {
        Scrobble(artist: "Artist", track: track, durationSec: duration, listenedAt: startedAt, playedSec: played)
    }

    func testListenBrainzWaitsForALivePlayToEndThenGetsThePlayedTime() async throws {
        let lastfm = StubTransport(lastfmAccepted(1))
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let start = now - 100
        let record = try await queue.enqueue(livePlay("One", startedAt: start), source: .mac, now: now)

        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent, "Last.fm gets it right away")
        XCTAssertFalse(record.listenbrainzSent, "ListenBrainz waits while it may still be playing")
        XCTAssertTrue(lb.requests.isEmpty)
        XCTAssertEqual(queue.pendingCount(now: now), 0, "waiting for the end isn't shown as waiting")

        queue.recordPlayedTime(livePlay("One", startedAt: start, played: 195))
        _ = await queue.flush(now: now + 100)
        XCTAssertTrue(record.listenbrainzSent)
        let info = (lb.requests.first?.jsonBody?["payload"] as? [NSDictionary])?.first?
            .value(forKeyPath: "track_metadata.additional_info") as? NSDictionary
        XCTAssertEqual(info?["duration_played"] as? Int, 195)
        XCTAssertEqual(info?["duration_ms"] as? Int, 200_000)
    }

    func testAPlayThatNeverEndsGoesToListenBrainzWithoutAPlayedTime() async throws {
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let start = now - 100
        let record = try await queue.enqueue(livePlay("One", startedAt: start), source: .foreground, now: now)
        _ = await queue.flush(now: now)
        XCTAssertFalse(record.listenbrainzSent)

        _ = await queue.flush(now: start + 200 + ScrobbleQueue.playedTimeGrace + 1)
        XCTAssertTrue(record.listenbrainzSent)
        let info = (lb.requests.first?.jsonBody?["payload"] as? [NSDictionary])?.first?
            .value(forKeyPath: "track_metadata.additional_info") as? NSDictionary
        XCTAssertNil(info?["duration_played"])
    }

    func testRecentlyPlayedFindsAreNotHeld() async throws {
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let record = try await queue.enqueue(livePlay("One", startedAt: now - 100), source: .poll, now: now)
        _ = await queue.flush(now: now)
        XCTAssertTrue(record.listenbrainzSent)
    }

    func testPlayedTimeThatArrivesBeforeThePlayIsStoredIsKept() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let start = now - 300
        queue.recordPlayedTime(livePlay("One", startedAt: start, played: 280))
        let record = try await queue.enqueue(livePlay("One", startedAt: start), source: .mac, now: now)
        XCTAssertEqual(record.playedSec, 280)
    }

    func testEnqueueDeduplicates() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let play = Scrobble(artist: "A", track: "B", listenedAt: now)
        _ = try await queue.enqueue(play, source: .foreground, now: now)
        _ = try await queue.enqueue(play, source: .poll, now: now)
        XCTAssertEqual(queue.pendingCount(), 1)
    }

    func testRetryNowClearsFailureState() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let record = try await enqueue(queue, ["One"])[0]
        record.attempts = 10
        record.permanentlyFailed = true
        record.nextAttemptAt = now + 999
        queue.retryNow(record)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertFalse(record.permanentlyFailed)
        XCTAssertNil(record.nextAttemptAt)
    }

    // MARK: Cancellation

    // iOS ends an expired background task by cancelling it. Before, every
    // request then failed with URLError.cancelled and each due play got a
    // counted failure and "Retrying: cancelled"; ten of those and it was
    // given up on.
    func testCancelledRequestsAreNotFailures() async throws {
        let lastfm = StubTransport(.failure(URLError(.cancelled)))
        let lb = StubTransport(.failure(CancellationError()))
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]

        let report = await queue.flush(now: now)
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertNil(record.nextAttemptAt)
        XCTAssertNil(record.lastError)
        XCTAssertEqual(queue.status.lastfm, .unknown, "not shown as a problem")
        XCTAssertEqual(queue.status.listenbrainz, .unknown)
    }

    func testFlushInACancelledTaskSendsNothing() async throws {
        let lastfm = StubTransport(lastfmAccepted(1))
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]

        let task = Task { await queue.flush(now: now) }
        task.cancel()
        _ = await task.value
        XCTAssertTrue(lastfm.requests.isEmpty)
        XCTAssertTrue(lb.requests.isEmpty)
        XCTAssertEqual(record.attempts, 0)
    }

    // Cancelled while the first of two batches is out: that batch counts,
    // the second isn't sent, and nothing is held against the plays.
    func testCancellingStopsBetweenBatchesAndKeepsWhatWasSent() async throws {
        let lastfm = GatedTransport(StubTransport(lastfmAccepted(50), lastfmAccepted(10)))
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try await enqueue(queue, (1...60).map { "Track \($0)" })

        let task = Task { await queue.flush(now: now) }
        await lastfm.waitUntilHeld()
        task.cancel()
        lastfm.release()
        let report = await task.value

        XCTAssertEqual(lastfm.inner.requests.count, 1, "the second batch isn't sent")
        XCTAssertEqual(report.lastfmSent, 50)
        XCTAssertEqual(records.filter(\.lastfmSent).count, 50)
        XCTAssertTrue(lb.requests.isEmpty)
        XCTAssertTrue(records.allSatisfy { $0.attempts == 0 })
    }

    // MARK: Saving as it goes

    // The app can be killed between batches. Last.fm's accepted batch is
    // saved before ListenBrainz is asked, so it isn't sent to Last.fm twice.
    func testAcceptedBatchIsSavedBeforeTheNextRequest() async throws {
        let lb = GatedTransport(StubTransport(lbOK))
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        _ = try await enqueue(queue, ["One"])

        let task = Task { await queue.flush(now: now) }
        await lb.waitUntilHeld()
        let saved = try ModelContext(container).fetch(FetchDescriptor<ScrobbleRecord>())
        XCTAssertEqual(saved.map(\.lastfmSent), [true], "in the store, not only in memory")
        lb.release()
        _ = await task.value
    }

    // MARK: Plays deleted while a request is out

    func testPlayDeletedWhileItsBatchIsOutIsLeftAlone() async throws {
        let lastfm = GatedTransport(StubTransport(lastfmAccepted(2)))
        let lb = StubTransport(lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let records = try await enqueue(queue, ["One", "Two"])

        let task = Task { await queue.flush(now: now) }
        await lastfm.waitUntilHeld()
        queue.delete(records[0])
        lastfm.release()
        let report = await task.value

        XCTAssertEqual(report.lastfmSent, 1)
        XCTAssertEqual(report.listenbrainzSent, 1, "the deleted play isn't sent on")
        XCTAssertTrue(records[1].lastfmSent)
        XCTAssertEqual(lb.requests.first?.jsonBody?["listen_type"] as? String, "single")
        let left = try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>())
        XCTAssertEqual(left.map(\.track), ["Two"])
    }

    private func gatedResolver() -> (MBIDResolver, GatedTransport) {
        let musicbrainz = GatedTransport(StubTransport(MusicBrainzFixtures.reckoner))
        let client = MusicBrainzClient(transport: musicbrainz, now: { Date(timeIntervalSince1970: 0) }, sleep: { _ in })
        return (MBIDResolver(modelContainer: container, client: client), musicbrainz)
    }

    private let reckoner = Scrobble(artist: "Radiohead", track: "Reckoner", album: "In Rainbows",
                                    durationSec: 290, listenedAt: Date(timeIntervalSince1970: 1_799_999_000))

    func testPlayDeletedDuringItsMusicBrainzLookupIsLeftAlone() async throws {
        let (resolver, musicbrainz) = gatedResolver()
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport(), resolver: resolver)
        let record = try await queue.enqueue(reckoner, source: .poll, now: now, resolvingMBID: false)

        let resolving = Task { await queue.resolveMissingMBIDs([record], now: now) }
        await musicbrainz.waitUntilHeld()
        queue.delete(record)
        musicbrainz.release()
        await resolving.value

        XCTAssertNil(record.recordingMBID, "not written to after it was deleted")
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>()).isEmpty)
    }

    // MARK: Live plays are stored first

    // The MusicBrainz lookup waits its turn and can take up to a minute.
    // The play is saved before it starts, so a suspended or quit app
    // doesn't lose it.
    func testLivePlayIsStoredBeforeItsMusicBrainzLookup() async throws {
        let (resolver, musicbrainz) = gatedResolver()
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport(), resolver: resolver)

        let enqueueing = Task { _ = try await queue.enqueue(reckoner, source: .mac, now: now) }
        await musicbrainz.waitUntilHeld()
        let saved = try ModelContext(container).fetch(FetchDescriptor<ScrobbleRecord>())
        XCTAssertEqual(saved.map(\.track), ["Reckoner"], "saved while MusicBrainz is asked")

        musicbrainz.release()
        try await enqueueing.value
        let record = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>()).first)
        XCTAssertEqual(record.recordingMBID, "d9b46ecb-5472-4dcd-8fa4-dd6723189e27")
        XCTAssertEqual(record.releaseMBID, "f6efda86-0000-4000-8000-000000000000")
    }

    // MARK: Errors on plays

    // With one service connected a play is never sent to both, so its error
    // has to clear when the service that owes it takes it.
    func testErrorClearsWhenThePlayIsSent() async throws {
        let lb = StubTransport(.failure(URLError(.notConnectedToInternet)), lbOK)
        let queue = queue(lastfm: StubTransport(), listenbrainz: lb, sessionKey: nil)
        let record = try await enqueue(queue, ["One"])[0]

        _ = await queue.flush(now: now)
        XCTAssertNotNil(record.lastError)
        _ = await queue.flush(now: now + 30)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertNil(record.lastError)
    }

    func testErrorStaysWhileAnotherServiceStillFails() async throws {
        let lb = StubTransport(.json(#"{"code":503}"#, status: 503))
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertEqual(record.lastError, "ListenBrainz isn't answering. ScrobbleKit will try again.")
    }

    // MARK: Expired logins

    // A dead session or token gets one request, not one a minute, until the
    // user logs in again.
    func testExpiredLoginIsNotRetriedUntilCredentialsChange() async throws {
        let lastfm = StubTransport(.json(#"{"error":9,"message":"Invalid session key"}"#, status: 403), lastfmAccepted(1))
        let lb = StubTransport(.json(#"{"code":401,"error":"Invalid token"}"#, status: 401), lbOK)
        let queue = queue(lastfm: lastfm, listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]

        _ = await queue.flush(now: now)
        XCTAssertEqual(queue.status.lastfm, .needsLogin)
        XCTAssertEqual(queue.status.listenbrainz, .needsLogin)

        _ = await queue.flush(now: now + 60)
        await queue.sendNowPlaying(reckoner)
        XCTAssertEqual(lastfm.requests.count, 1)
        XCTAssertEqual(lb.requests.count, 1)
        XCTAssertEqual(queue.status.lastfm, .needsLogin)

        queue.credentialsChanged(.lastfm)
        queue.credentialsChanged(.listenbrainz)
        _ = await queue.flush(now: now + 120)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertTrue(record.listenbrainzSent)
    }

    // MARK: Listens ListenBrainz refuses

    private let lbRefused = StubTransport.Response.json(
        #"{"code":400,"error":"Value for track_name is too long."}"#, status: 400
    )

    // One listen ListenBrainz won't take used to fail its whole batch of up
    // to 100, ten times over; then every play in it was given up on, and
    // what Last.fm still owed was dropped with it.
    func testOneRefusedListenDoesNotSinkItsBatch() async throws {
        let session = LockedBox<String?>(nil)
        // [A B C D] refused; [A B] taken; [C D] refused; [C] refused; [D] taken.
        let lb = StubTransport(lbRefused, lbOK, lbRefused, lbRefused, lbOK)
        let lastfm = StubTransport(lastfmAccepted(4))
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "key", sharedSecret: "secret", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: lb), resolver: nil,
            credentials: { Credentials(lastfmSessionKey: session.value, listenbrainzToken: "TOKEN") },
            defaults: defaults
        )
        let records = try await enqueue(queue, ["A", "B", "C", "D"])

        let report = await queue.flush(now: now)
        XCTAssertEqual(lb.requests.count, 5)
        XCTAssertEqual(records.map(\.listenbrainzSent), [true, true, false, true])
        XCTAssertEqual(records[2].listenbrainzRefusal, "ListenBrainz refused this request.")
        XCTAssertEqual(records[2].lastError, records[2].listenbrainzRefusal)
        XCTAssertEqual(records[2].attempts, 0, "resending won't help, so it isn't a retry")
        XCTAssertFalse(records[2].permanentlyFailed, "Last.fm can still take it")
        XCTAssertEqual(report.listenbrainzSent, 3)
        XCTAssertEqual(report.failed, 1)
        XCTAssertEqual(queue.failedCount(), 0, "the refusal shows on the play, not as a failed count")
        XCTAssertEqual(queue.status.listenbrainz, .ok)

        _ = await queue.flush(now: now + 3600)
        XCTAssertEqual(lb.requests.count, 5, "not sent to ListenBrainz again")

        session.value = "SK"
        queue.credentialsChanged(.lastfm)
        _ = await queue.flush(now: now + 7200)
        XCTAssertTrue(records.allSatisfy(\.lastfmSent), "Last.fm gets every play, the refused one too")
        XCTAssertEqual(records[2].lastError, records[2].listenbrainzRefusal, "the refusal still shows")
        XCTAssertEqual(queue.pendingCount(now: now + 7200), 0)
    }

    // What the iPhone's Sync intent reports as still on the phone: a play
    // Last.fm ignored, or ListenBrainz refused, isn't waiting for anything.
    func testUnsentCountLeavesOutPlaysAServiceWontTake() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport(), sessionKey: nil, token: nil)
        let records = try await enqueue(queue, ["Neither", "Ignored", "Refused", "Both", "Failed", "Last.fm only"])
        records[1].lastfmIgnored = 3
        records[1].listenbrainzSent = true
        records[2].listenbrainzRefusal = "ListenBrainz refused this request."
        records[2].lastfmSent = true
        records[3].lastfmSent = true
        records[3].listenbrainzSent = true
        records[4].permanentlyFailed = true
        records[5].lastfmSent = true
        try container.mainContext.save()

        XCTAssertEqual(queue.unsentCount(), 2, "Neither, and the one ListenBrainz still owes")
    }

    func testRetryingARefusedListenSendsItToListenBrainzAgain() async throws {
        let lb = StubTransport(lbRefused, lbOK)
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]
        _ = await queue.flush(now: now)
        XCTAssertNotNil(record.listenbrainzRefusal)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertFalse(RetryPolicy.isDue(record, now: now), "nothing left to send")

        queue.retryNow(record)
        XCTAssertEqual(queue.failedCount(), 0)
        _ = await queue.flush(now: now)
        XCTAssertTrue(record.listenbrainzSent)
        XCTAssertNil(record.lastError)
    }

    // A play that failed on both services nine times and then reached
    // Last.fm isn't given up on at ListenBrainz's next failure: Last.fm's
    // failures no longer count against it.
    func testAServiceTakingThePlayStartsTheFailureCountAgain() async throws {
        // An answer that counts a try: an unreadable success no longer does.
        let lb = StubTransport(.json(#"{"code":404,"error":"Not found"}"#, status: 404))
        let queue = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: lb)
        let record = try await enqueue(queue, ["One"])[0]
        record.attempts = 9
        _ = await queue.flush(now: now)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertEqual(record.attempts, 1)
        XCTAssertFalse(record.permanentlyFailed)
    }

    // MARK: Connected services

    func testPendingCountOnlyCountsConnectedServices() async throws {
        let lastfmOnly = queue(lastfm: StubTransport(lastfmAccepted(1)), listenbrainz: StubTransport(), token: nil)
        let record = try await enqueue(lastfmOnly, ["One"])[0]
        XCTAssertEqual(lastfmOnly.pendingCount(now: now), 1)
        _ = await lastfmOnly.flush(now: now)
        XCTAssertTrue(record.lastfmSent)
        XCTAssertEqual(lastfmOnly.pendingCount(now: now), 0, "ListenBrainz isn't connected")

        let listenbrainzOnly = queue(lastfm: StubTransport(), listenbrainz: StubTransport(), sessionKey: nil)
        XCTAssertEqual(listenbrainzOnly.pendingCount(now: now), 1)
        let neither = queue(lastfm: StubTransport(), listenbrainz: StubTransport(), sessionKey: nil, token: nil)
        XCTAssertEqual(neither.pendingCount(now: now), 0)
    }

    // MARK: Deleted plays

    // Recently Played only compares against stored plays, so a deleted play
    // came back at the next check. The queue remembers it for 30 days.
    func testDeletedPlayIsRememberedForThirtyDays() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let records = try await enqueue(queue, ["One", "Two"])
        let deleted = records[0].scrobble
        queue.delete(records[0], now: now)

        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>()).map(\.track), ["Two"])
        XCTAssertEqual(queue.recentlyDeleted(now: now + 29 * 86400), [deleted])
        let relaunched = self.queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        XCTAssertEqual(relaunched.recentlyDeleted(now: now), [deleted], "kept across launches")
        XCTAssertTrue(queue.recentlyDeleted(now: now + 31 * 86400).isEmpty)
    }

    func testDeletingAPlayTwiceIsHarmless() async throws {
        let queue = queue(lastfm: StubTransport(), listenbrainz: StubTransport())
        let record = try await enqueue(queue, ["One"])[0]
        queue.delete(record, now: now)
        queue.delete(record, now: now)
        queue.retryNow(record)
        XCTAssertEqual(queue.recentlyDeleted(now: now).count, 1)
    }
}

final class AuthTests: XCTestCase {
    func testLastFMAuthURLAndCallbackToken() throws {
        XCTAssertEqual(
            LastFMAuth.authorizationURL(apiKey: "KEY").absoluteString,
            "https://www.last.fm/api/auth/?api_key=KEY&cb=scrobblekit://lastfm-callback"
        )
        XCTAssertEqual(LastFMAuth.token(from: URL(string: "scrobblekit://lastfm-callback?token=abc123")!), "abc123")
        XCTAssertNil(LastFMAuth.token(from: URL(string: "scrobblekit://other?token=abc123")!))
        XCTAssertNil(LastFMAuth.token(from: URL(string: "scrobblekit://lastfm-callback")!))
    }

    func testLastFMLoginStoresSessionInKeychain() async throws {
        let keychain = InMemoryKeychain()
        let store = KeychainStore(backend: keychain)
        let transport = StubTransport(.json(#"{"session":{"name":"feruz","key":"SK1","subscriber":0}}"#))
        let auth = LastFMAuth(client: LastFMClient(apiKey: "k", sharedSecret: "s", transport: transport), keychain: store)

        let session = try await auth.completeLogin(token: "tok")
        XCTAssertEqual(session.username, "feruz")
        XCTAssertEqual(auth.sessionKey, "SK1")
        XCTAssertEqual(auth.username, "feruz")

        try auth.logOut()
        XCTAssertNil(auth.sessionKey)
        XCTAssertNil(auth.username)
    }

    func testListenBrainzConnectValidatesBeforeStoring() async throws {
        let store = KeychainStore(backend: InMemoryKeychain())
        let invalid = ListenBrainzAuth(
            client: ListenBrainzClient(transport: StubTransport(.json(#"{"code":200,"valid":false}"#))), keychain: store
        )
        do {
            _ = try await invalid.connect(token: "bad")
            XCTFail("expected invalidToken")
        } catch {
            XCTAssertEqual(error as? ListenBrainzError, .invalidToken)
        }
        XCTAssertNil(invalid.token)

        let valid = ListenBrainzAuth(
            client: ListenBrainzClient(transport: StubTransport(.json(#"{"code":200,"valid":true,"user_name":"urazaliev"}"#))),
            keychain: store
        )
        let user = try await valid.connect(token: "  good-token \n")
        XCTAssertEqual(user, "urazaliev")
        XCTAssertEqual(valid.token, "good-token", "whitespace from pasting is trimmed")
        XCTAssertEqual(valid.username, "urazaliev")
    }

    func testListenBrainzListensDecode() async throws {
        let transport = StubTransport(.json("""
        {"payload":{"count":1,"user_id":"urazaliev","listens":[
          {"listened_at":1700000000,"track_metadata":{"artist_name":"Radiohead","track_name":"Reckoner","release_name":"In Rainbows"}}]}}
        """))
        let listens = try await ListenBrainzClient(transport: transport)
            .listens(user: "urazaliev", since: Date(timeIntervalSince1970: 1_699_990_000))
        XCTAssertEqual(listens, [Scrobble(artist: "Radiohead", track: "Reckoner", album: "In Rainbows",
                                          listenedAt: Date(timeIntervalSince1970: 1_700_000_000))])
        XCTAssertEqual(
            transport.requests.first?.url?.absoluteString,
            "https://api.listenbrainz.org/1/user/urazaliev/listens?min_ts=1699990000&count=100"
        )
    }
}

final class StatusSummaryTests: XCTestCase {
    private func summary(
        lastfm: ServiceState = .ok, listenbrainz: ServiceState = .ok,
        connected: (Bool, Bool) = (true, true), pending: Int = 0, failed: Int = 0
    ) -> StatusSummary {
        StatusSummary.make(
            status: QueueStatus(lastfm: lastfm, listenbrainz: listenbrainz, lastFlush: nil),
            lastfmConnected: connected.0, listenbrainzConnected: connected.1, pending: pending, failed: failed
        )
    }

    func testMostUrgentStateWins() {
        XCTAssertEqual(summary(), StatusSummary(level: .good, headline: "All caught up"))
        XCTAssertEqual(summary(pending: 3).level, .attention)
        XCTAssertEqual(summary(pending: 3).headline, "3 scrobbles waiting")
        XCTAssertEqual(summary(listenbrainz: .failing("ListenBrainz HTTP 503"), pending: 1).headline,
                       "Retrying ListenBrainz")
        XCTAssertEqual(summary(pending: 2, failed: 1).headline, "1 scrobble failed")
        XCTAssertEqual(summary(lastfm: .keyRejected(code: 10), failed: 4).headline,
                       "Last.fm refused the API key")
        XCTAssertEqual(summary(connected: (false, false)).level, .problem)
        XCTAssertEqual(summary(connected: (false, false)).headline, "Connect ListenBrainz or Last.fm")
        XCTAssertEqual(summary(connected: (true, false)).headline, "ListenBrainz not connected")
    }

    // ListenBrainz alone is a complete setup; Last.fm is optional.
    func testListenBrainzWithoutLastFMIsAllGood() {
        XCTAssertEqual(summary(connected: (false, true)), StatusSummary(level: .good, headline: "All caught up"))
    }
}
