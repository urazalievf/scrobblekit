import Foundation

public enum StatusLevel: Sendable, Equatable {
    /// Green: everything connected has been sent.
    case good
    /// Yellow: plays are waiting or being retried, or a service isn't connected.
    case attention
    /// Red: needs the user (log in again, API key rejected, failed plays, or
    /// nothing connected).
    case problem
}

/// One line describing the app's state, for the menu bar and home screen.
public struct StatusSummary: Sendable, Equatable {
    public let level: StatusLevel
    public let headline: String

    public init(level: StatusLevel, headline: String) {
        self.level = level
        self.headline = headline
    }

    /// Checked in order of urgency; the first match wins.
    public static func make(
        status: QueueStatus, lastfmConnected: Bool, listenbrainzConnected: Bool, pending: Int, failed: Int
    ) -> StatusSummary {
        if status.lastfm.isKeyRejected {
            return StatusSummary(level: .problem, headline: "Last.fm refused the API key")
        }
        if status.lastfm == .needsLogin {
            return StatusSummary(level: .problem, headline: "Log in to Last.fm again")
        }
        if status.listenbrainz == .needsLogin {
            return StatusSummary(level: .problem, headline: "Paste a new ListenBrainz token")
        }
        if !lastfmConnected && !listenbrainzConnected {
            return StatusSummary(level: .problem, headline: "Connect ListenBrainz or Last.fm")
        }
        if failed > 0 {
            return StatusSummary(level: .problem, headline: failed == 1 ? "1 scrobble failed" : "\(failed.formatted()) scrobbles failed")
        }
        // Only which service: the account screen says what went wrong, in
        // plain words (`ServiceState.failing`), so this line stays short.
        if case .failing = status.lastfm {
            return StatusSummary(level: .attention, headline: "Retrying Last.fm")
        }
        if case .failing = status.listenbrainz {
            return StatusSummary(level: .attention, headline: "Retrying ListenBrainz")
        }
        if pending > 0 {
            return StatusSummary(level: .attention, headline: pending == 1 ? "1 scrobble waiting" : "\(pending.formatted()) scrobbles waiting")
        }
        // Last.fm is optional: ListenBrainz alone is a complete setup. Last.fm
        // alone still gets a nudge, because ListenBrainz is free and keeps
        // working whatever Last.fm's API terms do.
        if !listenbrainzConnected {
            return StatusSummary(level: .attention, headline: "ListenBrainz not connected")
        }
        return StatusSummary(level: .good, headline: "All caught up")
    }

    /// Every headline `make` gives, counts as wide as 88,888, and the Apple
    /// Music ones: room kept for the longest of them stays the same size
    /// whichever shows.
    public static var headlineTemplates: [String] {
        let many = 88_888.formatted()
        return [
            "Last.fm refused the API key", "Log in to Last.fm again", "Paste a new ListenBrainz token",
            "Connect ListenBrainz or Last.fm", "\(many) scrobbles failed", "Retrying Last.fm",
            "Retrying ListenBrainz", "\(many) scrobbles waiting", "ListenBrainz not connected", "All caught up",
            MusicAccessCopy.notAllowedYet, MusicAccessCopy.off, MusicAccessCopy.restricted,
        ]
    }
}

/// The iPhone status card's headline while Apple Music access is missing.
/// It says the state; the button under it says what to do.
public enum MusicAccessCopy {
    public static let notAllowedYet = "ScrobbleKit can't see your plays yet"
    public static let off = "Apple Music access is off"
    public static let restricted = "Apple Music access is restricted"
}

public enum CoverArt {
    /// Cover Art Archive's 250 px front image for a MusicBrainz release.
    public static func url(releaseMBID: String) -> URL? {
        URL(string: "https://coverartarchive.org/release/\(releaseMBID)/front-250")
    }
}

extension ServiceState {
    public var isKeyRejected: Bool {
        if case .keyRejected = self { true } else { false }
    }

    /// Short text for a settings row.
    public var label: String {
        switch self {
        case .unknown: "Connected"
        case .ok: "Working"
        case .notConnected: "Not connected"
        case .needsLogin: "Needs you to log in again"
        case .keyRejected: "Key refused"
        case .failing: "Retrying"
        }
    }

    public var level: StatusLevel {
        switch self {
        case .unknown, .ok: .good
        case .notConnected, .failing: .attention
        case .needsLogin, .keyRejected: .problem
        }
    }
}
