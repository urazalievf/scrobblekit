import XCTest
@testable import ScrobbleCore

final class PlaybackTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func track(_ id: String = "A", duration: Int? = 200, podcast: Bool = false) -> PlayingTrack {
        PlayingTrack(id: id, artist: "Artist \(id)", title: "Title \(id)", album: "Album",
                     durationSec: duration, isPodcast: podcast)
    }

    private func scrobbles(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .scrobble(let s) = $0 { s } else { nil } }
    }

    private func nowPlaying(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .nowPlaying(let s) = $0 { s } else { nil } }
    }

    func testStartingPlaybackAnnouncesNowPlaying() {
        var tracker = PlaybackTracker()
        let events = tracker.handle(track: track(), state: .playing, at: t0)
        XCTAssertEqual(nowPlaying(events).map(\.track), ["Title A"])
        XCTAssertTrue(scrobbles(events).isEmpty)
    }

    func testScrobblesOnceAtHalfwayWithStartTimeAsListenedAt() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 99)).isEmpty)

        let events = tracker.tick(at: t0 + 100)
        XCTAssertEqual(scrobbles(events).map(\.listenedAt), [t0])
        XCTAssertEqual(scrobbles(events).first?.durationSec, 200)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 150)).isEmpty, "only once")
    }

    func testFourMinutesIsEnoughForLongTracks() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 600), state: .playing, at: t0)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 239)).isEmpty)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 240)).count, 1)
    }

    func testTracksOfThirtySecondsOrLessAreNeverScrobbled() {
        for duration in [12, 30] {
            var tracker = PlaybackTracker()
            _ = tracker.handle(track: track(duration: duration), state: .playing, at: t0)
            XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 600)).isEmpty, "\(duration)s track")
        }
    }

    func testUnknownDurationNeedsFourMinutes() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: nil), state: .playing, at: t0)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 239)).isEmpty)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 240)).count, 1)
    }

    func testTracksLongerThanThirtyMinutesAreAllowed() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 45 * 60), state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 240)).count, 1)
    }

    func testPausedTimeDoesNotCount() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        _ = tracker.handle(track: track(duration: 200), state: .paused, at: t0 + 50)
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0 + 500)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 549)).isEmpty)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 550)).map(\.listenedAt), [t0])
    }

    func testTrackChangeScrobblesPreviousTrackIfEligible() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track("A", duration: 200), state: .playing, at: t0)
        let events = tracker.handle(track: track("B"), state: .playing, at: t0 + 150)
        XCTAssertEqual(scrobbles(events).map(\.track), ["Title A"])
        XCTAssertEqual(nowPlaying(events).map(\.track), ["Title B"])
    }

    func testSkippedTrackIsNotScrobbled() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track("A", duration: 200), state: .playing, at: t0)
        let events = tracker.handle(track: track("B"), state: .playing, at: t0 + 20)
        XCTAssertTrue(scrobbles(events).isEmpty)
    }

    func testPodcastsAreSkipped() {
        var tracker = PlaybackTracker()
        let start = tracker.handle(track: track(podcast: true), state: .playing, at: t0)
        XCTAssertTrue(start.isEmpty)
        XCTAssertTrue(tracker.tick(at: t0 + 3600).isEmpty)
    }

    // Edge case: scrubbing to the end still sends; Last.fm filters server side.
    func testScrubbingToTheEndCountsReportedPosition() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 190, at: t0 + 10)).count, 1)
    }

    // Edge case: Apple Music Radio tracks have no store ID; artist + title identify them.
    func testRadioTracksWithoutStoreIDUseArtistAndTitle() {
        XCTAssertEqual(PlayingTrack.fallbackID(artist: "Artist", title: "Song"), "artist|song")
        var tracker = PlaybackTracker()
        let radio = PlayingTrack(id: PlayingTrack.fallbackID(artist: "Artist", title: "Song"),
                                 artist: "Artist", title: "Song", durationSec: 200)
        _ = tracker.handle(track: radio, state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 100)).count, 1)
    }

    func testStopEndsTheListenAndReplayStartsANewOne() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        let stopped = tracker.handle(track: track(duration: 200), state: .stopped, at: t0 + 120)
        XCTAssertEqual(scrobbles(stopped).count, 1)
        XCTAssertNil(tracker.currentTrack)

        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0 + 300)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 400)).map(\.listenedAt), [t0 + 300])
    }

    func testTrackStartedPausedAnnouncesWhenPlaybackBegins() {
        var tracker = PlaybackTracker()
        XCTAssertTrue(tracker.handle(track: track(), state: .paused, at: t0).isEmpty)
        let events = tracker.handle(track: track(), state: .playing, at: t0 + 5)
        XCTAssertEqual(nowPlaying(events).count, 1)
    }

    func testTrackerStateSurvivesRelaunch() {
        let defaults = MemoryDefaults()
        let store = PlaybackStateStore(defaults: defaults)
        var first = PlaybackTracker()
        var total = scrobbles(first.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)).count
        total += scrobbles(first.tick(position: 120, at: t0 + 120)).count
        XCTAssertEqual(total, 1)
        // The app leaves, then iOS kills it.
        _ = first.endCurrent(at: t0 + 125)
        store.save(first, at: t0 + 125)

        var second = PlaybackTracker()
        store.restore(into: &second, at: t0 + 126)
        // Paused for 10 minutes, then resumed where it was.
        total += scrobbles(second.handle(track: track(duration: 200), state: .paused, position: 125, at: t0 + 130)).count
        total += scrobbles(second.handle(track: track(duration: 200), state: .playing, position: 125, at: t0 + 730)).count
        total += scrobbles(second.tick(at: t0 + 840)).count
        XCTAssertEqual(total, 1)
    }

    func testRestoredPlayKeepsProgressTowardScrobbling() {
        let store = PlaybackStateStore(defaults: MemoryDefaults())
        var first = PlaybackTracker()
        _ = first.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        _ = first.endCurrent(at: t0 + 60)
        store.save(first, at: t0 + 60)

        var second = PlaybackTracker()
        store.restore(into: &second, at: t0 + 61)
        _ = second.handle(track: track(duration: 200), state: .playing, position: 60, at: t0 + 62)
        XCTAssertTrue(scrobbles(second.tick(position: 99, at: t0 + 100)).isEmpty)
        XCTAssertEqual(scrobbles(second.tick(position: 100, at: t0 + 102)).map(\.listenedAt), [t0])
    }

    func testSnapshotOlderThanSixHoursIsDropped() {
        let store = PlaybackStateStore(defaults: MemoryDefaults())
        var first = PlaybackTracker()
        _ = first.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        _ = first.tick(position: 120, at: t0 + 120)
        _ = first.endCurrent(at: t0 + 125)
        store.save(first, at: t0 + 125)

        var second = PlaybackTracker()
        store.restore(into: &second, at: t0 + 125 + SeenLivePlays.period + 1)
        let later = t0 + 125 + SeenLivePlays.period + 2
        _ = second.handle(track: track(duration: 200), state: .playing, position: 125, at: later)
        XCTAssertEqual(scrobbles(second.tick(position: 225, at: later + 100)).count, 1, "a new play")
    }

    func testThirtySecondBoundary() {
        // Rounded, a 30.2 s track is 30 s; Last.fm counts anything over 30.
        let cases: [(exact: TimeInterval, counts: Bool)] = [(30.0, false), (30.2, true), (31, true)]
        for (exact, counts) in cases {
            var tracker = PlaybackTracker()
            let rounded = PlayingTrack(id: "A", artist: "Artist", title: "Title",
                                       durationSec: Int(exact.rounded()), exactDuration: exact)
            _ = tracker.handle(track: rounded, state: .playing, position: 0, at: t0)
            XCTAssertEqual(scrobbles(tracker.tick(position: 20, at: t0 + 20)).count, counts ? 1 : 0, "\(exact)s track")
        }
    }
}
