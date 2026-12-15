#if DEBUG
import Foundation
import SwiftData

/// Debug builds only: four weeks of made-up listening, for screenshots and
/// checking the Scrobbles and Charts screens. The apps load it with the
/// launch argument `-ScrobbleKitSamplePlays YES`, into a database kept in
/// memory. Add `-ScrobbleKitSamplePlaysCount 12345` for that many plays over
/// about two years instead, to see the screens with large numbers, and
/// `-ScrobbleKitSampleStates YES` to leave the newest plays waiting or
/// failed, to see every send state in the list.
public enum SamplePlays {
    public static let launchArgument = "ScrobbleKitSamplePlays"
    public static let countArgument = "ScrobbleKitSamplePlaysCount"
    public static let statesArgument = "ScrobbleKitSampleStates"

    public static var isRequested: Bool {
        UserDefaults.standard.bool(forKey: launchArgument)
    }

    /// The number of plays `-ScrobbleKitSamplePlaysCount` asks for, if any.
    public static var requestedCount: Int? {
        let count = UserDefaults.standard.integer(forKey: countArgument)
        return count > 0 ? count : nil
    }

    @MainActor
    public static func seed(into context: ModelContext, source: ScrobbleSource, now: Date = Date(),
                            calendar: Calendar = .current, count: Int? = SamplePlays.requestedCount,
                            mixedStates: Bool = UserDefaults.standard.bool(forKey: SamplePlays.statesArgument)) {
        let catalog: [(artist: String, album: String, tracks: [String])] = [
            ("Low", "Double Negative", ["Quorum", "Dancing and Blood", "Fly", "Always Up", "Disarray"]),
            ("Björk", "Homogenic", ["Hunter", "Jóga", "Bachelorette", "All Is Full of Love"]),
            ("Radiohead", "In Rainbows", ["15 Step", "Nude", "Reckoner", "House of Cards"]),
            ("Mitski", "Be the Cowboy", ["Geyser", "Nobody", "Two Slow Dancers"]),
            ("Khruangbin", "Con Todo El Mundo", ["Maria También", "August 10", "Evan Finds the Third Room"]),
            ("Beach House", "Bloom", ["Myth", "Wild", "Lazuli"]),
            ("Kendrick Lamar", "To Pimp a Butterfly", ["Alright", "King Kunta", "These Walls"]),
            ("Fleetwood Mac", "Rumours", ["Dreams", "The Chain", "Go Your Own Way"]),
            ("Godspeed You! Black Emperor", "Lift Your Skinny Fists Like Antennas to Heaven",
             ["Storm", "Static", "Sleep", "Antennas to Heaven"]),
            ("Portishead", "Dummy", ["Roads", "Glory Box", "Sour Times"]),
            ("Talking Heads", "Remain in Light", ["Once in a Lifetime", "Crosseyed and Painless"]),
            ("The National", "Boxer", ["Fake Empire", "Slow Show", "Apartment Story"]),
        ]
        // The first artists come up most, like a real library.
        let weights = [0, 0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }

        var inserted: [ScrobbleRecord] = []
        func insert(at listenedAt: Date) {
            let entry = catalog[weights[next(weights.count)]]
            let play = Scrobble(artist: entry.artist, track: entry.tracks[next(entry.tracks.count)], album: entry.album,
                                durationSec: 180 + next(150), listenedAt: listenedAt)
            let record = ScrobbleRecord(play, source: source)
            record.lastfmSent = true
            record.listenbrainzSent = true
            context.insert(record)
            inserted.append(record)
        }

        if let count {
            // About 16 a day, so a week, month, year and all time each count
            // into the hundreds or thousands.
            let seconds = max(28, count / 16) * 86_400
            for _ in 0..<count {
                insert(at: now.addingTimeInterval(-Double(1 + next(seconds))))
            }
        } else {
            let today = calendar.startOfDay(for: now)
            for daysAgo in 0..<28 {
                guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: today) else { continue }
                for _ in 0..<(3 + next(24)) {
                    let minute = 7 * 60 + next(16 * 60)
                    guard let listenedAt = calendar.date(byAdding: .minute, value: minute, to: day), listenedAt < now else { continue }
                    insert(at: listenedAt)
                }
            }
        }
        if mixedStates {
            // Newest first: waiting on both, failed, waiting on Last.fm only.
            let newest = inserted.sorted { $0.listenedAt > $1.listenedAt }
            for (index, record) in newest.prefix(3).enumerated() {
                record.lastfmSent = false
                record.listenbrainzSent = index == 2
                record.permanentlyFailed = index == 1
            }
        }
        try? context.save()
    }
}
#endif
