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

    /// Recently Played as the Apple Music API lists it: `seconds` each,
    /// artist "Low", the title as the ID. `dates` are the play dates
    /// MusicKit gives library songs; the rest are undated.
    private final class Feed: @unchecked Sendable {
        var tracks: [String]
        var dates: [String: Date] = [:]
        var seconds = 200
        init(_ tracks: [String]) { self.tracks = tracks }

        func dated() -> [RecentPlay] {
            dates.map { RecentPlay(id: $0.key, artist: "Low", title: $0.key, album: nil, durationSec: seconds, lastPlayedDate: $0.value) }
        }

        func page() -> Data {
            let items = tracks.map {
                #"{"id":"\#($0)","type":"songs","attributes":{"name":"\#($0)","artistName":"Low","durationInMillis":\#(seconds * 1000)}}"#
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
        let poller = RecentPlaysPoller(pages: 1, defaults: defaults, fetchPage: { _ in feed.page() },
                                       fetchDated: { feed.dated() })
        return RecentPlaysSync(poller: poller, queue: queue, listenbrainz: ListenBrainzClient(transport: listenbrainz),
                               rereadPause: .zero)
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

    /// What the iPhone app does with live events: notes them, and stores a
    /// scrobble unless a check stored it while the app was away.
    private func storeLive(_ events: [PlaybackTracker.Event], seen: inout SeenLivePlays, in queue: ScrobbleQueue,
                           at time: Date) async throws {
        for event in events {
            seen.note(event, now: time)
            if case .scrobble(let play) = event, !seen.wasStoredWhileAway(play, context: container.mainContext, now: time) {
                try await queue.enqueue(play, source: .foreground, now: time, resolvingMBID: false)
            }
        }
    }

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

    // Paused when the app left: it isn't playing on, and Recently Played
    // would store 30 seconds of it as a full play.
    func testEndCurrentOfAPausedPlayIsNotAbandoned() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: words, state: .playing, position: 0, at: now)
        _ = tracker.handle(track: words, state: .paused, position: 30, at: now + 30)
        XCTAssertTrue(tracker.endCurrent(at: now + 600).isEmpty)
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

    // A check runs while the song plays live (the app just came on screen),
    // then the app leaves before it counted. Later checks must still catch it.
    func testCheckWhileItPlaysLiveDoesNotHideAnAbandonedPlay() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)

        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        tracker.handle(track: words, state: .playing, position: 0, at: now + 100).forEach { seen.note($0, now: now + 100) }
        feed.tracks = ["Words", "Old"]
        let during = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays,
                                        playingHere: tracker.playInProgress, now: now + 110)
        XCTAssertEqual(during, .init(found: 1, stored: 0))

        (tracker.tick(position: 30, at: now + 130) + tracker.endCurrent(at: now + 130)).forEach { seen.note($0, now: now + 130) }
        XCTAssertTrue(seen.plays.isEmpty)
        feed.tracks = ["Lullaby", "Words", "Old"]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays, now: now + 600)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays, now: now + 1200)
        XCTAssertEqual(Set(stored(queue).map(\.track)), ["Words", "Lullaby"])
        XCTAssertEqual(stored(queue).first { $0.track == "Words" }?.listenedAt, now + 100, "its live start time")
    }

    // The same, but the play counts live: the held play is the stored one.
    func testPlayHeldDuringALivePlayIsDroppedOnceItCounts() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)

        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        tracker.handle(track: words, state: .playing, position: 0, at: now + 100).forEach { seen.note($0, now: now + 100) }
        feed.tracks = ["Words", "Old"]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays,
                               playingHere: tracker.playInProgress, now: now + 110)
        let play = try XCTUnwrap(scrobbles(tracker.tick(position: 100, at: now + 200)).first)
        try await queue.enqueue(play, source: .foreground, now: now + 200, resolvingMBID: false)

        let next = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: seen.plays,
                                      playingHere: tracker.playInProgress, now: now + 1000)
        XCTAssertEqual(next, .init(found: 1, stored: 0))
        XCTAssertEqual(stored(queue).count, 1)
    }

    // A check stored the play while the app was away; the app comes back
    // while it plays on, picks up the same play, and it counts.
    func testLiveReplayAfterPollDoesNotDouble() async throws {
        let queue = makeQueue()
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        tracker.handle(track: words, state: .playing, position: 0, at: now + 100).forEach { seen.note($0, now: now + 100) }
        (tracker.tick(position: 30, at: now + 130) + tracker.endCurrent(at: now + 130)).forEach { seen.note($0, now: now + 130) }
        try await queue.enqueue(Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now + 40),
                                source: .inferred, now: now + 150, resolvingMBID: false)

        let back = tracker.handle(track: words, state: .playing, position: 60, at: now + 160)
            + tracker.tick(position: 100, at: now + 200)
        back.forEach { seen.note($0, now: now + 200) }
        let play = try XCTUnwrap(scrobbles(back).first)
        XCTAssertEqual(play.listenedAt, now + 100)
        XCTAssertTrue(seen.wasStoredWhileAway(play, context: container.mainContext, now: now + 200))
    }

    // The app left 30 seconds into the song, the song was paused, and iOS
    // killed the app. A background check, a launch of its own, stored the
    // song. Then the app was opened and the song played on from there.
    func testPlayStoredAfterTheAppWasKilledIsNotDoubled() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: now)
        let store = PlaybackStateStore(defaults: defaults)

        // The app follows the song, then leaves; iOS kills it.
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        let started = tracker.handle(track: words, state: .playing, position: 0, at: now + 100)
        try await storeLive(started, seen: &seen, in: queue, at: now + 100)
        let left = now + 130
        var leaving = tracker.tick(position: 30, at: left)
        leaving += tracker.endCurrent(at: left)
        try await storeLive(leaving, seen: &seen, in: queue, at: left)
        store.save(seen)
        store.save(tracker, at: left)

        // A background launch checks Recently Played.
        let checked = now + 900
        let background = store.seenLivePlays(at: checked)
        feed.tracks = ["Words", "Old"]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: background.plays, now: checked)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, skipping: background.plays,
                               now: checked + 600)
        XCTAssertEqual(stored(queue).map(\.track), ["Words"])

        // The app opens on the song, paused where it was, and it plays on.
        let opened = now + 2000
        var reopened = store.seenLivePlays(at: opened)
        var resumed = PlaybackTracker()
        store.restore(into: &resumed, at: opened)
        var back = resumed.handle(track: words, state: .paused, position: 30, at: opened)
        back += resumed.handle(track: words, state: .playing, position: 30, at: opened + 5)
        try await storeLive(back, seen: &reopened, in: queue, at: opened + 5)
        let counted = resumed.tick(position: 100, at: opened + 75)
        XCTAssertEqual(scrobbles(counted).map(\.listenedAt), [now + 100], "the play picked up again")
        let play = try XCTUnwrap(scrobbles(counted).first)
        XCTAssertTrue(reopened.wasStoredWhileAway(play, context: container.mainContext, now: opened + 75))
        try await storeLive(counted, seen: &reopened, in: queue, at: opened + 75)
        XCTAssertEqual(stored(queue).count, 1, "one play, one record")
    }

    // What the app saw live is kept across a relaunch, and dropped 6 hours
    // after a play started, as when the app stays open.
    func testSeenLivePlaysKeptAcrossARelaunchForSixHours() async throws {
        let queue = makeQueue()
        let store = PlaybackStateStore(defaults: defaults)
        var seen = SeenLivePlays()
        let skipped = Scrobble(artist: "Low", track: "Words", album: "Songs", albumArtist: "Low",
                               durationSec: 200, listenedAt: now)
        seen.note(.nowPlaying(skipped), now: now)
        let lullaby = Scrobble(artist: "Low", track: "Lullaby", durationSec: 300, listenedAt: now + 300)
        seen.note(.nowPlaying(lullaby), now: now + 300)
        seen.note(.abandoned(lullaby), now: now + 330)
        store.save(seen)
        try await queue.enqueue(Scrobble(artist: "Low", track: "Lullaby", durationSec: 300, listenedAt: now + 400),
                                source: .inferred, now: now + 700, resolvingMBID: false)

        let soon = now + 800
        let relaunched = store.seenLivePlays(at: soon)
        XCTAssertEqual(relaunched.plays, [skipped])
        XCTAssertTrue(relaunched.wasStoredWhileAway(lullaby, context: container.mainContext, now: soon))

        let late = now + 300 + SeenLivePlays.period + 1
        let muchLater = store.seenLivePlays(at: late)
        XCTAssertTrue(muchLater.plays.isEmpty)
        XCTAssertFalse(muchLater.wasStoredWhileAway(lullaby, context: container.mainContext, now: late))
    }

    // The HomePod played the song 10 minutes earlier, and a check stored that
    // before the app left: the resumed live play is a play of its own.
    func testPlayStoredBeforeTheAppLeftDoesNotHideTheResumedPlay() async throws {
        let queue = makeQueue()
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        tracker.handle(track: words, state: .playing, position: 0, at: now + 100).forEach { seen.note($0, now: now + 100) }
        try await queue.enqueue(Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now - 500),
                                source: .poll, now: now + 120, resolvingMBID: false)
        (tracker.tick(position: 30, at: now + 130) + tracker.endCurrent(at: now + 130)).forEach { seen.note($0, now: now + 130) }

        let back = tracker.handle(track: words, state: .playing, position: 60, at: now + 160)
            + tracker.tick(position: 100, at: now + 200)
        back.forEach { seen.note($0, now: now + 200) }
        let play = try XCTUnwrap(scrobbles(back).first)
        XCTAssertFalse(seen.wasStoredWhileAway(play, context: container.mainContext, now: now + 200))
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
        XCTAssertFalse(seen.wasStoredWhileAway(play, context: container.mainContext, now: now + 100))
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

    // Repeat One: the song counted, the app left 150 seconds in, and came
    // back 170 seconds into the next loop. That loop is a play of its own.
    func testReturnIntoARepeatOneLoopIsANewPlay() {
        var tracker = PlaybackTracker()
        tracker.repeatMode = .one
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now)
        events += tracker.tick(position: 100, at: now + 100)
        events += tracker.tick(position: 150, at: now + 150)
        events += tracker.endCurrent(at: now + 152)

        events += tracker.handle(track: words, state: .playing, position: 170, at: now + 370)
        for second in stride(from: 375.0, through: 505, by: 5) {
            events += tracker.tick(position: (second - 200).truncatingRemainder(dividingBy: 200), at: now + second)
        }
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now, now + 200, now + 400])
    }

    // The iPhone's player can report its default repeat mode rather than the
    // Music app's setting; the app takes that as Repeat off. Leaving
    // mid-song, pausing in the background for longer than the song, playing
    // on and coming back while it plays is then the same play, counted once.
    // Only Repeat One makes a return a full loop later a new play.
    func testOnlyRepeatOneMakesALongAbsenceALaterLoop() {
        func scrobbled(_ mode: PlaybackTracker.RepeatMode) -> [Date] {
            var tracker = PlaybackTracker()
            tracker.repeatMode = mode
            var events = tracker.handle(track: words, state: .playing, position: 0, at: now)
            events += tracker.tick(position: 100, at: now + 100)
            events += tracker.tick(position: 150, at: now + 150)
            events += tracker.endCurrent(at: now + 152)

            // Paused at 160 for 5 minutes, then played on; back at 170.
            events += tracker.handle(track: words, state: .playing, position: 170, at: now + 470)
            for second in stride(from: 475.0, through: 495, by: 5) {
                events += tracker.tick(position: 170 + second - 470, at: now + second)
            }
            return scrobbles(events).map(\.listenedAt)
        }
        for mode in PlaybackTracker.RepeatMode.allCases where mode != .one {
            XCTAssertEqual(scrobbled(mode), [now], "\(mode): the same play")
        }
        XCTAssertEqual(scrobbled(.one), [now, now + 300], "Repeat One: a later loop, 170 seconds in")
    }

    /// Repeat off: "Words" is left at 152 seconds of its fifth play and seen
    /// again at 170, 470 seconds after it started, with the count and the
    /// last played date the library gives then. Returns the plays counted.
    private func playsAfterReturning(count: Int?, lastPlayed: Date?, relaunched: Bool = false) -> [Date] {
        var before = words
        before.playCount = 4
        before.lastPlayedDate = now - 86_400
        var tracker = PlaybackTracker()
        var events = tracker.handle(track: before, state: .playing, position: 0, at: now)
        events += tracker.tick(position: 100, at: now + 100)
        events += tracker.tick(position: 150, at: now + 150)
        if relaunched {
            let store = PlaybackStateStore(defaults: MemoryDefaults())
            store.save(tracker, at: now + 152)
            tracker = PlaybackTracker()
            store.restore(into: &tracker, at: now + 469)
        } else {
            events += tracker.endCurrent(at: now + 152)
        }

        var after = words
        after.playCount = count
        after.lastPlayedDate = lastPlayed
        events += tracker.handle(track: after, state: .playing, position: 170, at: now + 470)
        for second in stride(from: 475.0, through: 495, by: 5) {
            events += tracker.tick(position: 170 + second - 470, at: now + second)
        }
        return scrobbles(events).map(\.listenedAt)
    }

    // The library counted a play after the app left, so the play it left has
    // finished: the song at 170 is a replay, past where the first was left.
    func testReplayPastWhereThePlayWasLeftCountsWhenTheFirstFinished() {
        XCTAssertEqual(playsAfterReturning(count: 5, lastPlayed: now + 200), [now, now + 300])
    }

    func testReplayAfterARelaunchCountsWhenTheFirstFinished() {
        XCTAssertEqual(playsAfterReturning(count: 5, lastPlayed: now + 200, relaunched: true), [now, now + 300])
    }

    // One of the two alone doesn't show that the play finished. The count
    // can still be catching up with the play before it, and a date that
    // moves without the count isn't a full play.
    func testReturnToTheSamePlayStaysOnePlay() {
        for relaunched in [false, true] {
            func plays(_ count: Int?, _ lastPlayed: Date?) -> [Date] {
                playsAfterReturning(count: count, lastPlayed: lastPlayed, relaunched: relaunched)
            }
            XCTAssertEqual(plays(4, now - 86_400), [now], "nothing changed")
            XCTAssertEqual(plays(5, now - 1), [now], "the count of the play before arrived late")
            XCTAssertEqual(plays(4, now + 200), [now], "only the date moved")
            XCTAssertEqual(plays(5, nil), [now], "no date")
            XCTAssertEqual(plays(nil, nil), [now], "the player gives neither")
        }
    }

    // A play saved by an earlier version has no count or date.
    func testPlaySavedByAnEarlierVersionIsRestored() throws {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: words, state: .playing, position: 0, at: now)
        _ = tracker.tick(position: 120, at: now + 120)
        let saved = try JSONEncoder().encode(XCTUnwrap(tracker.snapshot(at: now + 120)))
        let text = String(decoding: saved, as: UTF8.self)
        XCTAssertFalse(text.contains("playCount") || text.contains("lastPlayedDate"), "as an earlier version saved it")

        var restored = PlaybackTracker()
        restored.restore(try JSONDecoder().decode(PlaybackTracker.Snapshot.self, from: saved), at: now + 121)
        var song = words
        song.playCount = 5
        song.lastPlayedDate = now + 200
        _ = restored.handle(track: song, state: .playing, position: 125, at: now + 125)
        XCTAssertTrue(restored.hasScrobbled, "still the same play")
    }

    // A play that counted, scrubbed back to 100 and then to the start just
    // before the clock reached its length: once the clock gets there, the
    // play restarts, once. It used to restart again at every tick until the
    // playhead passed 30 seconds, each time announcing it anew.
    func testScrubbedBackToTheStartLateRestartsOnce() {
        var tracker = PlaybackTracker()
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now)
        for second in stride(from: 5.0, through: 160, by: 5) {
            events += tracker.tick(position: second, at: now + second)
        }
        for second in stride(from: 165.0, through: 190, by: 5) {
            events += tracker.tick(position: second - 60, at: now + second)
        }
        events += tracker.tick(position: 2, at: now + 195)
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now])
        XCTAssertEqual(nowPlaying(events).count, 1)

        var later: [PlaybackTracker.Event] = []
        for second in stride(from: 200.0, through: 290, by: 5) {
            later += tracker.tick(position: second - 193, at: now + second)
        }
        XCTAssertEqual(finished(later).map(\.listenedAt), [now], "the first play ends once")
        XCTAssertEqual(nowPlaying(later).map(\.listenedAt), [now + 193], "the restart is announced once")
        XCTAssertTrue(scrobbles(later).isEmpty, "the new play hasn't counted yet")
    }

    // Repeat One, but back 10 seconds later: too soon for another loop.
    func testRepeatOneShortAbsenceIsTheSamePlay() {
        var tracker = PlaybackTracker()
        tracker.repeatMode = .one
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now)
        events += tracker.tick(position: 100, at: now + 100)
        events += tracker.tick(position: 150, at: now + 150)
        events += tracker.endCurrent(at: now + 152)

        events += tracker.handle(track: words, state: .playing, position: 155, at: now + 162)
        events += tracker.tick(position: 190, at: now + 197)
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now])
    }

    // Repeat One, back in the last seconds of the same loop: still the play
    // that counted. The next loop starts when the playhead goes back to 0.
    func testRepeatOneReturnNearTheEndOfTheSameLoopIsTheSamePlay() {
        var tracker = PlaybackTracker()
        tracker.repeatMode = .one
        var events = tracker.handle(track: words, state: .playing, position: 0, at: now)
        events += tracker.tick(position: 100, at: now + 100)
        events += tracker.tick(position: 150, at: now + 150)
        events += tracker.endCurrent(at: now + 152)

        events += tracker.handle(track: words, state: .playing, position: 195, at: now + 197)
        for second in stride(from: 202.0, through: 302, by: 5) {
            events += tracker.tick(position: second - 200, at: now + second)
        }
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [now, now + 200])
    }

    // Repeat One: left while playing 50 seconds in, then paused in the
    // background at 60, and a check stored it. Back long after, still
    // paused: the same play, so resuming it doesn't store it again.
    func testRepeatOnePausedWhileAwayIsStoredOnce() async throws {
        let queue = makeQueue()
        var seen = SeenLivePlays()
        var tracker = PlaybackTracker()
        tracker.repeatMode = .one
        try await storeLive(tracker.handle(track: words, state: .playing, position: 0, at: now), seen: &seen, in: queue, at: now)
        try await storeLive(tracker.tick(position: 50, at: now + 50) + tracker.endCurrent(at: now + 50),
                            seen: &seen, in: queue, at: now + 50)
        try await queue.enqueue(Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now + 40),
                                source: .inferred, now: now + 250, resolvingMBID: false)

        try await storeLive(tracker.handle(track: words, state: .paused, position: 60, at: now + 300),
                            seen: &seen, in: queue, at: now + 300)
        try await storeLive(tracker.handle(track: words, state: .playing, position: 60, at: now + 310),
                            seen: &seen, in: queue, at: now + 310)
        for second in stride(from: 315.0, through: 420, by: 5) {
            try await storeLive(tracker.tick(position: second - 250, at: now + second), seen: &seen, in: queue, at: now + second)
        }
        XCTAssertEqual(stored(queue).count, 1)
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
    // Words plays here (Apple dated it); Sunflower ended long before, on the
    // phone, which sent it to ListenBrainz.
    func testListenBrainzReadFailureStoresNothing() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(.failure(URLError(.timedOut)),
                                                                     listens("Sunflower", at: now + 100)))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Words", "Sunflower", "Old"]
        feed.dates = ["Words": now + 300]
        let here = [Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now + 300)]
        let failed = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, skipping: here, now: now + 600)
        XCTAssertEqual(failed, .init(found: 2, stored: 0, listenbrainzFailed: true))
        XCTAssertTrue(stored(queue).isEmpty)

        let next = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, skipping: here, now: now + 700)
        XCTAssertEqual(next, .init(found: 2, stored: 0), "found again, and ListenBrainz has it")
        XCTAssertTrue(stored(queue).isEmpty)
    }

    // MARK: ListenBrainz down for a long time

    private var readFailure: StubTransport.Response { .failure(URLError(.cannotConnectToHost)) }

    /// Five hours after the first failed read, which these tests make at `now + 600`.
    /// Typed once here: a long chain of number literals added to a date is
    /// slow for the Swift 6.1 compiler CI uses.
    private let fiveHoursAfterFirstFailure: TimeInterval = 600 + 5 * 3600

    // A short outage: the plays wait for ListenBrainz, as above, until just
    // before 5 hours after the first failed read.
    func testListenBrainzOutageUnderFiveHoursWaits() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure, readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Words", "Old"]
        let first = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(first, .init(found: 2, stored: 0, listenbrainzFailed: true))
        XCTAssertEqual(sync.listenbrainzFailingSince, now + 600)

        let later = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + fiveHoursAfterFirstFailure - 1)
        XCTAssertEqual(later, .init(found: 2, stored: 0, listenbrainzFailed: true))
        XCTAssertTrue(stored(queue).isEmpty)
        XCTAssertEqual(sync.listenbrainzFailingSince, now + 600, "kept from the first failed read")
    }

    // 5 hours after reads started failing, plays are stored as if the check
    // were off: only plays seen here (live or deleted) and the one playing
    // here are skipped. Another device's play may then count twice.
    func testListenBrainzOutageOfFiveHoursStoresWithoutTheCheck() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure, readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)

        let later = now + fiveHoursAfterFirstFailure
        feed.tracks = ["Playing", "Seen", "Caught", "Sunflower", "Old"]
        try await queue.enqueue(Scrobble(artist: "Low", track: "Caught", durationSec: 200, listenedAt: later - 500),
                                source: .foreground, now: later - 300, resolvingMBID: false)
        let seen = Scrobble(artist: "Low", track: "Seen", durationSec: 200, listenedAt: later - 260)
        let playing = Scrobble(artist: "Low", track: "Playing", durationSec: 200, listenedAt: later - 30)
        let outcome = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, skipping: [seen],
                                         playingHere: playing, now: later)

        XCTAssertEqual(outcome, .init(found: 4, stored: 1, listenbrainzFailed: true))
        XCTAssertEqual(Set(stored(queue).map(\.track)), ["Caught", "Sunflower"])
    }

    // The outage time came from a read hours ago, and the app read nothing
    // since. A short failure then stored plays without the check at once,
    // and another device's play counted twice. ListenBrainz is read once
    // more first.
    func testShortFailureHoursAfterTheOutageStartedReadsAgain() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let listenbrainz = StubTransport(readFailure, readFailure, listens("Sunflower", at: now + 450))
        let sync = makeSync(feed, queue, listenbrainz: listenbrainz)
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)

        let later = now + fiveHoursAfterFirstFailure + 3600
        let outcome = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: later)
        XCTAssertEqual(listenbrainz.requests.count, 3, "read once more")
        XCTAssertEqual(outcome, .init(found: 1, stored: 0), "the phone sent Sunflower")
        XCTAssertTrue(stored(queue).isEmpty)
        XCTAssertNil(sync.listenbrainzFailingSince)
    }

    // The wait must end before the seen-here memory (`SeenLivePlays.period`)
    // forgets what the outage's first check found. Here this device saw
    // Skipped live and left it before it counted, just before reads started
    // failing. When the wait runs out, Skipped is still remembered, so it
    // isn't stored: this device already followed it.
    func testListenBrainzWaitEndsWhileASkippedTrackIsStillRemembered() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure, readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        var seen = SeenLivePlays()
        let skipped = Scrobble(artist: "Low", track: "Skipped", durationSec: 200, listenedAt: now + 300)
        seen.note(.nowPlaying(skipped), now: now + 300)

        feed.tracks = ["Skipped", "Sunflower", "Old"]
        let first = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, skipping: seen.plays, now: now + 600)
        XCTAssertEqual(first, .init(found: 2, stored: 0, listenbrainzFailed: true))

        let later = now + 600 + RecentPlaysSync.listenbrainzWaitLimit
        seen.trim(now: later)
        let outcome = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, skipping: seen.plays, now: later)

        XCTAssertEqual(outcome, .init(found: 2, stored: 1, listenbrainzFailed: true))
        XCTAssertEqual(stored(queue).map(\.track), ["Sunflower"], "the skipped track isn't stored")
    }

    // With 75% of the compared window new (here 23 of 30 tracks), older
    // plays could soon be pushed out of it and lost: they're stored at once.
    func testListenBrainzOutageWithTheWindowFillingStoresAtOnce() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure, readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        let new = (1...23).map { "Track \($0)" }
        feed.tracks = Array(new.suffix(22)) + ["Old"]
        let few = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(few, .init(found: 22, stored: 0, listenbrainzFailed: true), "under 75% of 30: waits")

        feed.tracks = new + ["Old"]
        let many = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 700)
        XCTAssertEqual(many, .init(found: 23, stored: 23, listenbrainzFailed: true))
    }

    // A read that works ends the outage (it clears the saved failing-since
    // time): the next failure starts a new 5 hours, so it's held at once
    // however long ago the first one was.
    func testOutageStartResetsAfterASuccessfulRead() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure, noListens, readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(sync.listenbrainzFailingSince, now + 600)

        let worked = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 3600)
        XCTAssertEqual(worked, .init(found: 1, stored: 1))
        XCTAssertNil(sync.listenbrainzFailingSince)

        feed.tracks = ["Words", "Sunflower", "Old"]
        let failed = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + fiveHoursAfterFirstFailure)
        XCTAssertEqual(failed, .init(found: 1, stored: 0, listenbrainzFailed: true), "a new outage waits again")
        XCTAssertEqual(sync.listenbrainzFailingSince, now + fiveHoursAfterFirstFailure)
    }

    // The time reads started failing is kept with the check's state, so an
    // app relaunched in the background still knows how long it has been.
    func testListenBrainzOutageIsRememberedAcrossLaunches() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)
        feed.tracks = ["Sunflower", "Old"]
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)

        let relaunched = makeSync(feed, makeQueue(), listenbrainz: StubTransport(readFailure))
        XCTAssertEqual(relaunched.listenbrainzFailingSince, now + 600)
        let outcome = try await relaunched.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + fiveHoursAfterFirstFailure)
        XCTAssertEqual(outcome, .init(found: 1, stored: 1, listenbrainzFailed: true))
    }

    // A 45-second song played twice in a row, both starts in one minute,
    // with a check between them: each check finds a play with its own date.
    func testTwoPlaysOfAShortSongInOneMinuteAreBothStored() async throws {
        let minute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.up) * 60)
        let feed = Feed(["Short", "Old"])
        feed.seconds = 45
        feed.dates = ["Short": minute - 86_400]
        let queue = makeQueue()
        let sync = makeSync(feed, queue)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: minute)

        feed.dates = ["Short": minute + 5]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: minute + 52)
        feed.dates = ["Short": minute + 50]
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: minute + 100)
        _ = try await sync.run(listenbrainzUser: nil, checkListenBrainz: false, now: minute + 700)

        XCTAssertEqual(stored(queue).map(\.listenedAt).sorted(), [minute + 5, minute + 50])
    }

    // Without a ListenBrainz check there's no outage to remember.
    func testTurningTheCheckOffForgetsTheOutage() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(readFailure))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)
        feed.tracks = ["Sunflower", "Old"]
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertNotNil(sync.listenbrainzFailingSince)

        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: false, now: now + 700)
        XCTAssertNil(sync.listenbrainzFailingSince)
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

    // Sunflower ended on the phone as Lullaby started there; the phone sends
    // it to ListenBrainz at its end, a moment after Recently Played lists it.
    func testPlayJustBeforeTheNewestWaitsForItsSender() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(noListens, listens("Sunflower", at: now + 380)))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Lullaby", "Sunflower", "Old"]
        feed.dates = ["Lullaby": now + 580]
        let first = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        XCTAssertEqual(first, .init(found: 2, stored: 0))

        let next = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 710)
        XCTAssertEqual(next, .init(found: 2, stored: 0), "Sunflower is in ListenBrainz now; Lullaby may still play")
        XCTAssertTrue(stored(queue).isEmpty)
    }

    // Without a ListenBrainz check (none connected, or the setting off)
    // there is nothing to wait for: every new play is stored at once.
    func testWithoutAListenBrainzCheckNothingWaits() async throws {
        for (user, check) in [(nil, true), ("me", false)] as [(String?, Bool)] {
            container = try ModelContainerFactory.inMemory()
            defaults = MemoryDefaults()
            let feed = Feed(["Old"])
            let queue = makeQueue()
            let sync = makeSync(feed, queue)
            _ = try await sync.run(listenbrainzUser: user, checkListenBrainz: check, now: now)

            feed.tracks = ["Lullaby", "Sunflower", "Old"]
            feed.dates = ["Lullaby": now + 580]
            let outcome = try await sync.run(listenbrainzUser: user, checkListenBrainz: check, now: now + 600)
            XCTAssertEqual(outcome, .init(found: 2, stored: 2), "user \(user ?? "none"), check \(check)")
        }
    }

    // A device that sends nothing (a HomePod): the newest play is stored
    // once it can't be playing any more, with the time estimated when it
    // was first found.
    func testNewestUndatedPlayIsStoredOnceItCannotBePlaying() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(noListens, noListens, noListens))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Old"]
        let first = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 600)
        let second = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 800)
        XCTAssertEqual([first.stored, second.stored], [0, 0], "found at 600, it may play until 800")

        let third = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 1000)
        XCTAssertEqual(third.stored, 1)
        XCTAssertEqual(stored(queue).map(\.listenedAt), [now + 400])
    }

    // A dated play waits until its length and 2 minutes have passed since
    // Apple's date; the undated one below it only until 2 minutes after that
    // date (it ended when the newer one started).
    func testDatedPlayWaitsForItsLengthAndTwoMinutes() async throws {
        let feed = Feed(["Old"])
        let queue = makeQueue()
        let sync = makeSync(feed, queue, listenbrainz: StubTransport(noListens, noListens))
        _ = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now)

        feed.tracks = ["Sunflower", "Words", "Old"]
        feed.dates = ["Sunflower": now + 500]
        let early = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 650)
        XCTAssertEqual(early, .init(found: 2, stored: 1))
        XCTAssertEqual(stored(queue).map(\.track), ["Words"])

        let late = try await sync.run(listenbrainzUser: "me", checkListenBrainz: true, now: now + 821)
        XCTAssertEqual(late.stored, 1)
        XCTAssertEqual(stored(queue).map(\.listenedAt).first, now + 500)
    }

    // Plays seen live are kept for 6 hours, whether or not a check runs.
    func testSeenLivePlaysAreKeptForSixHours() {
        var seen = SeenLivePlays()
        seen.note(.nowPlaying(Scrobble(artist: "Low", track: "Words", listenedAt: now)), now: now)
        let sixHours: TimeInterval = 6 * 3600
        seen.note(.nowPlaying(Scrobble(artist: "Low", track: "Lullaby", listenedAt: now + sixHours)), now: now + sixHours + 1)
        XCTAssertEqual(seen.plays.map(\.track), ["Lullaby"])
    }

    // The iPhone saved the list on each of a track's events, three times a
    // track, though only a play starting or being left changes it.
    func testSeenLivePlaysSayWhenTheyChange() {
        var seen = SeenLivePlays()
        let words = Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now)
        XCTAssertTrue(seen.note(.nowPlaying(words), now: now))
        XCTAssertFalse(seen.note(.scrobble(words), now: now + 120))
        XCTAssertFalse(seen.note(.finished(words), now: now + 200))
        XCTAssertTrue(seen.note(.abandoned(words), now: now + 200))

        let sixHours: TimeInterval = 6 * 3600
        XCTAssertFalse(seen.trim(now: now + 60))
        XCTAssertTrue(seen.note(.finished(words), now: now + sixHours + 1), "the left play aged out")
        XCTAssertFalse(seen.trim(now: now + sixHours + 2))
    }

    // MARK: The line under "other devices" when a check fails

    func testOtherDevicesErrorLines() {
        let saveError = RecentPlaysSync.SaveError(underlying: URLError(.cannotWriteToFile))
        XCTAssertEqual(OtherDevicesErrorLine.text(for: saveError, retry: .mac),
                       "Couldn't save plays from other devices. Trying again in 3 minutes.")
        XCTAssertNil(OtherDevicesErrorLine.text(for: RecentPlaysPoller.CheckError.emptyList, retry: .mac),
                     "an empty Recently Played is no error")
        XCTAssertNil(OtherDevicesErrorLine.text(for: CancellationError(), retry: .mac))
        XCTAssertEqual(OtherDevicesErrorLine.text(for: URLError(.notConnectedToInternet), retry: .mac),
                       "Couldn't reach Apple Music. Trying again in 3 minutes.")
        XCTAssertEqual(OtherDevicesErrorLine.text(for: URLError(.timedOut), retry: .iPhone),
                       "Couldn't reach Apple Music. Trying again later.")
        // On iPhone the check is the app's own capture while it's away, for
        // everyone: the plays it couldn't save are mostly this iPhone's.
        XCTAssertEqual(OtherDevicesErrorLine.text(for: saveError, retry: .iPhone),
                       "Couldn't save some plays. Trying again later.")
        // A background run iOS stopped can end its request this way.
        XCTAssertNil(OtherDevicesErrorLine.text(for: URLError(.cancelled), retry: .iPhone))
        XCTAssertNil(OtherDevicesErrorLine.text(for: URLError(.cancelled), retry: .mac))
    }
}
