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
    public func interval(containing date: Date, calendar: Calendar = .current) -> DateInterval? {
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

    public init(range: ReportRange, period: DateInterval, plays: Int, activity: [ActivityBucket],
                topArtists: [ArtistCount], topAlbums: [AlbumCount], topTracks: [TrackCount],
                fromStatistics: Bool) {
        self.range = range
        self.period = period
        self.plays = plays
        self.activity = activity
        self.topArtists = topArtists
        self.topAlbums = topAlbums
        self.topTracks = topTracks
        self.fromStatistics = fromStatistics
    }

    /// Counts the plays that fall in the period containing `now`.
    public static func make(_ range: ReportRange, plays: [Scrobble], now: Date,
                            calendar: Calendar = .current, limit: Int = 5) -> ListeningReport {
        let period = range.interval(containing: now, calendar: calendar)
            ?? allTimePeriod(firstPlay: plays.map(\.listenedAt).min(), now: now, calendar: calendar)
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
            topTracks: summary.topTracks, fromStatistics: false
        )
    }

    /// A report from ListenBrainz's statistics. `activity` is ListenBrainz's
    /// listening activity, which also covers the period before; only slices
    /// in this period are kept. `plays` is the total when known (all time
    /// has an exact count), else the sum of the activity.
    public static func fromStatistics(_ range: ReportRange, now: Date, calendar: Calendar = .current,
                                      activity: [ActivityBucket], plays: Int?,
                                      topArtists: [ArtistCount], topAlbums: [AlbumCount],
                                      topTracks: [TrackCount]) -> ListeningReport {
        // ListenBrainz cuts its slices at midnight UTC. A point half a day
        // into a day, or a day and a half into a month or year, is inside the
        // same day, month or year in every time zone.
        let shift: TimeInterval = range.slice == .day ? 12 * 60 * 60 : 36 * 60 * 60
        let located = activity.compactMap { bucket -> (Date, Int)? in
            let inside = bucket.start.addingTimeInterval(shift)
            guard let start = calendar.dateInterval(of: range.slice, for: inside)?.start else { return nil }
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
            fromStatistics: true
        )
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
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let start = report.period.start
        switch report.range {
        case .day:
            return start.formatted(style.weekday(.wide).month(.wide).day())
        case .week:
            return days(report.period, calendar: calendar, locale: locale)
        case .month:
            return start.formatted(style.month(.wide).year())
        case .year:
            return start.formatted(style.year())
        case .allTime:
            return "Since \(start.formatted(style.year()))"
        }
    }

    /// A run of days, "Dec 1 – 7" or "Nov 29 – Dec 5"; `interval` ends at
    /// midnight after the last day.
    public static func days(_ interval: DateInterval, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let last = interval.end.addingTimeInterval(-1)
        let first = interval.start.formatted(style.month(.abbreviated).day())
        let sameMonth = calendar.isDate(interval.start, equalTo: last, toGranularity: .month)
        let end = sameMonth ? last.formatted(style.day()) : last.formatted(style.month(.abbreviated).day())
        return "\(first) – \(end)"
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
