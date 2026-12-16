import Foundation
#if canImport(MusicKit)
import MusicKit
#endif

/// Reads Apple Music's account-wide Recently Played and returns the plays
/// that appeared since the previous check. The iPhone app runs it from
/// background tasks and Shortcuts; the Mac app runs it every few minutes
/// while it's awake, which catches the iPhone's, CarPlay's and HomePod's
/// plays without anything running on those devices.
///
/// Every check reads the same number of pages (`pages` × 30 tracks), so a
/// track only leaves the compared window by being pushed out by newer plays.
/// A check whose page fails, or that gets an empty list, changes nothing; a
/// list that comes back short doesn't forget the tracks it left out
/// (`RecentPlaysDiff.remembering`).
@MainActor
public final class RecentPlaysPoller {
    public struct Result: Sendable, Equatable {
        public var plays: [DetectedPlay]
        /// When the previous successful check ran; nil on the first one.
        public var previousCheck: Date?
    }

    public enum CheckError: LocalizedError, Equatable {
        /// Apple sent an empty list where there were tracks before. Taking
        /// it as the new baseline would make every track new next time.
        case emptyList

        public var errorDescription: String? {
            "Apple Music sent an empty Recently Played list."
        }
    }

    public typealias PageFetcher = @Sendable (URL) async throws -> Data
    public typealias DatedFetcher = @Sendable () async throws -> [RecentPlay]

    public let pages: Int
    /// Where the check's state is kept (`RecentPlaysSync` keeps its own there too).
    let defaults: UserDefaults
    private let fetchPage: PageFetcher
    private let fetchDated: DatedFetcher
    private var isChecking = false
    /// Changes on `reset`, so a check that was running then doesn't save.
    private var generation = 0

    static let stateKey = "recentPlays.v2"
    /// 0.1.0's iPhone state: MusicKit IDs from a 30-track window.
    static let legacyStateKey = "recentPlays.lastSeen"

    /// `fetchPage` and `fetchDated` default to MusicKit; tests pass stubs.
    public init(
        pages: Int, defaults: UserDefaults = .standard,
        fetchPage: PageFetcher? = nil, fetchDated: DatedFetcher? = nil
    ) {
        self.pages = max(1, pages)
        self.defaults = defaults
        self.fetchPage = fetchPage ?? Self.musicKitPage
        self.fetchDated = fetchDated ?? Self.musicKitDated
    }

    /// When the last successful check ran.
    public var lastCheck: Date? { loadState()?.checkedAt }

    /// Reads Recently Played and saves what was seen at once.
    public func poll(now: Date) async throws -> Result {
        try await poll(now: now) { _ in [] }
    }

    /// Reads Recently Played and hands what's new to `store`, which returns
    /// the plays it didn't save. What was seen is saved only once `store`
    /// returns, without those plays, so the next check finds them again. A
    /// check that doesn't get that far (the app is killed while `store` asks
    /// ListenBrainz) is redone next time. A check while another one runs
    /// finds nothing.
    public func poll(now: Date, storing store: (Result) async -> [DetectedPlay]) async throws -> Result {
        let state = loadState()
        guard !isChecking else { return Result(plays: [], previousCheck: state?.checkedAt) }
        isChecking = true
        defer { isChecking = false }
        let started = generation

        var items: [RecentPlay] = []
        var listed: [String] = []
        for page in 0..<pages {
            let data = try await fetchPage(AppleMusicHistory.url(offset: page * AppleMusicHistory.pageSize))
            let parsed = try AppleMusicHistory.parsePage(data)
            items += parsed.items
            listed += parsed.listedIDs
            if !parsed.hasMore { break }
        }
        if listed.isEmpty, let state, !state.memory.order.isEmpty {
            throw CheckError.emptyList
        }
        // Play dates are a bonus; a failure here just means estimated times.
        let dated = (try? await fetchDated()) ?? []
        items = AppleMusicHistory.addingPlayDates(to: items, from: dated)

        let diff = RecentPlaysDiff.newPlays(
            in: items, lastSeen: state?.memory.lastSeen, previousCheck: state?.checkedAt,
            estimated: state?.memory.estimated ?? [:], now: now
        )
        let result = Result(plays: diff.plays, previousCheck: state?.checkedAt)
        let unsaved = await store(result)
        guard generation == started else { return result }

        var memory = RecentPlaysDiff.remembering(listed: listed, seen: diff.lastSeen, previous: state?.memory)
        memory.unsee(unsaved, previous: state?.memory)
        saveState(State(window: pages, checkedAt: now, memory: memory))
        defaults.removeObject(forKey: Self.legacyStateKey)
        if !diff.plays.isEmpty {
            Log.capture.info("Recently Played: \(diff.plays.count) new plays")
        }
        return result
    }

    /// Forgets what was seen, so the next check only records a baseline.
    public func reset() {
        generation += 1
        defaults.removeObject(forKey: Self.stateKey)
    }

    // MARK: State

    private struct State {
        var window: Int
        var checkedAt: Date
        var memory: RecentPlaysDiff.Memory
    }

    /// nil on the first check, after `reset`, or when the window size changed
    /// (an older state compared a different number of tracks).
    private func loadState() -> State? {
        guard let stored = defaults.dictionary(forKey: Self.stateKey),
              let window = stored["window"] as? Int, window == pages,
              let checkedAt = stored["checkedAt"] as? Double,
              let lastSeen = stored["lastSeen"] as? [String: Double]
        else { return nil }
        // 0.4.0 kept no order: newest dates first is the best guess.
        let order = stored["order"] as? [String] ?? lastSeen.sorted { a, b in
            a.value != b.value ? a.value > b.value : a.key < b.key
        }.map(\.key)
        let estimated = stored["estimated"] as? [String: Double] ?? [:]
        return State(window: window, checkedAt: Date(timeIntervalSince1970: checkedAt),
                     memory: RecentPlaysDiff.Memory(order: order, lastSeen: lastSeen, estimated: estimated))
    }

    private func saveState(_ state: State) {
        defaults.set([
            "window": state.window,
            "checkedAt": state.checkedAt.timeIntervalSince1970,
            "lastSeen": state.memory.lastSeen,
            "order": state.memory.order,
            "estimated": state.memory.estimated,
        ] as [String: Any], forKey: Self.stateKey)
    }

    // MARK: MusicKit

    private static let musicKitPage: PageFetcher = { url in
        #if canImport(MusicKit)
        return try await MusicDataRequest(urlRequest: URLRequest(url: url)).response().data
        #else
        throw AppleMusicHistory.ParseError.unexpectedResponse
        #endif
    }

    private static let musicKitDated: DatedFetcher = {
        #if canImport(MusicKit)
        var request = MusicRecentlyPlayedRequest<Track>()
        request.limit = AppleMusicHistory.pageSize
        return try await request.response().items.map { track in
            RecentPlay(
                id: track.id.rawValue,
                artist: track.artistName,
                title: track.title,
                album: track.albumTitle,
                durationSec: track.duration.map { Int($0.rounded()) },
                lastPlayedDate: track.lastPlayedDate
            )
        }
        #else
        return []
        #endif
    }
}
