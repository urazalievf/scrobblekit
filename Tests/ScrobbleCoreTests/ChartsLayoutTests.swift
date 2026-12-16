import XCTest
@testable import ScrobbleCore

/// The charts keep their layout whichever period shows: the facts row is
/// sized for the widest any period can say, and a period without plays keeps
/// its y-axis.
final class ChartsLayoutTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        calendar.firstWeekday = 1
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    /// Tuesday, December 15, 2026, 3:22 PM in Chicago.
    private let now = ISO8601DateFormatter().date(from: "2026-12-15T15:22:00-06:00")!

    /// Characters stand in for points.
    private func templates() -> [ReportRange: ChartFacts.Row] {
        Dictionary(uniqueKeysWithValues: ChartFacts.widest(now: now, calendar: calendar) { CGFloat($0.count) }.map { ($0.range, $0) })
    }

    private func days(of component: Calendar.Component) -> [DateInterval] {
        let year = calendar.dateInterval(of: .year, for: now)!
        return ListeningReport.slices(of: year, by: .day, calendar: calendar).compactMap {
            calendar.dateInterval(of: component, for: $0)
        }
    }

    // A chart that can't load names the source that failed: the plays on
    // this device (SwiftData) or ListenBrainz.
    func testChartFailureNamesTheSource() {
        struct StoreError: Error {}
        XCTAssertEqual(ChartFailure.text(for: StoreError(), fromListenBrainz: false),
                       "Couldn't read your plays on this device.")
        XCTAssertEqual(ChartFailure.text(for: URLError(.notConnectedToInternet), fromListenBrainz: true),
                       ConnectionMessage.text(for: URLError(.notConnectedToInternet), service: "ListenBrainz"))
        XCTAssertEqual(ChartFailure.text(for: ListenBrainzError.httpStatus(503), fromListenBrainz: true),
                       "ListenBrainz isn't answering. Try again later.")
    }

    // At accessibility sizes a Day chart marks every 12 hours and a Year
    // chart every 3 months, so labels never touch; usual sizes are unchanged.
    func testAxisLabelsAreFewerAtAccessibilitySizes() {
        for range in ReportRange.allCases {
            let usual = ChartAxis.labelStride(for: range, accessibilitySize: false)
            let large = ChartAxis.labelStride(for: range, accessibilitySize: true)
            XCTAssertGreaterThanOrEqual(large, usual, "\(range)")
        }
        XCTAssertEqual(ChartAxis.labelStride(for: .day, accessibilitySize: false), 6)
        XCTAssertEqual(ChartAxis.labelStride(for: .day, accessibilitySize: true), 12)
        XCTAssertEqual(ChartAxis.labelStride(for: .year, accessibilitySize: false), 1)
        XCTAssertEqual(ChartAxis.labelStride(for: .year, accessibilitySize: true), 3)
        // 24 hours and 12 months divide evenly, so the last label isn't squeezed against the end.
        XCTAssertEqual(24 % ChartAxis.labelStride(for: .day, accessibilitySize: true), 0)
        XCTAssertEqual(12 % ChartAxis.labelStride(for: .year, accessibilitySize: true), 0)
    }

    func testEveryPeriodHasATemplate() {
        XCTAssertEqual(Set(templates().keys), Set(ReportRange.allCases))
    }

    func testPeriodTemplatesAreTheWidestEachPeriodCanSay() {
        let rows = templates()
        let locale = Locale(identifier: "en_US")
        for (range, component) in [(ReportRange.day, Calendar.Component.day), (.week, .weekOfYear), (.month, .month)] {
            let widest = days(of: component).map { DayLabel.period(range, $0, calendar: calendar, locale: locale).count }.max()!
            XCTAssertEqual(rows[range]!.period.count, widest, "\(range)")
        }
        XCTAssertEqual(rows[.day]!.period.count, "Wednesday, September 30".count)
        XCTAssertEqual(rows[.month]!.period, "September 2026")
        XCTAssertEqual(rows[.year]!.period, "2026")
        XCTAssertEqual(rows[.allTime]!.period, "Since 2026")
    }

    func testFactTemplatesAreTheWidestEachPeriodCanSay() {
        let rows = templates()
        // A day has no daily average.
        XCTAssertEqual(rows[.day]!.facts.count, 1)
        XCTAssertTrue(rows[.day]!.facts[0].hasPrefix("Busiest: "))
        XCTAssertEqual(rows[.week]!.facts, [ChartFacts.perDay(999), "Busiest: Wednesday"])
        XCTAssertEqual(rows[.year]!.facts, [ChartFacts.perDay(999), "Busiest: September"])
        XCTAssertEqual(rows[.allTime]!.facts, [ChartFacts.perDay(999), "Busiest: 2026"])

        let hours = ListeningReport.slices(of: calendar.dateInterval(of: .day, for: now)!, by: .hour, calendar: calendar)
        XCTAssertEqual(rows[.day]!.facts[0].count, hours.map { ChartFacts.busiest($0, .day, calendar: calendar).count }.max())
        let monthDays = days(of: .day).map { ChartFacts.busiest($0.start, .month, calendar: calendar).count }.max()
        XCTAssertEqual(rows[.month]!.facts.last!.count, monthDays)
    }

    func testDailyAveragesAreWholeFromTen() {
        XCTAssertEqual(ChartFacts.perDay(999), "999 a day")
        XCTAssertEqual(ChartFacts.perDay(12.4), "12 a day")
        XCTAssertEqual(ChartFacts.perDay(4.24), "4.2 a day")
        XCTAssertEqual(ChartFacts.perDay(3), "3 a day")
    }

    // MARK: Y-axis

    private func buckets(_ plays: [Int]) -> [ActivityBucket] {
        plays.enumerated().map { ActivityBucket(start: now.addingTimeInterval(Double($0.offset) * 3600), plays: $0.element) }
    }

    func testAPeriodWithoutPlaysKeepsItsYAxis() {
        let empty = ChartAxis.emptyY(for: buckets([0, 0, 0, 0]))
        XCTAssertEqual(empty, ChartAxis.EmptyY(top: 4, marks: [0, 2, 4]))
        XCTAssertEqual(ChartAxis.emptyY(for: []), empty, "no slices at all")
    }

    func testAPeriodWithPlaysLetsTheChartPickItsAxis() {
        XCTAssertNil(ChartAxis.emptyY(for: buckets([0, 1, 0])))
        XCTAssertNil(ChartAxis.emptyY(for: buckets([26, 12, 6, 0, 0, 0, 0])))
    }
}
