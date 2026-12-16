import XCTest
@testable import ScrobbleCore

/// The live tracker doesn't scrobble what it never saw play, and doesn't
/// scrobble one play twice.
final class PlaybackDuplicateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func track(_ id: String = "A", title: String? = nil, duration: Int? = 240) -> PlayingTrack {
        PlayingTrack(id: id, artist: "Artist", title: title ?? "Title \(id)", durationSec: duration)
    }

    private func scrobbles(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .scrobble(let s) = $0 { s } else { nil } }
    }

    private func finished(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .finished(let s) = $0 { s } else { nil } }
    }

    private func nowPlaying(_ events: [PlaybackTracker.Event]) -> [Scrobble] {
        events.compactMap { if case .nowPlaying(let s) = $0 { s } else { nil } }
    }

    // MARK: Paused tracks

    // The Mac app launched while Music sat paused at 3:00 of a 4:00 song.
    func testLaunchingWhileMusicIsPausedPastHalfwayIsNotAPlay() {
        var tracker = PlaybackTracker()
        let launch = tracker.handle(track: track(), state: .paused, at: t0 - 180)
            + tracker.tick(position: 180, at: t0)
        XCTAssertTrue(launch.isEmpty)
        XCTAssertTrue(tracker.handle(track: track(), state: .paused, at: t0 + 60).isEmpty)
    }

    // The iPhone app reopened while Music sat paused past halfway.
    func testReportsOfAPausedTrackAreNotAPlay() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .paused, position: 150, at: t0)
        let again = tracker.handle(track: track(), state: .paused, position: 150, at: t0 + 1)
            + tracker.tick(position: 150, at: t0 + 5)
        XCTAssertTrue(scrobbles(again).isEmpty)
    }

    // What was played before the track was seen paused may have counted
    // already; only what plays after the resume counts.
    func testTrackFirstSeenPausedCountsOnlyWhatPlaysAfterTheResume() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .paused, position: 180, at: t0)
        var events = tracker.handle(track: track(), state: .playing, position: 180, at: t0 + 10)
        for second in stride(from: 5, through: 59, by: 5) {
            events += tracker.tick(position: 180 + Double(second), at: t0 + 10 + Double(second))
        }
        events += tracker.handle(track: track("B"), state: .playing, position: 0, at: t0 + 70)
        XCTAssertTrue(scrobbles(events).isEmpty, "60 seconds of a 240-second track isn't a play")
    }

    func testMacLaunchedPausedThenResumedCountsFromTheResume() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .paused, at: t0 - 180)
        _ = tracker.tick(position: 180, at: t0)
        _ = tracker.handle(track: track(), state: .playing, at: t0 + 60)
        XCTAssertTrue(scrobbles(tracker.tick(at: t0 + 179)).isEmpty)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 180)).map(\.listenedAt), [t0 + 60 - 180])
    }

    func testScrubbingWhilePausedIsNotAPlayUntilPlaybackResumes() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(), state: .playing, position: 0, at: t0)
        _ = tracker.handle(track: track(), state: .paused, position: 10, at: t0 + 10)
        XCTAssertTrue(scrobbles(tracker.handle(track: track(), state: .paused, position: 230, at: t0 + 20)).isEmpty)
        XCTAssertEqual(scrobbles(tracker.handle(track: track(), state: .playing, position: 230, at: t0 + 30)).count, 1)
    }

    // MARK: Scrubbing back

    // A 200-second track scrobbles at 100 s; at 150 s the user drags back to 50 s.
    func testScrubbingBackMidTrackDoesNotScrobbleAgain() {
        var tracker = PlaybackTracker()
        let song = track(duration: 200)
        var events = tracker.handle(track: song, state: .playing, position: 0, at: t0)
        for second in stride(from: 5, through: 150, by: 5) {
            events += tracker.tick(position: Double(second), at: t0 + Double(second))
        }
        for second in stride(from: 155, through: 300, by: 5) {
            events += tracker.tick(position: Double(second - 105), at: t0 + Double(second))
        }
        events += tracker.handle(track: track("B"), state: .playing, position: 0, at: t0 + 305)
        XCTAssertEqual(scrobbles(events).map(\.track), ["Title A"])
        XCTAssertEqual(finished(events).count, 1)
    }

    func testScrubbingBackFromNearTheEndToTheMiddleIsNotARepeat() {
        var tracker = PlaybackTracker()
        let song = track(duration: 200)
        _ = tracker.handle(track: song, state: .playing, position: 0, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 195, at: t0 + 195)).count, 1)
        let back = tracker.tick(position: 100, at: t0 + 200) + tracker.tick(position: 150, at: t0 + 250)
        XCTAssertTrue(back.isEmpty)
    }

    // Repeat One on iOS when the last report before the loop came 20
    // seconds before the end: the clock says it played through.
    func testALoopIsSeenEvenIfTheLastReportCameEarly() {
        var tracker = PlaybackTracker()
        let song = track(duration: 200)
        _ = tracker.handle(track: song, state: .playing, position: 0, at: t0)
        for second in stride(from: 10, through: 180, by: 10) {
            _ = tracker.tick(position: Double(second), at: t0 + Double(second))
        }
        let looped = tracker.tick(position: 5, at: t0 + 205)
        XCTAssertEqual(finished(looped).count, 1)
        XCTAssertEqual(scrobbles(tracker.tick(position: 100, at: t0 + 300)).map(\.listenedAt), [t0 + 200])
    }

    // Dragging back to the start before the track could have ended is the
    // same play.
    func testScrubbingBackToTheStartMidTrackIsNotARepeat() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 150, at: t0 + 150)).count, 1)
        XCTAssertTrue(tracker.tick(position: 5, at: t0 + 155).isEmpty)
    }

    // On the Mac nothing reports the playhead: the tick alone can't tell a
    // repeat from scrubbing back.
    func testWallClockPassingTheLengthIsNotARepeatWithoutANotice() {
        var tracker = PlaybackTracker()
        let song = track(duration: 200)
        _ = tracker.handle(track: song, state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 100)).count, 1)
        _ = tracker.handle(track: song, state: .paused, at: t0 + 150)
        _ = tracker.handle(track: song, state: .playing, at: t0 + 160)
        XCTAssertTrue(tracker.tick(at: t0 + 400).isEmpty)
    }

    // Music quit while playing and no "Stopped" notice came: the tracker must
    // not restart the play every track length all night.
    func testAPlayerThatWentSilentIsNotReplayedForever() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        var events: [PlaybackTracker.Event] = []
        for second in stride(from: 5, through: 10 * 3600, by: 5) {
            events += tracker.tick(at: t0 + Double(second))
        }
        XCTAssertEqual(scrobbles(events).count, 1)
        XCTAssertTrue(finished(events).isEmpty)

        // The Mac app's observer for Music quitting ends the play.
        let quit = tracker.handle(track: nil, state: .stopped, at: t0 + 10 * 3600)
        XCTAssertEqual(finished(quit).count, 1)
        XCTAssertNil(tracker.currentTrack)
    }

    // MARK: Ending a play

    func testEndCurrentFinishesAPlayThatScrobbled() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 100, at: t0 + 100)).count, 1)
        let ended = tracker.endCurrent(at: t0 + 120)
        XCTAssertEqual(finished(ended).map(\.playedSec), [120])
        XCTAssertEqual(finished(ended).map(\.listenedAt), [t0])
        XCTAssertTrue(scrobbles(ended).isEmpty)
        XCTAssertNil(tracker.currentTrack)
        XCTAssertFalse(tracker.isPlaying)
    }

    func testEndCurrentScrobblesWhatQualifiedByThen() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, at: t0)
        let ended = tracker.endCurrent(at: t0 + 150)
        XCTAssertEqual(scrobbles(ended).count, 1)
        XCTAssertEqual(finished(ended).count, 1)
    }

    // A play that hadn't counted isn't scrobbled: it's reported as
    // abandoned, for Recently Played to catch if it plays on.
    func testEndCurrentOfAShortPlayOnlyReportsItAbandoned() {
        var tracker = PlaybackTracker()
        XCTAssertTrue(tracker.endCurrent(at: t0).isEmpty)
        _ = tracker.handle(track: track(), state: .playing, at: t0)
        let ended = tracker.endCurrent(at: t0 + 10)
        XCTAssertTrue(scrobbles(ended).isEmpty)
        XCTAssertTrue(finished(ended).isEmpty)
        XCTAssertEqual(ended.count, 1)
    }

    // The iPhone app went to the background, and the same song was played
    // again from the start hours later.
    func testTheSameTrackPlayedAgainAfterEndCurrentIsANewPlay() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        _ = tracker.tick(position: 100, at: t0 + 100)
        _ = tracker.endCurrent(at: t0 + 120)

        let later = t0 + 5 * 3600
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 5, at: later)
        XCTAssertEqual(scrobbles(tracker.tick(position: 105, at: later + 100)).map(\.listenedAt), [later - 5])
    }

    // Back from the background while the same song still plays: the same
    // play, with the same start time, and it has counted already.
    func testTheSamePlayPickedUpAfterEndCurrentKeepsItsStartTime() {
        var tracker = PlaybackTracker()
        _ = tracker.handle(track: track(duration: 200), state: .playing, position: 0, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(position: 100, at: t0 + 100)).map(\.listenedAt), [t0])
        _ = tracker.endCurrent(at: t0 + 110)

        let back = tracker.handle(track: track(duration: 200), state: .playing, position: 160.6, at: t0 + 160)
        XCTAssertEqual(nowPlaying(back).map(\.listenedAt), [t0])
        XCTAssertTrue(scrobbles(tracker.tick(position: 165.6, at: t0 + 165)).isEmpty)
        XCTAssertEqual(finished(tracker.endCurrent(at: t0 + 170)).map(\.listenedAt), [t0])
    }

    // MARK: Radio

    // Music's radio keeps one persistent ID while the songs change.
    func testANewTitleUnderTheSameIDIsANewTrack() {
        var tracker = PlaybackTracker()
        let first = track("station", title: "One", duration: 200)
        let second = track("station", title: "Two", duration: 200)
        _ = tracker.handle(track: first, state: .playing, at: t0)
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 100)).map(\.track), ["One"])

        let changed = tracker.handle(track: second, state: .playing, at: t0 + 200)
        XCTAssertEqual(finished(changed).map(\.track), ["One"])
        XCTAssertEqual(nowPlaying(changed).map(\.track), ["Two"])
        XCTAssertEqual(scrobbles(tracker.tick(at: t0 + 300)).map(\.listenedAt), [t0 + 200])
    }
}
