#if DEBUG
import Foundation
import SwiftData

/// Debug builds only: four weeks of made-up listening, for screenshots and
/// checking the Scrobbles and Charts screens. The artists, albums and
/// tracks are invented, and no play carries a MusicBrainz ID, so the
/// screens show the placeholder artwork rather than real album art. The
/// apps load it with the launch argument `-ScrobbleKitSamplePlays YES`, in a
/// preview run (an in-memory database and Keychain, nothing sent). Add
/// `-ScrobbleKitSamplePlaysCount 12345` for that many plays over about two
/// years instead, to see the screens with large numbers, and
/// `-ScrobbleKitSampleStates YES` to leave the newest plays waiting or
/// failed, to see every send state in the list.
public enum SamplePlays {
    public static let launchArgument = "ScrobbleKitSamplePlays"
    public static let countArgument = "ScrobbleKitSamplePlaysCount"
    public static let statesArgument = "ScrobbleKitSampleStates"

    public static var isRequested: Bool {
        UserDefaults.standard.bool(forKey: launchArgument)
    }

    /// The made-up track a preview run with sample plays shows playing.
    public static let nowPlaying = PlayingTrack(
        id: "sample-now-playing", artist: "Juniper Avenue", title: "Night Ferry", album: "Tidal Postcards",
        durationSec: 247
    )

    /// The number of plays `-ScrobbleKitSamplePlaysCount` asks for, if any.
    public static var requestedCount: Int? {
        let count = UserDefaults.standard.integer(forKey: countArgument)
        return count > 0 ? count : nil
    }

    @MainActor
    public static func seed(into context: ModelContext, source: ScrobbleSource, now: Date = Date(),
                            calendar: Calendar = .current, count: Int? = SamplePlays.requestedCount,
                            mixedStates: Bool = UserDefaults.standard.bool(forKey: SamplePlays.statesArgument)) {
        // Invented names: any likeness to a real artist or record is chance.
        let catalog: [(artist: String, album: String, tracks: [String])] = [
            ("Juniper Avenue", "Tidal Postcards", ["Salt on the Window", "Night Ferry", "Paper Lanterns", "Low Tide Radio", "Harbour Lights"]),
            ("The Copper Kites", "Weather Balloon", ["Ceiling Fan Summer", "Static Bloom", "Long Way Round", "Orbit"]),
            ("Mira Solano", "Glass Orchard", ["Honey in the Engine", "Lemon Light", "Slow Comet", "Quiet Hours"]),
            ("Northbound Static", "Signal Fires", ["Overpass", "Neon Drizzle", "Mile Marker Nine"]),
            ("Ada and the Lighthouse", "Small Hours", ["Driftwood Choir", "Paperweight", "Moth Song"]),
            ("Velvet Tramline", "Second Stop", ["Tram No. 7", "Blue Hour Platform", "City of Bridges"]),
            ("Kiko Marlowe", "Sunroom Tapes", ["Peach Fuzz", "Window Seat", "Afterglow Avenue"]),
            ("The Lantern Society", "Midnight Atlas", ["Compass Rose", "Ghost Coast", "Fold the Map"]),
            ("Oslo Garden Club", "Evergreen Static", ["Pinecone Radio", "Snowmelt", "Frost Fair", "Cabin Lights"]),
            ("Rue Meridian", "Postcards from Nowhere", ["Cassette Heart", "Railway Hotel", "Last Tram Home"]),
            ("Harbor Moths", "Undertow Hymns", ["Lighthouse Keeper", "Riptide Waltz", "Foghorn"]),
            ("Delphine Okoro", "Arcade Sunset", ["Pixel Rain", "High Score", "Coin Slot Heart"]),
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
