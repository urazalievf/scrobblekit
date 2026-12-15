import SwiftData
import XCTest
@testable import ScrobbleCore

/// Live capture and Recently Played checks that must neither lose nor double
/// a play: the song the iPhone app was following when it left the screen,
/// reopening the app on the same play, Repeat One on the Mac, and checks for
/// plays from other devices.
@MainActor
final class CaptureReliabilityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var container: ModelContainer!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        container = try ModelContainerFactory.inMemory()
        defaults = MemoryDefaults()
    }

    /// Recently Played as the Apple Music API lists it: undated, 200 seconds
    /// each, artist "Low", the title as the ID.
    private final class Feed: @unchecked Sendable {
        var tracks: [String]
        init(_ tracks: [String]) { self.tracks = tracks }

        func page() -> Data {
            let items = tracks.map {
                #"{"id":"\#($0)","type":"songs","attributes":{"name":"\#($0)","artistName":"Low","durationInMillis":200000}}"#
            }.joined(separator: ",")
            return Data(#"{"data":[\#(items)]}"#.utf8)
        }
    }

    private func makeQueue() -> ScrobbleQueue {
        ScrobbleQueue(context: container.mainContext, lastfm: nil, listenbrainz: ListenBrainzClient(transport: StubTransport()),
                      resolver: nil, credentials: { Credentials(lastfmSessionKey: nil, listenbrainzToken: nil) },
                      defaults: defaults)
    }

    private func makeSync(_ feed: Feed, _ queue: ScrobbleQueue, listenbrainz: HTTPTransport = StubTransport()) -> RecentPlaysSync {
        let poller = RecentPlaysPoller(pages: 1, defaults: defaults, fetchPage: { _ in feed.page() }, fetchDated: { [] })
        return RecentPlaysSync(poller: poller, queue: queue, listenbrainz: ListenBrainzClient(transport: listenbrainz))
    }

    private func stored(_ queue: ScrobbleQueue) -> [Scrobble] {
        queue.scrobbles(from: .distantPast, to: .distantFuture)
    }

    private func scrobbles(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .scrobble(let s) = $0 { s } else { nil } }
    }

    private func nowPlaying(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .nowPlaying(let s) = $0 { s } else { nil } }
    }

    private func finished(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .finished(let s) = $0 { s } else { nil } }
    }

    private let words = PlayingTrack(id: "pid:1", artist: "Low", title: "Words", durationSec: 200)

    // MARK: The play the iPhone app was following when it left (bug 2)

    // The app leaves the screen 30 seconds into a 4-minute song.
    func testEndCurrentBeforeHalfReportsAbandoned() {
        var tracker = PlaybackTracker()
        let song = PlayingTrack(id: "pid:1", artist: "Low", title: "Words", durationSec: 240)
        _ = tracker.handle(track: song, state: .playing, position: 0, at: now)
        _ = tracker.tick(position: 30, at: now + 30)
        XCTAssertEqual(tracker.endCurrent(at: now + 30),
                       [.abandoned(Scrobble(artist: "Low", track: "Words", durationSec: 240, listenedAt: now))])
    }

    // Plays that could never count aren't reported: nothing to catch later.
    func testEndCurrentReportsNothingForAPlayThatCouldNotCount() {
        var paused = PlaybackTracker()
        _ = paused.handle(track: words, state: .paused, position: 30, at: now)
        XCTAssertTrue(paused.endCurrent(at: now + 10).isEmpty, "never seen playing")

        var short = PlaybackTracker()
        _ = short.handle(track: PlayingTrack(id: "pid:2", artist: "Low", title: "Intro", durationSec: 25),
                         state: .playing, position: 0, at: now)
        XCTAssertTrue(short.endCurrent(at: now + 10).isEmpty, "too short to scrobble")

        let podcast = PlayingTrack(id: "pid:3", artist: "Show", title: "Episode", durationSec: 3600, isPodcast: true)
        var episode = PlaybackTracker()
        _ = episode.handle(track: podcast, state: .playing, position: 0, at: now)
        XCTAssertTrue(episode.endCurrent(at: now + 10).isEmpty, "podcasts never scrobble")
    }

    // It played on in the background: Recently Played must not skip it as
    // a play seen here.
    func testAbandonedPlayIsCaughtByRecentlyPlayed() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)

        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now + 100)
        events += tracker.tick(position: 30, at: now + 130)
        events += tracker.endCurrent(at: now + 130)
        events.forEach { seen.note($0, now: now + 130) }

        feed.tracks = ["Words", "Old"]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays, now: now + 600)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays, now: now + 1200)
        XCTAssertEqual(stored(queue).map(\.track), ["Words"])
    }

    // A check stored the play while the app was away; the app comes back
    // while it plays on, picks up the same play, and it counts.
    func testLiveReplayAfterPollDoesNotDouble() async throws {
        let queue = makeQueue()
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now + 100)
        events += tracker.tick(position: 30, at: now + 130)
        events += tracker.endCurrent(at: now + 130)
        try await queue.enqueue(Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now + 40),
                                source: .inferred, now: now + 150, resolvingMBID: false)

        events += tracker.handle(track: words, state: .playing, position: 60, at: now + 160)
        events += tracker.tick(position: 100, at: now + 200)
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now + 100])
        for event in events {
            seen.note(event, now: now + 200)
            if case .scrobble(let play) = event, !seen.wasStoredWhileAway(play, queue: queue, now: now + 200) {
                try await queue.enqueue(play, source: .foreground, now: now + 200, resolvingMBID: false)
            }
        }
        XCTAssertEqual(stored(queue).count, 1)
    }

    // Another device played the song just before; this play is a new one.
    func testLivePlayOfASongAnotherDeviceJustPlayedIsStored() async throws {
        let queue = makeQueue()
        try await queue.enqueue(Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now - 300),
                                source: .poll, now: now - 60, resolvingMBID: false)
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        let events = tracker.handle(track: words, state: .playing, position: 0, at: now)
            + tracker.tick(position: 100, at: now + 100)
        events.forEach { seen.note($0, now: now + 100) }
        let play = try XCTUnwrap(scrobbles(events).first)
        XCTAssertFalse(seen.wasStoredWhileAway(play, queue: queue, now: now + 100))
    }

    // MARK: Reopening the app on the same play (bug 3)

    // Scrobbled at 2:05, the app left at 2:10, the song sat paused for 30
    // seconds, and the app came back a minute later at 2:40.
    func testReopenAfterLongPauseSameTrackNoSecondScrobble() {
        var tracker = PlaybackTracker()
        let song = PlayingTrack(id: "pid:1", artist: "Low", title: "Words", durationSec: 250)
        var events = tracker.handle(track: song, state: .playing, position: 0, at: now)
        for second in stride(from: 5, through: 130, by: 5) {
            events += tracker.tick(position: Double(second), at: now + Double(second))
        }
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now])
        _ = tracker.endCurrent(at: now + 130)

        var back = tracker.handle(track: song, state: .playing, position: 160, at: now + 190)
        XCTAssertEqual(nowPlaying(back).map(\.listenedAt), [now], "the same play, with its start time")
        XCTAssertTrue(tracker.hasScrobbled)
        for second in stride(from: 5, through: 90, by: 5) {
            back += tracker.tick(position: 160 + Double(second), at: now + 190 + Double(second))
        }
        back += tracker.handle(track: nil, state: .stopped, at: now + 280)
        XCTAssertTrue(scrobbles(back).isEmpty, "it counted before the app left")
        XCTAssertEqual(finished(back).map(\.listenedAt), [now])
    }

    // Left 30 seconds in and paused while away; reopened an hour later and
    // played on from there: one play, counted from its first start.
    func testReopenOnAPausedPlayThatHadNotCountedCountsItOnce() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: words, state: .playing, position: 0, at: now)
        _ = tracker.tick(position: 30, at: now + 30)
        _ = tracker.endCurrent(at: now + 30)

        var events = tracker.handle(track: words, state: .paused, position: 31, at: now + 3600)
        events += tracker.handle(track: words, state: .playing, position: 31, at: now + 3700)
        events += tracker.tick(position: 101, at: now + 3770)
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now])
    }

    // MARK: Repeat One on the Mac (bug 4)

    // A 199.6-second song Music reports as 200 seconds: with Repeat One its
    // "Playing" notice comes every 199.6 seconds, before the clock reaches
    // the reported length.
    func testRepeatOneWithRoundedUpLengthRestarts() {
        var tracker = PlaybackTracker()
        let song = PlayingTrack(id: "pid:1", artist: "Low", title: "Words", durationSec: 200)
        var events = tracker.handle(track: song, state: .playing, at: now)
        for loop in [0.0, 199.6] {
            for second in stride(from: 5.0, to: 199.6, by: 5) {
                events += tracker.tick(at: now + loop + second)
            }
            events += tracker.handle(track: song, state: .playing, at: now + loop + 199.6)
        }
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now, now + 199.6])
        XCTAssertEqual(finished(events).map(\.playedSec), [200, 200])
    }

    // Pausing a few seconds before the end and playing on isn't a repeat.
    func testResumingNearTheEndIsNotARepeat() {
        var tracker = PlaybackTracker()
        let song = PlayingTrack(id: "pid:1", artist: "Low", title: "Words", durationSec: 200)
        _ = tracker.handle(track: song, state: .playing, at: now)
        XCTAssertEqual(scrobbles(tracker.tick(at: now + 100)).count, 1)
        _ = tracker.handle(track: song, state: .paused, at: now + 195)
        let resumed = tracker.handle(track: song, state: .playing, at: now + 600)
        XCTAssertTrue(finished(resumed).isEmpty)
        XCTAssertTrue(nowPlaying(resumed).isEmpty)
    }

    // MARK: Checks for plays from other devices (bugs 5, 9)

    private let noListens = StubTransport.Response.json(#"{"payload":{"count":0,"listens":[]}}"#)

    private func listens(_ track: String, at time: Date) -> StubTransport.Response {
        .json(#"{"payload":{"count":1,"listens":[{"listened_at":\#(Int(time.timeIntervalSince1970)),"track_metadata":{"artist_name":"Low","track_name":"\#(track)"}}]}}"#)
    }

    // Without ListenBrainz's answer, plays another device already sent
    // can't be told apart: store nothing, and find them all again next time.
    func testListenBrainzReadFailureStoresNothing() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(.failure(URLError(.timedOut)), noListens))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        let failed = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(failed, .init(found: 1, stored: 0))
        XCTAssertTrue(stored(queue).isEmpty)

        let next = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 2000)
        XCTAssertEqual(next, .init(found: 1, stored: 1))
    }

    // Sunflower is playing on the iPhone: Recently Played lists it before
    // the iPhone has sent it to ListenBrainz. The next check finds it there.
    func testNewestNewPlayDeferredWhileItMayBePlaying() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(noListens, listens("Sunflower", at: now + 450)))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        let playing = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(playing, .init(found: 1, stored: 0))

        let next = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 1000)
        XCTAssertEqual(next, .init(found: 1, stored: 0))
        XCTAssertTrue(stored(queue).isEmpty)
    }

    // A device that sends nothing (a HomePod), or no ListenBrainz at all:
    // the newest play is stored once it can't be playing any more, with the
    // time estimated when it was first found.
    func testNewestUndatedPlayIsStoredOnceItCannotBePlaying() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)

        feed.tracks = ["Sunflower", "Old"]
        let first = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now + 600)
        let second = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now + 800)
        XCTAssertEqual([first.stored, second.stored], [0, 0], "found at 600, it may play until 800")

        let third = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now + 1000)
        XCTAssertEqual(third.stored, 1)
        XCTAssertEqual(stored(queue).map(\.listenedAt), [now + 400])
    }

    // A dated play waits until its length and 2 minutes have passed since
    // Apple's date; one below a newer play is stored at once.
    func testDatedPlayWaitsForItsLengthAndTwoMinutes() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        final class Dates: @unchecked Sendable { var plays: [RecentPlay] = [] }
        let dates = Dates()
        let poller = RecentPlaysPoller(pages: 1, defaults: defaults, fetchPage: { _ in feed.page() },
                                       fetchDated: { dates.plays })
        let sync = RecentPlaysSync(poller: poller, queue: queue, listenbrainz: ListenBrainzClient(transport: StubTransport()))
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)

        feed.tracks = ["Sunflower", "Words", "Old"]
        dates.plays = [RecentPlay(id: "Sunflower", artist: "Low", title: "Sunflower", album: nil, durationSec: 200,
                                  lastPlayedDate: now + 500)]
        let early = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now + 600)
        XCTAssertEqual(early, .init(found: 2, stored: 1))
        XCTAssertEqual(stored(queue).map(\.track), ["Words"])

        let late = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now + 821)
        XCTAssertEqual(late.stored, 1)
        XCTAssertEqual(stored(queue).map(\.listenedAt).first, now + 500)
    }

    // Plays seen live are kept for 6 hours, whether or not a check runs.
    func testSeenLivePlaysAreKeptForSixHours() {
        var seen = SeenLivePlays()
        seen.note(.nowPlaying(Scrobble(artist: "Low", track: "Words", listenedAt: now)), now: now)
        seen.note(.nowPlaying(Scrobble(artist: "Low", track: "Lullaby", listenedAt: now + 6 * 3600)), now: now + 6 * 3600 + 1)
        XCTAssertEqual(seen.plays.map(\.track), ["Lullaby"])
    }
}
