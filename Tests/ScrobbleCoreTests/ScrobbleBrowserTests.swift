import XCTest
@testable import ScrobbleCore

final class ScrobbleBrowserTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        calendar.firstWeekday = 1
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()
    private let locale = Locale(identifier: "en_US")

    private func day(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso + "T00:00:00-06:00")!
    }

    private func week(of date: Date) -> DateInterval {
        calendar.dateInterval(of: .weekOfYear, for: date)!
    }

    // MARK: Weeks

    func testOnTheFirstDayOfAWeekLastWeekIsNotThisWeek() {
        // Sunday, December 6: last week's interval ends at this very moment.
        let today = day("2026-12-06")
        let lastWeek = week(of: day("2026-12-01"))
        XCTAssertEqual(lastWeek.end, today)
        XCTAssertFalse(BrowserDays.week(lastWeek, holds: today))
        XCTAssertTrue(BrowserDays.week(week(of: today), holds: today))

        XCTAssertEqual(BrowserDays.title(of: week(of: today), today: today, calendar: calendar, locale: locale), "This Week")
        XCTAssertEqual(BrowserDays.title(of: lastWeek, today: today, calendar: calendar, locale: locale), "Last Week")
        XCTAssertEqual(BrowserDays.title(of: week(of: day("2026-11-25")), today: today, calendar: calendar, locale: locale),
                       "Nov 22 to 28", "two weeks back isn't last week")
    }

    func testMovingForwardFromLastWeekLandsOnToday() {
        let today = day("2026-12-06")
        let lastWeek = week(of: day("2026-12-01"))
        XCTAssertEqual(BrowserDays.day(moving: 1, from: lastWeek, today: today, calendar: calendar), today)
        XCTAssertEqual(BrowserDays.day(moving: -1, from: lastWeek, today: today, calendar: calendar), day("2026-11-28"),
                       "the last day of the week before")
    }

    // MARK: Midnight

    func testTodayMovesOnAfterMidnightOnlyWhenItWasShowing() {
        let oldToday = day("2026-12-06")
        let newToday = day("2026-12-07")
        XCTAssertEqual(BrowserDays.day(oldToday, afterTodayMovedFrom: oldToday, to: newToday), newToday)
        XCTAssertEqual(BrowserDays.day(day("2026-12-02"), afterTodayMovedFrom: oldToday, to: newToday), day("2026-12-02"),
                       "an earlier day someone picked stays")
    }

    // MARK: Words

    func testEmptyDaysReadNaturally() {
        let today = day("2026-12-07")
        func message(_ date: Date) -> String {
            BrowserDays.emptyMessage(for: date, today: today, calendar: calendar, locale: locale)
        }
        XCTAssertEqual(message(today), "Nothing scrobbled yet today. Play something in Apple Music.")
        XCTAssertEqual(message(day("2026-12-06")), "Nothing scrobbled yesterday.")
        XCTAssertEqual(message(day("2026-12-03")), "Nothing scrobbled on Thursday.")
        XCTAssertEqual(message(day("2026-11-20")), "Nothing scrobbled on Fri, Nov 20.")
    }

    // MARK: Which services a row reports on

    func testRetryAndErrorsOnlyCountConnectedServices() {
        let record = ScrobbleRecord(Scrobble(artist: "Low", track: "Words", listenedAt: Date()), source: .mac)
        record.listenbrainzSent = true
        record.lastError = "Last.fm: Invalid session key"
        XCTAssertFalse(record.needsRetry(for: [.listenbrainz]), "a ListenBrainz-only user has nothing to retry")
        XCTAssertTrue(record.needsRetry(for: [.listenbrainz, .lastfm]))
        XCTAssertTrue(record.needsRetry(for: Set(ServiceKind.allCases)))
        XCTAssertFalse(record.needsRetry(for: []))
        XCTAssertTrue(record.isSent(to: .listenbrainz))
        XCTAssertFalse(record.isSent(to: .lastfm))

        XCTAssertEqual(ScrobbleRowView.badges(for: [.listenbrainz]), [.listenbrainz])
        XCTAssertEqual(ScrobbleRowView.badges(for: Set(ServiceKind.allCases)), [.listenbrainz, .lastfm])
    }

    // Last.fm answered that it won't count the play: its badge shows failed
    // and the reason shows in red, while ListenBrainz still has it as sent.
    func testAPlayLastFMIgnoredShowsAsFailedThere() {
        let record = ScrobbleRecord(Scrobble(artist: "Low", track: "Words", listenedAt: Date()), source: .mac)
        record.listenbrainzSent = true
        record.lastfmIgnored = 3
        record.lastError = record.lastfmIgnoredReason
        XCTAssertTrue(record.hasFailed(on: .lastfm))
        XCTAssertFalse(record.hasFailed(on: .listenbrainz))
        XCTAssertFalse(record.isSent(to: .lastfm))
        XCTAssertTrue(record.isSent(to: .listenbrainz))
        XCTAssertTrue(record.sendingStopped, "the reason shows in red")

        let waiting = ScrobbleRecord(Scrobble(artist: "Low", track: "Words", listenedAt: Date()), source: .mac)
        waiting.lastError = "You're offline. Connect to the internet and try again."
        XCTAssertFalse(waiting.hasFailed(on: .lastfm))
        XCTAssertFalse(waiting.sendingStopped, "still being retried: orange")
        waiting.listenbrainzRefusal = "ListenBrainz refused this request."
        XCTAssertTrue(waiting.sendingStopped)
        XCTAssertFalse(waiting.hasFailed(on: .lastfm))
    }
}
