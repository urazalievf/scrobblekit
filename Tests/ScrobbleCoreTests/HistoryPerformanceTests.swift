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
        ListeningHistory(listenbrainzUser: nil) {
            try await LocalPlaysReader(modelContainer: container).plays(from: $0, to: $1, limit: $2)
        }
    }

    func testReportCountsMatchAfterMove() async throws {
        let container = try ModelContainerFactory.inMemory()
        try seed(2_000, in: container)
        let history = history(container)

        let report = try await history.report(.allTime, now: now)
        XCTAssertEqual(report.plays, 2_000)
        XCTAssertEqual(report.topArtists.map(\.listens), [400, 400, 400, 400, 400])
        XCTAssertEqual(report.topTracks.first?.listens, 40)

        let yearSummary = try await history.summary(of: .thisYear, now: now)
        let inYear = (0..<2_000).filter {
            now.addingTimeInterval(-Double($0) * 1_200 - 60) >= StatsRange.thisYear.start(containing: now, calendar: .reports)!
        }.count
        XCTAssertEqual(yearSummary.plays, inYear)
        XCTAssertFalse(yearSummary.reachedLimit)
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
        let clock = ContinuousClock()
        let started = clock.now
        try await Task.sleep(for: .milliseconds(50))
        let lateness = (clock.now - started) - .milliseconds(50)
        let built = try await report.value

        XCTAssertEqual(built.plays, 20_000)
        XCTAssertLessThan(lateness, .milliseconds(200), "the main actor was blocked while the report was built")
    }
}
