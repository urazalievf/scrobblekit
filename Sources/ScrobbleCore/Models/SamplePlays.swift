#if DEBUG
import Foundation
import SwiftData

/// Debug builds only: four weeks of made-up listening, for screenshots and
/// checking the Scrobbles and Charts screens. The apps load it with the
/// launch argument `-ScrobbleKitSamplePlays YES`, into a database kept in
/// memory.
public enum SamplePlays {
    public static let launchArgument = "ScrobbleKitSamplePlays"

    public static var isRequested: Bool {
        UserDefaults.standard.bool(forKey: launchArgument)
    }

    @MainActor
    public static func seed(into context: ModelContext, source: ScrobbleSource, now: Date = Date(),
                            calendar: Calendar = .current) {
        let catalog: [(artist: String, album: String, tracks: [String])] = [
            ("Low", "Double Negative", ["Quorum", "Dancing and Blood", "Fly", "Always Up", "Disarray"]),
            ("Björk", "Homogenic", ["Hunter", "Jóga", "Bachelorette", "All Is Full of Love"]),
            ("Radiohead", "In Rainbows", ["15 Step", "Nude", "Reckoner", "House of Cards"]),
            ("Mitski", "Be the Cowboy", ["Geyser", "Nobody", "Two Slow Dancers"]),
            ("Khruangbin", "Con Todo El Mundo", ["Maria También", "August 10", "Evan Finds the Third Room"]),
            ("Beach House", "Bloom", ["Myth", "Wild", "Lazuli"]),
            ("Kendrick Lamar", "To Pimp a Butterfly", ["Alright", "King Kunta", "These Walls"]),
            ("Fleetwood Mac", "Rumours", ["Dreams", "The Chain", "Go Your Own Way"]),
        ]
        // The first artists come up most, like a real library.
        let weights = [0, 0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 5, 6, 7]
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }

        let today = calendar.startOfDay(for: now)
        for daysAgo in 0..<28 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: today) else { continue }
            for _ in 0..<(3 + next(24)) {
                let minute = 7 * 60 + next(16 * 60)
                guard let listenedAt = calendar.date(byAdding: .minute, value: minute, to: day), listenedAt < now else { continue }
                let entry = catalog[weights[next(weights.count)]]
                let play = Scrobble(artist: entry.artist, track: entry.tracks[next(entry.tracks.count)], album: entry.album,
                                    durationSec: 180 + next(150), listenedAt: listenedAt)
                let record = ScrobbleRecord(play, source: source)
                record.lastfmSent = true
                record.listenbrainzSent = true
                context.insert(record)
            }
        }
        try? context.save()
    }
}
#endif
