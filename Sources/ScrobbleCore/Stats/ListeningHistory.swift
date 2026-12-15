import Foundation

/// Answers "what did I listen to" questions for the recap, Siri and
/// Shortcuts: from ListenBrainz when it's connected (every device that
/// scrobbles there), otherwise from the plays this device stored.
@MainActor
public struct ListeningHistory {
    public enum Source: Sendable, Equatable {
        case listenbrainz(user: String)
        case thisDevice
    }

    /// Up to `limit` plays in `from...to`, newest first, read off the main actor.
    public typealias LocalPlays = @Sendable (_ from: Date, _ to: Date, _ limit: Int) async throws -> [Scrobble]

    private let client: ListenBrainzClient
    private let listenbrainzUser: String?
    private let localPlays: LocalPlays
    /// Most plays a summary, a top list or a day, week or month chart counts.
    /// A summary that reaches it says "at least".
    var periodLimit = 10_000
    /// Most of the newest ListenBrainz listens a year or all time counts
    /// when the statistics aren't ready; fetching them all would take too long.
    var sampleLimit = 5_000

    public init(client: ListenBrainzClient = ListenBrainzClient(), listenbrainzUser: String?,
                localPlays: @escaping LocalPlays) {
        self.client = client
        self.listenbrainzUser = listenbrainzUser
        self.localPlays = localPlays
    }

    public var source: Source {
        listenbrainzUser.map { .listenbrainz(user: $0) } ?? .thisDevice
    }

    /// Up to `limit` plays in `from...to`, newest first.
    public func plays(from: Date, to: Date, limit: Int = 2000) async throws -> [Scrobble] {
        if let listenbrainzUser {
            return try await client.listens(user: listenbrainzUser, from: from, to: to, limit: limit)
        }
        return Array(try await localPlays(from, to, limit).prefix(limit))
    }

    /// The calendar day containing `day`.
    public func summary(ofDay day: Date, calendar: Calendar = .current) async throws -> ListeningSummary {
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!.addingTimeInterval(-1)
        return try await counted(from: start, to: end)
    }

    /// The period so far, counted from the plays themselves (current to the
    /// minute, unlike ListenBrainz's daily statistics).
    public func summary(of range: StatsRange, now: Date = Date(), calendar: Calendar = .reports) async throws -> ListeningSummary {
        let start = range.start(containing: now, calendar: calendar) ?? .distantPast
        return try await counted(from: start, to: now)
    }

    /// Up to `periodLimit` plays, counted; `top` artists and tracks.
    private func counted(from: Date, to: Date, top: Int = 5) async throws -> ListeningSummary {
        let plays = try await plays(from: from, to: to, limit: periodLimit)
        var summary = await offMainActor { ListeningSummary.make(plays, limit: top) }
        summary.reachedLimit = plays.count >= periodLimit
        return summary
    }

    /// A chart of the period containing `now`. A day, week or month is
    /// counted from the plays, current to the minute. A year or all time
    /// comes from ListenBrainz's statistics when it's connected (fetching
    /// every play would take too long), and is counted from the plays when
    /// the statistics aren't ready or are for another period, or without
    /// ListenBrainz.
    public func report(_ range: ReportRange, now: Date = Date(), calendar: Calendar = .reports) async throws -> ListeningReport {
        if let listenbrainzUser, let stats = range.statsRange, range == .year || range == .allTime,
           let report = try await statisticsReport(range, stats, user: listenbrainzUser, now: now, calendar: calendar) {
            return report
        }
        let start = range.interval(containing: now, calendar: calendar)?.start ?? .distantPast
        guard let listenbrainzUser else {
            let plays = try await plays(from: start, to: now, limit: .max)
            return await offMainActor { ListeningReport.make(range, plays: plays, now: now, calendar: calendar) }
        }
        let limit = range == .year || range == .allTime ? sampleLimit : periodLimit
        let plays = try await plays(from: start, to: now, limit: limit)
        guard plays.count >= limit else {
            return await offMainActor { ListeningReport.make(range, plays: plays, now: now, calendar: calendar) }
        }
        // Only the newest plays were counted. For all time, the account's
        // total and first listen are known anyway.
        var total: Int?
        var firstListen: Date?
        if range == .allTime {
            async let count = try? client.listenCount(user: listenbrainzUser)
            async let first = try? client.oldestListen(user: listenbrainzUser)
            total = await count
            firstListen = await first ?? nil
        }
        let counted = firstListen
        var report = await offMainActor {
            ListeningReport.make(range, plays: plays, now: now, calendar: calendar, firstPlay: counted)
        }
        report.sampleSize = plays.count
        if let total, total > report.plays { report.plays = total }
        return report
    }

    /// ListenBrainz's statistics as a chart; nil when they aren't ready or
    /// are for another period (around midnight on the first day of one).
    private func statisticsReport(_ range: ReportRange, _ stats: StatsRange, user: String,
                                  now: Date, calendar: Calendar) async throws -> ListeningReport? {
        async let artists = client.topArtistsStatistic(user: user, range: stats, count: 5)
        async let albums = client.topAlbumsStatistic(user: user, range: stats, count: 5)
        async let tracks = client.topTracksStatistic(user: user, range: stats, count: 5)
        async let activity = client.listeningActivityStatistic(user: user, range: stats)
        async let total = listenCount(user, if: range == .allTime)
        async let firstListen = oldestListen(user, if: range == .allTime)
        let topArtists = try await artists, topAlbums = try await albums, topTracks = try await tracks
        let buckets = try await activity
        let covers = [topArtists.covers, topAlbums.covers, topTracks.covers, buckets.covers]
        guard covers.allSatisfy({ stats.matches($0, now: now, calendar: calendar) }) else { return nil }
        let report = ListeningReport.fromStatistics(
            range, now: now, calendar: calendar, activity: buckets.items, plays: try await total,
            topArtists: topArtists.items, topAlbums: topAlbums.items, topTracks: topTracks.items,
            firstPlay: await firstListen
        )
        // Without any plays in the period, top lists would be another
        // period's (or the statistics are half computed).
        return report.activity.contains { $0.plays > 0 } ? report : nil
    }

    private func listenCount(_ user: String, if wanted: Bool) async throws -> Int? {
        wanted ? try await client.listenCount(user: user) : nil
    }

    private func oldestListen(_ user: String, if wanted: Bool) async -> Date? {
        guard wanted else { return nil }
        return (try? await client.oldestListen(user: user)) ?? nil
    }

    /// ListenBrainz's statistics for long periods; counted from plays for a
    /// week, when the statistics aren't ready, or without ListenBrainz.
    public func topArtists(_ range: StatsRange, count: Int = 5, now: Date = Date()) async throws -> [ArtistCount] {
        try await topArtistList(range, count: count, now: now).items
    }

    public func topTracks(_ range: StatsRange, count: Int = 5, now: Date = Date()) async throws -> [TrackCount] {
        try await topTrackList(range, count: count, now: now).items
    }

    /// The most played artists, saying what they cover and where they came
    /// from: ListenBrainz's statistics for a month, a year or all time when
    /// they're ready and for this period, otherwise counted from plays.
    public func topArtistList(_ range: StatsRange, count: Int = 5, now: Date = Date(),
                              calendar: Calendar = .reports) async throws -> TopList<ArtistCount> {
        if let listenbrainzUser, range != .thisWeek {
            let stats = try await client.topArtistsStatistic(user: listenbrainzUser, range: range, count: count)
            if !stats.items.isEmpty, range.matches(stats.covers, now: now, calendar: calendar) {
                return TopList(items: stats.items, span: .range(range), source: source)
            }
        }
        let (summary, span) = try await countedSummary(range, top: count, now: now, calendar: calendar)
        return TopList(items: summary.topArtists, span: span, source: source)
    }

    /// The most played tracks; see `topArtistList`.
    public func topTrackList(_ range: StatsRange, count: Int = 5, now: Date = Date(),
                             calendar: Calendar = .reports) async throws -> TopList<TrackCount> {
        if let listenbrainzUser, range != .thisWeek {
            let stats = try await client.topTracksStatistic(user: listenbrainzUser, range: range, count: count)
            if !stats.items.isEmpty, range.matches(stats.covers, now: now, calendar: calendar) {
                return TopList(items: stats.items, span: .range(range), source: source)
            }
        }
        let (summary, span) = try await countedSummary(range, top: count, now: now, calendar: calendar)
        return TopList(items: summary.topTracks, span: span, source: source)
    }

    /// Counting a whole year or all time of ListenBrainz listens one by one
    /// is too much to fetch; those count the last 30 days instead (or the
    /// year so far, when it's shorter) and say so.
    private func countedSummary(_ range: StatsRange, top: Int, now: Date,
                                calendar: Calendar) async throws -> (ListeningSummary, TopSpan) {
        let start = range.start(containing: now, calendar: calendar)
        guard listenbrainzUser != nil, range == .thisYear || range == .allTime else {
            return (try await counted(from: start ?? .distantPast, to: now, top: top), .range(range))
        }
        let days = 30
        let recent = calendar.date(byAdding: .day, value: -days, to: now) ?? now
        if let start, start >= recent {
            return (try await counted(from: start, to: now, top: top), .range(range))
        }
        return (try await counted(from: recent, to: now, top: top), .lastDays(days))
    }
}

/// Runs counting work on a background thread so a long list of plays never
/// holds up the main actor.
private func offMainActor<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .userInitiated, operation: work).value
}

/// How many of this Mac's exactly-captured plays Apple Music's Recently
/// Played also listed. Recently Played is all the iPhone app (and the Mac
/// for other devices) can read, so this is a measured stand-in for how much
/// of a device's listening that kind of capture catches.
///
/// Only plays made while the other-devices check was on, older than Apple's
/// listing lag and from the last 7 days count.
@MainActor
public struct CaptureCheck {
    public struct Report: Sendable, Equatable {
        public var listed: Int
        public var total: Int

        public var percent: Int? { total > 0 ? Int((Double(listed) / Double(total) * 100).rounded()) : nil }
    }

    public static let period: TimeInterval = 7 * 24 * 60 * 60

    private let defaults: UserDefaults
    private static let listedKey = "captureCheck.listed"
    private static let sinceKey = "captureCheck.since"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// When the other-devices check was turned on; nil while it's off.
    public var since: Date? {
        (defaults.object(forKey: Self.sinceKey) as? Double).map(Date.init(timeIntervalSince1970:))
    }

    public func start(at now: Date) {
        defaults.set(now.timeIntervalSince1970, forKey: Self.sinceKey)
        defaults.removeObject(forKey: Self.listedKey)
    }

    public func stop() {
        defaults.removeObject(forKey: Self.sinceKey)
        defaults.removeObject(forKey: Self.listedKey)
    }

    /// Notes which of `exactPlays` (this Mac's own) appear among `detected`,
    /// the plays one Recently Played check found.
    public func note(detected: [DetectedPlay], exactPlays: [Scrobble], previousCheck: Date?, now: Date) {
        guard since != nil, !detected.isEmpty else { return }
        var listed = listedKeys(now: now)
        for play in exactPlays {
            let key = Dedup.key(artist: play.artist, track: play.track, listenedAt: play.listenedAt)
            guard listed[key] == nil else { continue }
            let found = detected.contains {
                OtherDeviceFilter.isAlreadyScrobbled($0, history: [play], previousCheck: previousCheck, now: now)
            }
            if found { listed[key] = play.listenedAt.timeIntervalSince1970 }
        }
        defaults.set(listed, forKey: Self.listedKey)
    }

    public func report(exactPlays: [Scrobble], now: Date) -> Report? {
        guard let since else { return nil }
        let start = max(since, now.addingTimeInterval(-Self.period))
        let end = now.addingTimeInterval(-OtherDeviceFilter.appleListingLag)
        let counted = exactPlays.filter { $0.listenedAt >= start && $0.listenedAt <= end }
        let listed = listedKeys(now: now)
        let found = counted.filter {
            listed[Dedup.key(artist: $0.artist, track: $0.track, listenedAt: $0.listenedAt)] != nil
        }
        return Report(listed: found.count, total: counted.count)
    }

    private func listedKeys(now: Date) -> [String: Double] {
        let cutoff = now.addingTimeInterval(-Self.period).timeIntervalSince1970
        return (defaults.dictionary(forKey: Self.listedKey) as? [String: Double] ?? [:]).filter { $0.value >= cutoff }
    }
}
