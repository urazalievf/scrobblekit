import SwiftData
import XCTest
@testable import ScrobbleCore

@MainActor
final class HistoryPerformanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let artists = ["Low", "Can", "Slint", "Wire", "Stereolab"]

    /// `count` plays, one every 20 minutes back from `now`, artists in rotation.
    private func seed(_ count: Int, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        for index in 0..<count {
            let play = Scrobble(artist: artists[index % artists.count], track: "Track \(index % 50)",
                                listenedAt: now.addingTimeInterval(-Double(index) * 1_200 - 60))
            context.insert(ScrobbleRecord(play, source: .foreground))
        }
        try context.save()
    }

    private func history(_ container: ModelContainer) -> ListeningHistory {
        ListeningHistory(listenbrainzUser: nil, localPlays: LocalPlaysReader.reading(container))
    }

    func testReportCountsMatchAfterMove() async throws {
        let container = try ModelContainerFactory.inMemory()
        try seed(2_000, in: container)
        let history = history(container)

        let report = try await history.report(.allTime, now: now)
        XCTAssertEqual(report.plays, 2_000)
        XCTAssertEqual(report.topArtists.map(\.listens), [400, 400, 400, 400, 400])
        XCTAssertEqual(report.topTracks.first?.listens, 40)

        let daySummary = try await history.summary(ofDay: now, calendar: .reports)
        let inDay = (0..<2_000).filter {
            now.addingTimeInterval(-Double($0) * 1_200 - 60) >= Calendar.reports.startOfDay(for: now)
        }.count
        XCTAssertEqual(daySummary.plays, inDay)
        XCTAssertFalse(daySummary.reachedLimit)
    }

    func testReaderSortsNewestFirstAndLimits() async throws {
        let container = try ModelContainerFactory.inMemory()
        try seed(100, in: container)
        let reader = LocalPlaysReader(modelContainer: container)
        let plays = try await reader.plays(from: .distantPast, to: now, limit: 10)
        XCTAssertEqual(plays.count, 10)
        XCTAssertEqual(plays.map(\.listenedAt), plays.map(\.listenedAt).sorted(by: >))
        XCTAssertEqual(plays.first?.listenedAt, now.addingTimeInterval(-60))
        let unlimited = try await reader.plays(from: .distantPast, to: now, limit: .max)
        XCTAssertEqual(unlimited.count, 100)
    }

    func testAllTimeReportOffMainActor() async throws {
        let container = try ModelContainerFactory.inMemory()
        try seed(20_000, in: container)
        let history = history(container)

        let report = Task { try await history.report(.allTime, now: now) }
        // Wake the main actor every 50 ms for as long as the report takes; the
        // longest gap between wake-ups is how long the main actor was held up.
        let clock = ContinuousClock()
        var last = clock.now
        var longestGap = Duration.zero
        var finished = false
        let done = Task { _ = try? await report.value; finished = true }
        while !finished {
            try await Task.sleep(for: .milliseconds(50))
            longestGap = max(longestGap, clock.now - last)
            last = clock.now
        }
        await done.value
        let built = try await report.value

        XCTAssertEqual(built.plays, 20_000)
        // 750 ms leaves room for GitHub's shared macOS runners, which stall
        // longer than a Mac does. Counting on the main actor blocks it for
        // about 1.4 seconds here, longer on those runners, so that's still
        // caught.
        XCTAssertLessThan(longestGap, .milliseconds(750), "the main actor was blocked while the report was built")
    }

    func testNoLimitReturnsNoPlays() async throws {
        let container = try ModelContainerFactory.inMemory()
        try seed(10, in: container)
        let reader = LocalPlaysReader(modelContainer: container)
        for limit in [0, -1] {
            let plays = try await reader.plays(from: .distantPast, to: now, limit: limit)
            XCTAssertEqual(plays, [], "limit \(limit)")
        }
    }
}
