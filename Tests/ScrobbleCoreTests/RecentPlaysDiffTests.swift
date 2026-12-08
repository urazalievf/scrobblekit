import XCTest
@testable import ScrobbleCore

final class RecentPlaysDiffTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_010_000)

    private func item(_ id: String, played: TimeInterval? = nil, duration: Int? = 200) -> RecentPlay {
        RecentPlay(id: id, artist: "Artist", title: "Song \(id)", album: nil, durationSec: duration,
                   lastPlayedDate: played.map(Date.init(timeIntervalSince1970:)))
    }

    func testFirstPollOnlySetsABaseline() {
        let result = RecentPlaysDiff.newPlays(in: [item("1", played: 1_700_000_000), item("2")], lastSeen: nil, now: now)
        XCTAssertTrue(result.plays.isEmpty)
        XCTAssertEqual(result.lastSeen, ["1": 1_700_000_000, "2": 0])
    }

    func testNewDatedItemIsAPollPlayAtItsDate() {
        let result = RecentPlaysDiff.newPlays(
            in: [item("new", played: 1_700_005_000), item("old", played: 1_700_000_000)],
            lastSeen: ["old": 1_700_000_000], now: now
        )
        XCTAssertEqual(result.plays.map(\.scrobble.track), ["Song new"])
        XCTAssertEqual(result.plays.first?.source, .poll)
        XCTAssertEqual(result.plays.first?.scrobble.listenedAt, Date(timeIntervalSince1970: 1_700_005_000))
    }

    func testAdvancedDateIsARepeatPlay() {
        let result = RecentPlaysDiff.newPlays(
            in: [item("a", played: 1_700_009_000)], lastSeen: ["a": 1_700_000_000], now: now
        )
        XCTAssertEqual(result.plays.map(\.source), [.poll])
        XCTAssertEqual(result.lastSeen["a"], 1_700_009_000)
    }

    func testUnchangedItemsProduceNothing() {
        let result = RecentPlaysDiff.newPlays(
            in: [item("a", played: 1_700_000_000), item("b")], lastSeen: ["a": 1_700_000_000, "b": 0], now: now
        )
        XCTAssertTrue(result.plays.isEmpty)
    }

    func testNewUndatedItemsAreInferredBackwardsFromNow() {
        let result = RecentPlaysDiff.newPlays(
            in: [item("x", duration: 200), item("y", duration: 300), item("seen")],
            lastSeen: ["seen": 0], now: now
        )
        XCTAssertEqual(result.plays.map(\.source), [.inferred, .inferred])
        XCTAssertEqual(result.plays.map(\.scrobble.listenedAt), [now - 200, now - 500])
    }

    func testItemsThatDropOutAreForgotten() {
        let result = RecentPlaysDiff.newPlays(in: [item("a")], lastSeen: ["a": 0, "gone": 5], now: now)
        XCTAssertEqual(result.lastSeen, ["a": 0])
    }

    // A page boundary that moved between two requests lists a track twice.
    func testATrackListedTwiceIsOnePlay() {
        let result = RecentPlaysDiff.newPlays(in: [item("x"), item("y"), item("x"), item("seen")],
                                              lastSeen: ["seen": 0], now: now)
        XCTAssertEqual(result.plays.map(\.scrobble.track), ["Song x", "Song y"])
        XCTAssertEqual(result.plays.map(\.scrobble.listenedAt), [now - 200, now - 400])
    }

    // MusicKit's date can belong to another version of the song (matched by
    // name only), weeks old. A new track can't have been played before the
    // previous check, less Apple's listing lag.
    func testANewTrackDatedLongBeforeThePreviousCheckIsUndated() {
        let previous = now - 600
        let stale = previous - OtherDeviceFilter.appleListingLag - 60
        let result = RecentPlaysDiff.newPlays(
            in: [item("new", played: stale.timeIntervalSince1970), item("seen")],
            lastSeen: ["seen": 0], previousCheck: previous, now: now
        )
        XCTAssertEqual(result.plays.map(\.source), [.inferred])
        XCTAssertEqual(result.plays.map(\.scrobble.listenedAt), [now - 200])

        let late = previous - 3600 // listed late, within the lag
        let kept = RecentPlaysDiff.newPlays(in: [item("new", played: late.timeIntervalSince1970)],
                                            lastSeen: ["seen": 0], previousCheck: previous, now: now)
        XCTAssertEqual(kept.plays.map(\.source), [.poll])
        XCTAssertEqual(kept.plays.map(\.scrobble.listenedAt), [late])
    }
}

final class RecentPlaysMemoryTests: XCTestCase {
    private func memory(_ order: [String], dated: [String: Double] = [:]) -> RecentPlaysDiff.Memory {
        RecentPlaysDiff.Memory(order: order, lastSeen: Dictionary(uniqueKeysWithValues: order.map { ($0, dated[$0] ?? 0) }))
    }

    func testAListAsLongAsBeforeIsRememberedAsIs() {
        let previous = memory(["a", "b", "c"])
        let next = RecentPlaysDiff.remembering(listed: ["n", "a", "b"], seen: ["n": 0, "a": 0, "b": 0], previous: previous)
        XCTAssertEqual(next, memory(["n", "a", "b"]))
    }

    // Newer plays push tracks out without shortening the list, so a shorter
    // one left tracks out. They're kept, newest first, up to the old length;
    // what doesn't fit is the oldest, the tracks the new plays pushed out.
    func testAShorterListIsPaddedWithTheTracksItLeftOut() {
        let previous = memory(["a", "b", "c", "d", "e"], dated: ["c": 1_700_000_000])
        let next = RecentPlaysDiff.remembering(listed: ["n", "a", "d"], seen: ["n": 0, "a": 0, "d": 0], previous: previous)
        XCTAssertEqual(next.order, ["n", "a", "d", "b", "c"])
        XCTAssertEqual(next.lastSeen["c"], 1_700_000_000)
        XCTAssertNil(next.lastSeen["e"])
    }

    // A track Apple lists but can't describe keeps what was known about it;
    // one never seen is left until it can be read.
    func testListedButUnreadableTracksKeepTheirPlace() {
        let previous = memory(["a", "b"], dated: ["b": 1_700_000_000])
        let next = RecentPlaysDiff.remembering(listed: ["n", "x", "a", "b"], seen: ["n": 0, "a": 0], previous: previous)
        XCTAssertEqual(next.order, ["n", "a", "b"])
        XCTAssertEqual(next.lastSeen["b"], 1_700_000_000)
    }

    func testTheFirstCheckRemembersTheList() {
        XCTAssertEqual(RecentPlaysDiff.remembering(listed: ["a", "b"], seen: ["a": 0, "b": 5], previous: nil),
                       RecentPlaysDiff.Memory(order: ["a", "b"], lastSeen: ["a": 0, "b": 5]))
    }
}

final class OtherDeviceFilterTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    func testDropsPlaysAlreadyInHistoryNearTheSameTime() {
        let plays = [
            Scrobble(artist: "Radiohead", track: "Reckoner", listenedAt: t),
            Scrobble(artist: "Radiohead", track: "Nude", listenedAt: t + 600),
            Scrobble(artist: "Radiohead", track: "Reckoner", listenedAt: t + 7200),
        ]
        let history = [Scrobble(artist: "RADIOHEAD", track: "reckoner", listenedAt: t - 240)]
        let kept = OtherDeviceFilter.removingAlreadyScrobbled(plays, history: history)
        XCTAssertEqual(kept.map(\.track), ["Nude", "Reckoner"])
        XCTAssertEqual(kept.last?.listenedAt, t + 7200, "two hours later is a separate play")
    }
}

final class UncertaintyAwareFilterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_100_000)

    private func play(_ track: String, at date: Date, _ source: ScrobbleSource) -> DetectedPlay {
        DetectedPlay(scrobble: Scrobble(artist: "Low", track: track, listenedAt: date), source: source)
    }

    func testDatedPlaysMatchWithinFifteenMinutes() {
        let dated = play("Words", at: now - 3600, .poll)
        let near = [Scrobble(artist: "Low", track: "Words", listenedAt: now - 3600 + 600)]
        let far = [Scrobble(artist: "Low", track: "Words", listenedAt: now - 3600 + 1200)]
        XCTAssertTrue(OtherDeviceFilter.isAlreadyScrobbled(dated, history: near, previousCheck: now - 180, now: now))
        XCTAssertFalse(OtherDeviceFilter.isAlreadyScrobbled(dated, history: far, previousCheck: now - 180, now: now))
    }

    // An estimated time can be off by the whole gap since the previous check,
    // and Apple lists plays late; the match covers that span.
    func testInferredPlaysMatchAnywhereSinceThePreviousCheckLessTheListingLag() {
        let previous = now - 8 * 3600 // the Mac was asleep overnight
        let inferred = play("Words", at: now - 200, .inferred)
        let sentByPhoneAtNight = [Scrobble(artist: "Low", track: "Words", listenedAt: previous + 3600)]
        XCTAssertTrue(OtherDeviceFilter.isAlreadyScrobbled(inferred, history: sentByPhoneAtNight,
                                                           previousCheck: previous, now: now))
        let beforeTheGap = [Scrobble(artist: "Low", track: "Words", listenedAt: previous - 3 * 3600)]
        XCTAssertFalse(OtherDeviceFilter.isAlreadyScrobbled(inferred, history: beforeTheGap,
                                                            previousCheck: previous, now: now))
    }

    // Plays this device saw live (or the user deleted) are matched like
    // history, but a dated play also matches a live start up to the track's
    // length from Apple's date.
    func testPlaysSeenHereMatchWithinTheTracksLength() {
        let dated = play("Words", at: now - 600, .poll)
        let liveLongTrack = Scrobble(artist: "Low", track: "Words", durationSec: 1800, listenedAt: now - 600 - 1700)
        XCTAssertTrue(OtherDeviceFilter.isSeenHere(dated, seen: [liveLongTrack], previousCheck: now - 180, now: now))
        XCTAssertFalse(OtherDeviceFilter.isAlreadyScrobbled(dated, history: [liveLongTrack], previousCheck: now - 180, now: now))

        let anHourBefore = Scrobble(artist: "Low", track: "Words", durationSec: 200, listenedAt: now - 600 - 3600)
        XCTAssertFalse(OtherDeviceFilter.isSeenHere(dated, seen: [anHourBefore], previousCheck: now - 180, now: now))

        let inferred = play("Words", at: now - 200, .inferred)
        let playingNow = Scrobble(artist: "LOW", track: "words", durationSec: 200, listenedAt: now - 30)
        XCTAssertTrue(OtherDeviceFilter.isSeenHere(inferred, seen: [playingNow], previousCheck: now - 180, now: now))
        XCTAssertFalse(OtherDeviceFilter.isSeenHere(play("Lullaby", at: now - 200, .inferred), seen: [playingNow],
                                                    previousCheck: now - 180, now: now))
    }

    func testHistoryStartIsTheEarliestPossibleMatch() {
        let previous = now - 600
        let plays = [play("A", at: now - 100, .inferred), play("B", at: now - 5000, .poll)]
        XCTAssertEqual(OtherDeviceFilter.historyStart(for: plays, previousCheck: previous),
                       previous - OtherDeviceFilter.appleListingLag)
        XCTAssertNil(OtherDeviceFilter.historyStart(for: [], previousCheck: previous))
    }
}
