import XCTest
@testable import ScrobbleCore

final class ListeningReportTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        calendar.firstWeekday = 1
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()
    private let locale = Locale(identifier: "en_US")

    /// Monday, December 7, 2026, 3:22 PM in Chicago.
    private let now = ISO8601DateFormatter().date(from: "2026-12-07T15:22:00-06:00")!

    private func at(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func play(_ artist: String, _ track: String, album: String? = nil, albumArtist: String? = nil,
                      release: String? = nil, at iso: String) -> Scrobble {
        Scrobble(artist: artist, track: track, album: album, albumArtist: albumArtist,
                 listenedAt: at(iso), releaseMBID: release)
    }

    /// Formatters put a narrow no-break space before AM/PM.
    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: Day labels

    func testDayTitlesReadLikeLastFM() {
        func title(_ iso: String) -> String { DayLabel.title(for: at(iso), now: now, calendar: calendar, locale: locale) }
        XCTAssertEqual(title("2026-12-07T00:10:00-06:00"), "Today")
        XCTAssertEqual(title("2026-12-06T23:59:00-06:00"), "Yesterday")
        XCTAssertEqual(title("2026-12-03T12:00:00-06:00"), "Thursday")
        XCTAssertEqual(title("2026-12-01T12:00:00-06:00"), "Tuesday", "six days back is still a weekday")
        XCTAssertEqual(title("2026-11-30T12:00:00-06:00"), "Mon, Nov 30")
        XCTAssertEqual(title("2025-12-01T12:00:00-06:00"), "Mon, Dec 1, 2025")
    }

    func testShortTimesForListsThatSpanDays() {
        func short(_ iso: String) -> String { plain(DayLabel.short(for: at(iso), now: now, calendar: calendar, locale: locale)) }
        XCTAssertEqual(short("2026-12-07T09:05:00-06:00"), "9:05 AM")
        XCTAssertEqual(short("2026-12-06T21:00:00-06:00"), "Yesterday")
        XCTAssertEqual(short("2026-12-04T21:00:00-06:00"), "Fri")
        XCTAssertEqual(short("2026-11-29T21:00:00-06:00"), "Nov 29")
        XCTAssertEqual(short("2025-11-29T21:00:00-06:00"), "Nov 29, 2025")
    }

    func testWeekStartsOnTheCalendarsFirstWeekday() {
        let days = DayLabel.week(containing: now, calendar: calendar)
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.first, at("2026-12-06T00:00:00-06:00"))
        XCTAssertEqual(days.last, at("2026-12-12T00:00:00-06:00"))

        var monday = calendar
        monday.firstWeekday = 2
        XCTAssertEqual(DayLabel.week(containing: now, calendar: monday).first, at("2026-12-07T00:00:00-06:00"))
    }

    func testPeriodNames() {
        func period(_ range: ReportRange) -> String {
            DayLabel.period(ListeningReport.make(range, plays: [play("A", "T", at: "2024-05-01T12:00:00-05:00")], now: now,
                                                 calendar: calendar), calendar: calendar, locale: locale)
        }
        XCTAssertEqual(period(.day), "Monday, December 7")
        XCTAssertEqual(period(.week), "Dec 6 – 12")
        XCTAssertEqual(period(.month), "December 2026")
        XCTAssertEqual(period(.year), "2026")
        XCTAssertEqual(period(.allTime), "Since 2024")

        let crossing = ListeningReport.make(.week, plays: [], now: at("2026-12-01T12:00:00-06:00"), calendar: calendar)
        XCTAssertEqual(DayLabel.period(crossing, calendar: calendar, locale: locale), "Nov 29 – Dec 5")
    }

    // MARK: Reports counted from plays

    func testWeekCountsEachDayAndLeavesOutOtherWeeks() {
        let plays = [
            play("Low", "Words", at: "2026-12-07T09:00:00-06:00"),
            play("Low", "Lullaby", at: "2026-12-07T10:00:00-06:00"),
            play("Björk", "Joga", at: "2026-12-06T00:30:00-06:00"),
            play("Can", "Vitamin C", at: "2026-12-05T23:59:00-06:00"), // Saturday: the week before
        ]
        let report = ListeningReport.make(.week, plays: plays, now: now, calendar: calendar)
        XCTAssertEqual(report.plays, 3)
        XCTAssertEqual(report.activity.map(\.plays), [1, 2, 0, 0, 0, 0, 0])
        XCTAssertEqual(report.activity.first?.start, at("2026-12-06T00:00:00-06:00"))
        XCTAssertEqual(report.topArtists.first, ArtistCount(name: "Low", listens: 2))
        XCTAssertFalse(report.fromStatistics)
        XCTAssertEqual(report.busiestSlice, 2)
    }

    func testDayCountsByHour() {
        let report = ListeningReport.make(.day, plays: [
            play("Low", "Words", at: "2026-12-07T09:05:00-06:00"),
            play("Low", "Words", at: "2026-12-07T09:55:00-06:00"),
            play("Low", "Words", at: "2026-12-07T15:00:00-06:00"),
        ], now: now, calendar: calendar)
        XCTAssertEqual(report.activity.count, 24)
        XCTAssertEqual(report.activity[9].plays, 2)
        XCTAssertEqual(report.activity[15].plays, 1)
    }

    func testDaylightSavingDaysHaveTheirOwnHourCount() {
        let fallBack = ListeningReport.make(.day, plays: [], now: at("2026-11-01T12:00:00-06:00"), calendar: calendar)
        XCTAssertEqual(fallBack.activity.count, 25)
    }

    func testYearAndAllTimeSlices() {
        let plays = [
            play("Low", "Words", at: "2024-03-01T12:00:00-06:00"),
            play("Low", "Words", at: "2026-02-10T12:00:00-06:00"),
            play("Low", "Words", at: "2026-12-07T08:00:00-06:00"),
        ]
        let year = ListeningReport.make(.year, plays: plays, now: now, calendar: calendar)
        XCTAssertEqual(year.activity.count, 12)
        XCTAssertEqual(year.activity[1].plays, 1)
        XCTAssertEqual(year.activity[11].plays, 1)
        XCTAssertEqual(year.plays, 2)

        let all = ListeningReport.make(.allTime, plays: plays, now: now, calendar: calendar)
        XCTAssertEqual(all.activity.map(\.plays), [1, 0, 2], "2024, 2025, 2026")
        XCTAssertEqual(all.plays, 3)

        let empty = ListeningReport.make(.allTime, plays: [], now: now, calendar: calendar)
        XCTAssertEqual(empty.activity.count, 1, "just this year")
    }

    func testTopAlbumsGroupUnderTheAlbumArtist() {
        let plays = [
            play("Low", "Words", album: "I Could Live in Hope", release: "r1", at: "2026-12-07T09:00:00-06:00"),
            play("Low feat. X", "Lullaby", album: "i could live in hope", albumArtist: "Low", at: "2026-12-07T10:00:00-06:00"),
            play("Björk", "Joga", album: "Homogenic", at: "2026-12-07T11:00:00-06:00"),
            play("Björk", "Hunter", album: " ", at: "2026-12-07T12:00:00-06:00"),
        ]
        let albums = ListeningReport.topAlbums(plays, limit: 5)
        XCTAssertEqual(albums, [
            AlbumCount(album: "i could live in hope", artist: "Low", listens: 2, releaseMBID: "r1"),
            AlbumCount(album: "Homogenic", artist: "Björk", listens: 1),
        ])
    }

    // MARK: Reports from ListenBrainz statistics

    func testStatisticsKeepOnlyThisPeriodInLocalMonths() {
        // ListenBrainz cuts months at midnight UTC and also returns last year.
        let activity = [
            ActivityBucket(start: at("2025-12-01T00:00:00Z"), plays: 50),
            ActivityBucket(start: at("2026-01-01T00:00:00Z"), plays: 10),
            ActivityBucket(start: at("2026-12-01T00:00:00Z"), plays: 7),
        ]
        let report = ListeningReport.fromStatistics(.year, now: now, calendar: calendar, activity: activity, plays: nil,
                                                    topArtists: [], topAlbums: [], topTracks: [])
        XCTAssertEqual(report.activity.count, 12)
        XCTAssertEqual(report.activity[0].plays, 10, "January, though it starts on Dec 31 in Chicago")
        XCTAssertEqual(report.activity[11].plays, 7)
        XCTAssertEqual(report.plays, 17)
        XCTAssertTrue(report.fromStatistics)
    }

    func testAllTimeStatisticsUseTheExactCount() {
        let activity = [
            ActivityBucket(start: at("2023-01-01T00:00:00Z"), plays: 0),
            ActivityBucket(start: at("2024-01-01T00:00:00Z"), plays: 400),
            ActivityBucket(start: at("2026-01-01T00:00:00Z"), plays: 90),
        ]
        let report = ListeningReport.fromStatistics(.allTime, now: now, calendar: calendar, activity: activity, plays: 512,
                                                    topArtists: [], topAlbums: [], topTracks: [])
        XCTAssertEqual(report.activity.map(\.plays), [400, 0, 90], "from the first year with plays")
        XCTAssertEqual(report.plays, 512)
    }
}

@MainActor
final class ListeningHistoryReportTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-07T15:22:00-06:00")!

    private static let statsRoutes: [(String, StubTransport.Response)] = [
        ("/artists?", .json(#"{"payload":{"artists":[{"artist_name":"Can","listen_count":99}]}}"#)),
        ("/releases?", .json(#"{"payload":{"releases":[{"release_name":"Tago Mago","artist_name":"Can","listen_count":40,"release_mbid":"r","caa_release_mbid":"c"}]}}"#)),
        ("/recordings?", .json(#"{"payload":{"recordings":[{"track_name":"Halleluhwah","artist_name":"Can","listen_count":12}]}}"#)),
        ("/listening-activity?", .json(#"{"payload":{"listening_activity":[{"from_ts":1798761600,"to_ts":1801439999,"time_range":"January 2027","listen_count":5},{"from_ts":1767225600,"to_ts":1769903999,"time_range":"January 2026","listen_count":30}]}}"#)),
        ("/listen-count", .json(#"{"payload":{"count":1234}}"#)),
    ]

    func testYearComesFromListenBrainzStatistics() async throws {
        let transport = RoutedTransport(Self.statsRoutes)
        let history = ListeningHistory(client: ListenBrainzClient(transport: transport), listenbrainzUser: "me",
                                       localPlays: { _, _ in [] })
        let report = try await history.report(.year, now: now)
        XCTAssertTrue(report.fromStatistics)
        XCTAssertEqual(report.plays, 30, "only this year's months count")
        XCTAssertEqual(report.topArtists, [ArtistCount(name: "Can", listens: 99)])
        XCTAssertEqual(report.topAlbums, [AlbumCount(album: "Tago Mago", artist: "Can", listens: 40, releaseMBID: "c")])
        XCTAssertEqual(report.topTracks, [TrackCount(track: "Halleluhwah", artist: "Can", listens: 12)])
        XCTAssertFalse(transport.requests.contains { $0.url!.path.hasSuffix("listen-count") }, "a year sums the months")

        let all = try await history.report(.allTime, now: now)
        XCTAssertEqual(all.plays, 1234)
    }

    func testStatisticsNotReadyFallBackToCountingListens() async throws {
        let transport = RoutedTransport([
            ("/stats/", .init(status: 204, body: Data())),
            ("/listen-count", .json(#"{"payload":{"count":3}}"#)),
            ("/listens?", .json(#"{"payload":{"count":1,"listens":[{"listened_at":1796000000,"track_metadata":{"artist_name":"Low","track_name":"Words","release_name":"Hope","mbid_mapping":{"release_mbid":"r","caa_release_mbid":"c"}}}]}}"#)),
        ])
        let history = ListeningHistory(client: ListenBrainzClient(transport: transport), listenbrainzUser: "me",
                                       localPlays: { _, _ in [] })
        let report = try await history.report(.allTime, now: now)
        XCTAssertFalse(report.fromStatistics)
        XCTAssertEqual(report.plays, 1)
        XCTAssertEqual(report.topAlbums.first?.releaseMBID, "c", "the release with cover art wins")
    }

    func testShortPeriodsAndNoListenBrainzCountPlays() async throws {
        let local = [Scrobble(artist: "Low", track: "Words", listenedAt: now - 60)]
        var asked: (Date, Date)?
        let history = ListeningHistory(client: ListenBrainzClient(transport: StubTransport()), listenbrainzUser: nil,
                                       localPlays: { from, to in asked = (from, to); return local })
        let report = try await history.report(.year, now: now)
        XCTAssertEqual(report.plays, 1)
        XCTAssertFalse(report.fromStatistics)
        XCTAssertEqual(asked?.1, now)
    }
}

final class ListenBrainzStatsTests: XCTestCase {
    func testTopAlbumsAndActivityParse() async throws {
        let albums = StubTransport(.json(#"{"payload":{"releases":[{"release_name":"Homogenic","artist_name":"Björk","listen_count":8,"release_mbid":"r"}]}}"#))
        let top = try await ListenBrainzClient(transport: albums).topAlbums(user: "a b", range: .thisYear, count: 3)
        XCTAssertEqual(top, [AlbumCount(album: "Homogenic", artist: "Björk", listens: 8, releaseMBID: "r")])
        XCTAssertEqual(albums.requests.first?.url?.absoluteString,
                       "https://api.listenbrainz.org/1/stats/user/a%20b/releases?range=this_year&count=3")

        let activity = StubTransport(.json(#"{"payload":{"listening_activity":[{"from_ts":100,"to_ts":200,"time_range":"x","listen_count":4}]}}"#))
        let buckets = try await ListenBrainzClient(transport: activity).listeningActivity(user: "me", range: .allTime)
        XCTAssertEqual(buckets, [ActivityBucket(start: Date(timeIntervalSince1970: 100), plays: 4)])

        let empty = StubTransport(.init(status: 204, body: Data()))
        let none = try await ListenBrainzClient(transport: empty).listeningActivity(user: "me", range: .thisYear)
        XCTAssertEqual(none, [])
    }

    func testListensCarryTheSubmittedReleaseWhenNotMapped() async throws {
        let transport = StubTransport(.json(#"{"payload":{"count":1,"listens":[{"listened_at":10,"track_metadata":{"artist_name":"A","track_name":"T","additional_info":{"release_mbid":"sub"}}}]}}"#))
        let listens = try await ListenBrainzClient(transport: transport).listens(user: "me", since: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(listens.first?.releaseMBID, "sub")
    }
}

final class LastFMProRequiredTests: XCTestCase {
    func testErrorThirtyThreeIsProRequiredAndStopsSending() {
        let error = LastFMError(code: 33, message: "Pro Required")
        XCTAssertEqual(error, .proRequired)
        XCTAssertEqual(error.code, 33)
        XCTAssertTrue(error.rejectsAPIKey)
        XCTAssertEqual(RejectedKeyCopy.title(33), "Last.fm asks for Pro on this key")
    }

    func testLoveExplainsProRequired() async {
        let transport = StubTransport(.json(#"{"error":33,"message":"Pro Required"}"#, status: 403))
        let client = LastFMClient(apiKey: "k", sharedSecret: "s", transport: transport)
        let sentence = await Love.send(
            Scrobble(artist: "Low", track: "Words", listenedAt: Date()), recordingMBID: nil,
            lastfm: client, lastfmSession: "sk",
            listenbrainz: ListenBrainzClient(transport: StubTransport()), listenbrainzToken: nil
        )
        XCTAssertEqual(sentence, "Couldn't love Words by Low. Last.fm takes loves only through an API key whose owner has Last.fm Pro.")
    }
}
