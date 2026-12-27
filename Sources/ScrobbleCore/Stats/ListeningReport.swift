import Foundation

public struct AlbumCount: Sendable, Equatable, Codable {
    public var album: String
    public var artist: String
    public var listens: Int
    /// For the cover; nil when no play of the album had one.
    public var releaseMBID: String?

    public init(album: String, artist: String, listens: Int, releaseMBID: String? = nil) {
        self.album = album
        self.artist = artist
        self.listens = listens
        self.releaseMBID = releaseMBID
    }
}

/// Plays in one slice of a report's period: an hour, a day, a month or a year.
public struct ActivityBucket: Sendable, Equatable {
    public var start: Date
    public var plays: Int

    public init(start: Date, plays: Int) {
        self.start = start
        self.plays = plays
    }
}

/// The periods the charts offer, each the one containing today.
public enum ReportRange: String, CaseIterable, Identifiable, Sendable {
    case day, week, month, year, allTime

    public var id: String { rawValue }

    /// The picker's label.
    public var name: String {
        switch self {
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        case .year: "Year"
        case .allTime: "All Time"
        }
    }

    /// The same period in ListenBrainz's statistics; none for a day.
    public var statsRange: StatsRange? {
        switch self {
        case .day: nil
        case .week: .thisWeek
        case .month: .thisMonth
        case .year: .thisYear
        case .allTime: .allTime
        }
    }

    /// What the activity chart counts by: hours of the day, days of the week
    /// or month, months of the year, years of all time.
    public var slice: Calendar.Component {
        switch self {
        case .day: .hour
        case .week, .month: .day
        case .year: .month
        case .allTime: .year
        }
    }

    /// The period containing `date`; nil for all time, whose start depends
    /// on the plays.
    public func interval(containing date: Date, calendar: Calendar = .reports) -> DateInterval? {
        switch self {
        case .day: calendar.dateInterval(of: .day, for: date)
        case .week: calendar.dateInterval(of: .weekOfYear, for: date)
        case .month: calendar.dateInterval(of: .month, for: date)
        case .year: calendar.dateInterval(of: .year, for: date)
        case .allTime: nil
        }
    }
}

/// A chart of one period, Last.fm style: how many plays, when they
/// happened, and the most played artists, albums and tracks.
public struct ListeningReport: Sendable, Equatable {
    public var range: ReportRange
    /// The whole period. For all time: from the start of the first year
    /// with plays to the end of this year.
    public var period: DateInterval
    public var plays: Int
    /// Every slice of the period in order, empty ones included.
    public var activity: [ActivityBucket]
    public var topArtists: [ArtistCount]
    public var topAlbums: [AlbumCount]
    public var topTracks: [TrackCount]
    /// True when the numbers are ListenBrainz's statistics (updated about
    /// once a day) rather than counted from the plays themselves.
    public var fromStatistics: Bool
    /// The earliest play counted or, for all time, the account's first
    /// listen when ListenBrainz said. All time's daily average starts here.
    public var firstPlay: Date?
    /// When only the newest plays of the period could be counted (because
    /// ListenBrainz's statistics weren't ready), how many; nil when every
    /// play was. The chart and top lists then cover only those plays.
    public var sampleSize: Int?

    public init(range: ReportRange, period: DateInterval, plays: Int, activity: [ActivityBucket],
                topArtists: [ArtistCount], topAlbums: [AlbumCount], topTracks: [TrackCount],
                fromStatistics: Bool, firstPlay: Date? = nil, sampleSize: Int? = nil) {
        self.range = range
        self.period = period
        self.plays = plays
        self.activity = activity
        self.topArtists = topArtists
        self.topAlbums = topAlbums
        self.topTracks = topTracks
        self.fromStatistics = fromStatistics
        self.firstPlay = firstPlay
        self.sampleSize = sampleSize
    }

    /// True when `plays` is only what could be counted and there are more.
    public var playsAreLowerBound: Bool {
        sampleSize.map { plays <= $0 } ?? false
    }

    /// Plays a day so far: since the period started or, for all time, since
    /// the first play, today included. Counted in calendar days, so a 23- or
    /// 25-hour day is still one. Nil for a day and when there are no plays.
    public func averagePerDay(now: Date, calendar: Calendar = .reports) -> Double? {
        guard range != .day, plays > 0 else { return nil }
        let start = range == .allTime ? max(firstPlay ?? period.start, period.start) : period.start
        let end = min(now, period.end.addingTimeInterval(-1))
        let elapsed = calendar.dateComponents([.day], from: calendar.startOfDay(for: start),
                                              to: calendar.startOfDay(for: end)).day ?? 0
        return Double(plays) / Double(max(1, elapsed + 1))
    }

    /// Counts the plays that fall in the period containing `now`. For all
    /// time, `firstPlay` says when the account's plays begin when `plays`
    /// are only the newest of them.
    public static func make(_ range: ReportRange, plays: [Scrobble], now: Date,
                            calendar: Calendar = .reports, limit: Int = 5, firstPlay: Date? = nil) -> ListeningReport {
        let earliest = [plays.map(\.listenedAt).min(), firstPlay].compactMap { $0 }.min()
        let period = range.interval(containing: now, calendar: calendar)
            ?? allTimePeriod(firstPlay: earliest, now: now, calendar: calendar)
        let inPeriod = plays.filter { period.start <= $0.listenedAt && $0.listenedAt < period.end }

        var counts: [Date: Int] = [:]
        for play in inPeriod {
            if let start = calendar.dateInterval(of: range.slice, for: play.listenedAt)?.start {
                counts[start, default: 0] += 1
            }
        }
        let summary = ListeningSummary.make(inPeriod, limit: limit)
        return ListeningReport(
            range: range, period: period, plays: inPeriod.count,
            activity: slices(of: period, by: range.slice, calendar: calendar).map {
                ActivityBucket(start: $0, plays: counts[$0] ?? 0)
            },
            topArtists: summary.topArtists, topAlbums: topAlbums(inPeriod, limit: limit),
            topTracks: summary.topTracks, fromStatistics: false,
            firstPlay: range == .allTime ? earliest : inPeriod.map(\.listenedAt).min()
        )
    }

    /// A report from ListenBrainz's statistics. `activity` is ListenBrainz's
    /// listening activity, which also covers the period before; only slices
    /// in this period are kept. `plays` is the total when known (all time
    /// has an exact count), else the sum of the activity. `firstPlay` is the
    /// account's first listen, when known.
    public static func fromStatistics(_ range: ReportRange, now: Date, calendar: Calendar = .reports,
                                      activity: [ActivityBucket], plays: Int?,
                                      topArtists: [ArtistCount], topAlbums: [AlbumCount],
                                      topTracks: [TrackCount], firstPlay: Date? = nil) -> ListeningReport {
        let located = activity.compactMap { bucket -> (Date, Int)? in
            guard let start = localSlice(of: bucket.start, by: range.slice, calendar: calendar) else { return nil }
            return (start, bucket.plays)
        }
        let period = range.interval(containing: now, calendar: calendar)
            ?? allTimePeriod(firstPlay: located.filter { $0.1 > 0 }.map(\.0).min(), now: now, calendar: calendar)
        var counts: [Date: Int] = [:]
        for (start, plays) in located where period.start <= start && start < period.end {
            counts[start, default: 0] += plays
        }
        let buckets = slices(of: period, by: range.slice, calendar: calendar).map {
            ActivityBucket(start: $0, plays: counts[$0] ?? 0)
        }
        return ListeningReport(
            range: range, period: period, plays: plays ?? buckets.reduce(0) { $0 + $1.plays },
            activity: buckets, topArtists: topArtists, topAlbums: topAlbums, topTracks: topTracks,
            fromStatistics: true, firstPlay: firstPlay
        )
    }

    /// The slice here that a ListenBrainz slice starting at `utcStart`
    /// stands for. ListenBrainz cuts days, months and years at midnight UTC,
    /// so its slice is the one with the same calendar date here. (Shifting
    /// by hours instead lands on the next day east of UTC+12.)
    static func localSlice(of utcStart: Date, by component: Calendar.Component, calendar: Calendar) -> Date? {
        guard let noon = Calendar.sameDay(as: utcStart, in: calendar.timeZone) else { return nil }
        return calendar.dateInterval(of: component, for: noon)?.start
    }

    /// The busiest slice's plays, at least 1, for scaling bars.
    public var busiestSlice: Int {
        max(1, activity.map(\.plays).max() ?? 0)
    }

    private static func allTimePeriod(firstPlay: Date?, now: Date, calendar: Calendar) -> DateInterval {
        let thisYear = calendar.dateInterval(of: .year, for: now) ?? DateInterval(start: now, duration: 0)
        let first = firstPlay.flatMap { calendar.dateInterval(of: .year, for: min($0, now))?.start } ?? thisYear.start
        return DateInterval(start: first, end: thisYear.end)
    }

    /// The start of every slice of `period`, in order.
    static func slices(of period: DateInterval, by component: Calendar.Component, calendar: Calendar) -> [Date] {
        var result: [Date] = []
        var index = 0
        while let start = calendar.date(byAdding: component, value: index, to: period.start), start < period.end {
            result.append(start)
            index += 1
        }
        return result
    }

    /// Albums are grouped ignoring case and accents, under the album
    /// artist when there is one. Plays without an album don't count. Each
    /// album shows its most recent play's spelling, and the most recent
    /// release it was matched to.
    static func topAlbums(_ plays: [Scrobble], limit: Int) -> [AlbumCount] {
        var order: [String] = []
        var albums: [String: AlbumCount] = [:]
        for play in plays.sorted(by: { $0.listenedAt > $1.listenedAt }) {
            guard let album = play.album?.trimmingCharacters(in: .whitespaces), !album.isEmpty else { continue }
            let artist = play.albumArtist?.trimmingCharacters(in: .whitespaces).nonEmptyValue ?? play.artist
            let key = MusicBrainzClient.normalize(artist) + "|" + MusicBrainzClient.normalize(album)
            if albums[key] == nil {
                order.append(key)
                albums[key] = AlbumCount(album: album, artist: artist, listens: 0)
            }
            albums[key]!.listens += 1
            if albums[key]!.releaseMBID == nil { albums[key]!.releaseMBID = play.releaseMBID }
        }
        return order.enumerated()
            .sorted { (albums[$0.element]!.listens, -$0.offset) > (albums[$1.element]!.listens, -$1.offset) }
            .prefix(limit)
            .map { albums[$0.element]! }
    }
}

private extension String {
    var nonEmptyValue: String? { isEmpty ? nil : self }
}

extension Calendar {
    /// The calendar charts and summaries count in: Gregorian, as
    /// ListenBrainz's statistics are, with this device's time zone, first
    /// weekday and locale. "This year" is then the year ListenBrainz means
    /// even where the system calendar isn't Gregorian.
    public static var reports: Calendar {
        let current = Calendar.current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = current.timeZone
        calendar.locale = current.locale
        calendar.firstWeekday = current.firstWeekday
        calendar.minimumDaysInFirstWeek = current.minimumDaysInFirstWeek
        return calendar
    }

    /// Gregorian in UTC: how ListenBrainz dates its statistics.
    static let listenBrainz: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// Noon in `timeZone` on the calendar date `utcDate` has in UTC.
    static func sameDay(as utcDate: Date, in timeZone: TimeZone) -> Date? {
        let day = listenBrainz.dateComponents([.year, .month, .day], from: utcDate)
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        return local.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }
}

/// Words for days and times in lists that span days, like Last.fm's:
/// "Today", "Yesterday", "Monday", "Mon, Dec 1".
public enum DayLabel {
    /// "Today", "Yesterday", the weekday for the rest of the past week,
    /// then "Mon, Dec 1", or "Mon, Dec 1, 2025" in another year.
    public static func title(for date: Date, now: Date = Date(), calendar: Calendar = .current,
                             locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let days = daysBetween(date, now, calendar: calendar)
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2...6: return date.formatted(style.weekday(.wide))
        default:
            let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let dayStyle = style.weekday(.abbreviated).month(.abbreviated).day()
            return date.formatted(sameYear ? dayStyle : dayStyle.year())
        }
    }

    /// When a play happened, short, for a list that spans days: the time
    /// today ("3:22 PM"), then "Yesterday", "Mon", "Dec 1", "Dec 1, 2025".
    public static func short(for date: Date, now: Date = Date(), calendar: Calendar = .current,
                             locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        switch daysBetween(date, now, calendar: calendar) {
        case ...0: return date.formatted(style.hour().minute())
        case 1: return "Yesterday"
        case 2...6: return date.formatted(style.weekday(.abbreviated))
        default:
            let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let dayStyle = style.month(.abbreviated).day()
            return date.formatted(sameYear ? dayStyle : dayStyle.year())
        }
    }

    /// The time of day, "3:22 PM".
    public static func time(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }

    /// A report's period in words: "Sunday, December 7" for a day,
    /// "Dec 1 – 7" for a week, "December 2026", "2026", "Since 2024".
    public static func period(_ report: ListeningReport, calendar: Calendar = .current,
                              locale: Locale = .current) -> String {
        period(report.range, report.period, calendar: calendar, locale: locale)
    }

    /// `period` for a range and its interval, without a report.
    static func period(_ range: ReportRange, _ period: DateInterval, calendar: Calendar = .current,
                       locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let start = period.start
        switch range {
        case .day:
            return start.formatted(style.weekday(.wide).month(.wide).day())
        case .week:
            return days(period, calendar: calendar, locale: locale)
        case .month:
            return start.formatted(style.month(.wide).year())
        case .year:
            return start.formatted(style.year())
        case .allTime:
            return "Since \(start.formatted(style.year()))"
        }
    }

    /// A run of days, "Dec 1 to 7" or "Nov 29 to Dec 5"; `interval` ends at
    /// midnight after the last day.
    public static func days(_ interval: DateInterval, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let last = interval.end.addingTimeInterval(-1)
        let first = interval.start.formatted(style.month(.abbreviated).day())
        let sameMonth = calendar.isDate(interval.start, equalTo: last, toGranularity: .month)
        let end = sameMonth ? last.formatted(style.day()) : last.formatted(style.month(.abbreviated).day())
        return "\(first) to \(end)"
    }

    /// The seven days of the week containing `date`, from the calendar's
    /// first weekday.
    public static func week(containing date: Date, calendar: Calendar = .current) -> [Date] {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: date) else { return [] }
        return ListeningReport.slices(of: week, by: .day, calendar: calendar)
    }

    /// Whole calendar days from `date` to `now` (0 for the same day).
    static func daysBetween(_ date: Date, _ now: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
    }
}
