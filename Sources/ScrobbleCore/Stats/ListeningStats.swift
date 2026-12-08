import Foundation

public struct ArtistCount: Sendable, Equatable, Codable {
    public var name: String
    public var listens: Int

    public init(name: String, listens: Int) {
        self.name = name
        self.listens = listens
    }
}

public struct TrackCount: Sendable, Equatable, Codable {
    public var track: String
    public var artist: String
    public var listens: Int

    public init(track: String, artist: String, listens: Int) {
        self.track = track
        self.artist = artist
        self.listens = listens
    }
}

/// The periods ListenBrainz keeps statistics for, as ScrobbleKit offers them.
public enum StatsRange: String, CaseIterable, Sendable, Codable {
    case thisWeek = "this_week"
    case thisMonth = "this_month"
    case thisYear = "this_year"
    case allTime = "all_time"

    /// "this week", "this month", "this year", "of all time".
    public var phrase: String {
        switch self {
        case .thisWeek: "this week"
        case .thisMonth: "this month"
        case .thisYear: "this year"
        case .allTime: "of all time"
        }
    }

    /// The start of the period in `calendar`, nil for all time.
    public func start(containing date: Date, calendar: Calendar = .reports) -> Date? {
        component.flatMap { calendar.dateInterval(of: $0, for: date)?.start }
    }

    private var component: Calendar.Component? {
        switch self {
        case .thisWeek: .weekOfYear
        case .thisMonth: .month
        case .thisYear: .year
        case .allTime: nil
        }
    }

    /// Whether a ListenBrainz statistic counted over `covers` is for the
    /// period containing `now` here. ListenBrainz cuts periods at midnight
    /// UTC and recomputes about once a day, so for a while around the start
    /// of a period its numbers are for another one: on Jan 1, last year's.
    /// The statistic's last day, dated in UTC as ListenBrainz does, has to
    /// fall in this period. Unknown coverage, and all time, match.
    public func matches(_ covers: DateInterval?, now: Date, calendar: Calendar = .reports) -> Bool {
        guard let covers, let component, let period = calendar.dateInterval(of: component, for: now),
              // `to_ts` can be the first moment after the period.
              let lastDay = Calendar.sameDay(as: covers.end.addingTimeInterval(-1), in: calendar.timeZone)
        else { return true }
        return period.start <= lastDay && lastDay < period.end
    }
}

/// What a top list covers.
public enum TopSpan: Sendable, Equatable {
    case range(StatsRange)
    /// The last few days, when the period was too long to count play by play.
    case lastDays(Int)

    /// Fits "Your top artists …": "this week", "of all time", "in the last 30 days".
    public var phrase: String {
        switch self {
        case .range(let range): range.phrase
        case .lastDays(let days): "in the last \(days) days"
        }
    }
}

/// The most played artists or tracks, with what they cover and where they
/// came from, for Siri, Shortcuts and the MCP server to say.
public struct TopList<Item: Sendable>: Sendable {
    public var items: [Item]
    public var span: TopSpan
    public var source: ListeningHistory.Source

    public init(items: [Item], span: TopSpan, source: ListeningHistory.Source) {
        self.items = items
        self.span = span
        self.source = source
    }

    public var phrase: String { span.phrase }

    /// "No plays scrobbled this week yet." for this device's plays,
    /// "ListenBrainz has no listens for you this month yet." for ListenBrainz's.
    var emptySentence: String {
        let subject = source == .thisDevice ? "No plays scrobbled" : "ListenBrainz has no listens for you"
        switch span {
        case .range(.allTime): return "\(subject) yet."
        case .range(let range): return "\(subject) \(range.phrase) yet."
        case .lastDays: return "\(subject) \(phrase)."
        }
    }
}

extension TopList: Equatable where Item: Equatable {}

extension TopList where Item == ArtistCount {
    /// "Your top artists this month: A (40 plays), B (31) and C (20)."
    /// Names up to `limit` artists.
    public func sentence(naming limit: Int = 5) -> String {
        guard let first = items.first else { return emptySentence }
        let rest = items.dropFirst().prefix(max(0, limit - 1)).map { "\($0.name) (\($0.listens))" }
        let lead = "\(first.name) (\(first.listens) \(first.listens == 1 ? "play" : "plays"))"
        return "Your top artists \(phrase): \(ListeningSummary.list([lead] + rest))."
    }
}

extension TopList where Item == TrackCount {
    /// "Your top tracks this week: Song by Artist (12 plays), …"
    /// Names up to `limit` tracks.
    public func sentence(naming limit: Int = 5) -> String {
        guard let first = items.first else { return emptySentence }
        let rest = items.dropFirst().prefix(max(0, limit - 1)).map { "\($0.track) by \($0.artist) (\($0.listens))" }
        let lead = "\(first.track) by \(first.artist) (\(first.listens) \(first.listens == 1 ? "play" : "plays"))"
        return "Your top tracks \(phrase): \(ListeningSummary.list([lead] + rest))."
    }
}

/// Counts over a list of plays: how many, the most played artists and
/// tracks, and the latest play. Used by the weekly recap, the Siri
/// questions and the history connector, whether the plays came from
/// ListenBrainz or from this device.
public struct ListeningSummary: Sendable, Equatable {
    public var plays: Int
    public var topArtists: [ArtistCount]
    public var topTracks: [TrackCount]
    public var latest: Scrobble?
    /// True when counting stopped at a limit: there were at least `plays`,
    /// and the top lists come from the newest of them.
    public var reachedLimit: Bool

    public init(plays: Int, topArtists: [ArtistCount], topTracks: [TrackCount], latest: Scrobble?,
                reachedLimit: Bool = false) {
        self.plays = plays
        self.topArtists = topArtists
        self.topTracks = topTracks
        self.latest = latest
        self.reachedLimit = reachedLimit
    }

    /// Names are grouped ignoring case, accents and curly quotes; each group
    /// shows the spelling of its most recent play. Ties keep the artist or
    /// track that was played most recently first.
    public static func make(_ scrobbles: [Scrobble], limit: Int = 5) -> ListeningSummary {
        let newestFirst = scrobbles.sorted { $0.listenedAt > $1.listenedAt }

        var artistOrder: [String] = []
        var artistNames: [String: String] = [:]
        var artistCounts: [String: Int] = [:]
        var trackOrder: [String] = []
        var trackNames: [String: (track: String, artist: String)] = [:]
        var trackCounts: [String: Int] = [:]

        for play in newestFirst {
            let artistKey = MusicBrainzClient.normalize(play.artist)
            if artistCounts[artistKey] == nil {
                artistOrder.append(artistKey)
                artistNames[artistKey] = play.artist
            }
            artistCounts[artistKey, default: 0] += 1

            let trackKey = artistKey + "|" + MusicBrainzClient.normalize(play.track)
            if trackCounts[trackKey] == nil {
                trackOrder.append(trackKey)
                trackNames[trackKey] = (play.track, play.artist)
            }
            trackCounts[trackKey, default: 0] += 1
        }

        let artists = artistOrder.enumerated()
            .sorted { (artistCounts[$0.element]!, -$0.offset) > (artistCounts[$1.element]!, -$1.offset) }
            .prefix(limit)
            .map { ArtistCount(name: artistNames[$0.element]!, listens: artistCounts[$0.element]!) }
        let tracks = trackOrder.enumerated()
            .sorted { (trackCounts[$0.element]!, -$0.offset) > (trackCounts[$1.element]!, -$1.offset) }
            .prefix(limit)
            .map {
                TrackCount(track: trackNames[$0.element]!.track, artist: trackNames[$0.element]!.artist,
                           listens: trackCounts[$0.element]!)
            }
        return ListeningSummary(plays: scrobbles.count, topArtists: artists, topTracks: tracks,
                                latest: newestFirst.first)
    }

    /// One or two plain sentences, e.g. "This week you played 312 tracks.
    /// Most played: Radiohead (40), Björk (31) and Low (20)."
    /// `period` is lowercase and fits "… you played" ("this week", "on Saturday").
    public func sentence(period: String) -> String {
        let opening = period.prefix(1).uppercased() + period.dropFirst()
        guard plays > 0 else { return "\(opening) you didn't play anything that was scrobbled." }
        var text = "\(opening) you played \(reachedLimit ? "at least " : "")\(plays) \(plays == 1 ? "track" : "tracks")."
        if !topArtists.isEmpty {
            let names = topArtists.prefix(3).map { "\($0.name) (\($0.listens))" }
            text += " Most played: \(Self.list(names))."
        }
        return text
    }

    /// "A", "A and B", "A, B and C".
    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        default: items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}

extension Array where Element == ArtistCount {
    /// "Your top artists this month: A (40 plays), B (31) and C (20)."
    /// Without a source to name, an empty list is "No plays scrobbled …";
    /// `ListeningHistory.topArtistList` knows where the plays came from.
    public func sentence(range: StatsRange) -> String {
        TopList(items: self, span: .range(range), source: .thisDevice).sentence()
    }
}

extension Array where Element == TrackCount {
    /// "Your top tracks this week: Song by Artist (12 plays), …"
    public func sentence(range: StatsRange) -> String {
        TopList(items: self, span: .range(range), source: .thisDevice).sentence()
    }
}
