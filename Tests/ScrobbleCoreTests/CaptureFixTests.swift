import SwiftData
import XCTest
@testable import ScrobbleCore

/// Timing and duplicate fixes in live capture and Recently Played.
final class PlaybackTimingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func track(_ id: String = "A", duration: Int? = 200) -> PlayingTrack {
        PlayingTrack(id: id, artist: "Artist \(id)", title: "Title \(id)", durationSec: duration)
    }

    private func scrobbles(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .scrobble(let s) = $0 { s } else { nil } }
    }

    private func finished(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .finished(let s) = $0 { s } else { nil } }
    }

    // A track skipped to while paused, played an hour later, started an hour later.
    func testTrackLoadedPausedStartsWhenPlaybackBegins() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .paused, at: t0)
        _ = tracker.handle(track: track(), state: .playing, at: t0 + 3600)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 3700)).map(\.listenedAt), [t0 + 3600])
    }

    // Launched paused mid-track, then resumed: it started `position` before the resume.
    func testTrackLoadedPausedMidwayStartsAtResumeMinusPosition() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .paused, at: t0)
        _ = tracker.tick(position: 60, at: t0)
        _ = tracker.handle(track: track(), state: .playing, at: t0 + 3600)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 3700)).map(\.listenedAt), [t0 + 3600 - 60])
    }

    // The iPhone app opened while a song was 2 minutes in.
    func testTrackAlreadyPlayingStartsAtItsPosition() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 300), state: .playing, position: 120, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 151, at: t0 + 31)).map(\.listenedAt), [t0 - 120])
    }

    // iOS suspends the app: what happens meanwhile is Recently Played's job.
    func testPausedClockIgnoresTimeTheAppWasAway() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track("X"), state: .playing, at: t0)
        _ = tracker.pauseClock(at: t0 + 20)
        let events = tracker.handle(track: track("W"), state: .playing, at: t0 + 8 * 3600)
        XCTAssertTrue(scrobbles(events).isEmpty, "20 seconds of X isn't a play")
        XCTAssertTrue(finished(events).isEmpty)
    }

    func testPausingTheClockStillScrobblesWhatQualified() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track("X", duration: 200), state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.pauseClock(at: t0 + 150)).count, 1)
    }

    // Repeat One: the same track playing again after a full play is a new play.
    func testRepeatOneAfterAFullPlayIsANewPlay() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 100)).count, 1)
        let again = tracker.handle(track: track(duration: 200), state: .playing, at: t0 + 201)
        XCTAssertEqual(finished(again).map(\.playedSec), [201])
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 301)).map(\.listenedAt), [t0 + 201])
    }

    func testPositionJumpingBackAfterTheEndIsANewPlay() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        _ = tracker.tick(position: 195, at: t0 + 195)
        let looped = tracker.tick(position: 3, at: t0 + 203)
        XCTAssertEqual(finished(looped).count, 1)
        XCTAssertEqual(scrobbles(tracker.tick(position: 103, at: t0 + 303)).map(\.listenedAt), [t0 + 200])
    }

    func testResumingAfterAPauseIsNotARepeat() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        _ = tracker.handle(track: track(duration: 200), state: .paused, at: t0 + 150)
        let resumed = tracker.handle(track: track(duration: 200), state: .playing, at: t0 + 900)
        XCTAssertTrue(finished(resumed).isEmpty)
        XCTAssertTrue(scrobbles(resumed).isEmpty)
    }

    func testScrubbingBackMidTrackIsNotARepeat() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        _ = tracker.tick(position: 120, at: t0 + 120)
        XCTAssertTrue(finished(tracker.tick(position: 10, at: t0 + 125)).isEmpty)
    }
}

final class MusicPersistentIDTests: XCTestCase {
    // Music's playerInfo notification sends a signed number; AppleScript
    // returns the same ID as 16 hex digits. Both must give one key.
    func testHexAndNumberFormsGiveTheSameKey() {
        let hex = "A8E6C2A0B1D2E3F4"
        let number = Int64(bitPattern: 0xA8E6_C2A0_B1D2_E3F4)
        XCTAssertEqual(MusicPersistentID.key(hex: hex), MusicPersistentID.key(number: number))
        XCTAssertEqual(MusicPersistentID.key(number: number), "pid:\(number)")
        XCTAssertEqual(MusicPersistentID.key(hex: "0000000000000001"), "pid:1")
    }

    func testEmptyOrZeroIsNoID() {
        XCTAssertNil(MusicPersistentID.key(hex: ""))
        XCTAssertNil(MusicPersistentID.key(number: 0))
        XCTAssertNil(MusicPersistentID.key(hex: "not hex"))
    }
}

final class RecentPlaysDatesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_010_000)

    private func item(_ id: String, played: TimeInterval? = nil) -> RecentPlay {
        RecentPlay(id: id, artist: "Artist", title: "Song \(id)", album: nil, durationSec: 200,
                   lastPlayedDate: played.map(Date.init(timeIntervalSince1970:)))
    }

    // A check whose play dates failed to load mustn't erase the dates.
    func testItemThatComesBackUndatedKeepsItsDate() {
        let result = RecentPlaysDiff.newPlays(in: [item("a")], lastSeen: ["a": 1_700_000_000], now: now)
        XCTAssertTrue(result.plays.isEmpty)
        XCTAssertEqual(result.lastSeen["a"], 1_700_000_000)
    }

    // Seen undated before, dated now: only a play if that date is after the previous check.
    func testPreviouslyUndatedItemIsOnlyNewIfPlayedSinceTheLastCheck() {
        let previousCheck = Date(timeIntervalSince1970: 1_700_005_000)
        let old = RecentPlaysDiff.newPlays(in: [item("a", played: 1_700_004_000)], lastSeen: ["a": 0],
                                           previousCheck: previousCheck, now: now)
        XCTAssertTrue(old.plays.isEmpty)
        XCTAssertEqual(old.lastSeen["a"], 1_700_004_000)

        let replayed = RecentPlaysDiff.newPlays(in: [item("a", played: 1_700_006_000)], lastSeen: ["a": 0],
                                                previousCheck: previousCheck, now: now)
        XCTAssertEqual(replayed.plays.map(\.source), [.poll])
    }

    func testFailedDateFetchThenGoodOneReportsNothingTwice() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RecentPlaysDatesTests-\(UUID())"))
        let page = Data(#"{"data":[{"id":"1","type":"songs","attributes":{"name":"One","artistName":"Low","durationInMillis":200000}}]}"#.utf8)
        final class Dates: @unchecked Sendable { var fail = false }
        let dates = Dates()
        let poller = await RecentPlaysPoller(pages: 1, defaults: defaults, fetchPage: { _ in page }, fetchDated: {
            if dates.fail { throw URLError(.timedOut) }
            return [RecentPlay(id: "1", artist: "Low", title: "One", album: nil, durationSec: 200,
                               lastPlayedDate: Date(timeIntervalSince1970: 1_700_000_000))]
        })
        _ = try await poller.poll(now: now)               // baseline, dated
        dates.fail = true
        let undated = try await poller.poll(now: now + 300)
        dates.fail = false
        let dated = try await poller.poll(now: now + 600)
        XCTAssertTrue(undated.plays.isEmpty)
        XCTAssertTrue(dated.plays.isEmpty, "the same old play isn't new again")
    }
}

@MainActor
final class RecentPlaysStoreFirstTests: XCTestCase {
    // Plays are stored before any MusicBrainz lookup, so a suspended app
    // doesn't lose the ones it hadn't got to.
    func testEnqueueWithoutLookupThenResolve() async throws {
        let container = try ModelContainerFactory.inMemory()
        let mb = StubTransport(MusicBrainzFixtures.empty)
        let client = MusicBrainzClient(transport: mb, now: { Date(timeIntervalSince1970: 0) }, sleep: { _ in })
        let resolver = MBIDResolver(modelContainer: container, client: client)
        let queue = ScrobbleQueue(
            context: container.mainContext, lastfm: nil, listenbrainz: ListenBrainzClient(transport: StubTransport()),
            resolver: resolver, credentials: { Credentials(lastfmSessionKey: nil, listenbrainzToken: nil) },
            defaults: try XCTUnwrap(UserDefaults(suiteName: "StoreFirst-\(UUID())"))
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = try await queue.enqueue(
            Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now - 600),
            source: .poll, now: now, resolvingMBID: false
        )
        XCTAssertTrue(mb.requests.isEmpty, "no lookup before the play is stored")
        XCTAssertNil(record.recordingMBID)

        await queue.resolveMissingMBIDs([record], now: now)
        XCTAssertEqual(mb.requests.count, 1)
    }
}
