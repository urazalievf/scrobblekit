import Foundation

/// The services ScrobbleKit sends plays to.
public enum ServiceKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case listenbrainz
    case lastfm

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .listenbrainz: "ListenBrainz"
        case .lastfm: "Last.fm"
        }
    }

    public var symbol: String {
        switch self {
        case .listenbrainz: "headphones"
        case .lastfm: "dot.radiowaves.left.and.right"
        }
    }

    /// What connecting needs, in one line, for choosing a service during
    /// onboarding.
    public var tagline: String {
        switch self {
        case .listenbrainz: "Free, with a MusicBrainz account."
        case .lastfm: "Needs a Last.fm account and an API key."
        }
    }

    public func profileURL(user: String) -> URL? {
        let user = user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? user
        return switch self {
        case .listenbrainz: URL(string: "https://listenbrainz.org/user/\(user)/")
        case .lastfm: URL(string: "https://www.last.fm/user/\(user)")
        }
    }
}

/// Links the account screens point to.
public enum ServiceLinks {
    public static let listenbrainzSettings = URL(string: "https://listenbrainz.org/settings/")!
    public static let listenbrainzLastFMImport = URL(string: "https://listenbrainz.org/settings/import/")!
    public static let lastfmCreateAPIAccount = URL(string: "https://www.last.fm/api/account/create")!
    public static let lastfmAPIAccounts = URL(string: "https://www.last.fm/api/accounts")!
    public static let lastfmPro = URL(string: "https://www.last.fm/pro")!
}

/// How one account looks in a list or a header: a coloured badge and a few
/// words.
public struct AccountStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case good, attention, problem, neutral
    }

    public let tone: Tone
    public let text: String

    public init(tone: Tone, text: String) {
        self.tone = tone
        self.text = text
    }

    public static func listenBrainz(user: String?, state: ServiceState) -> AccountStatus {
        guard user != nil else { return AccountStatus(tone: .neutral, text: "Not connected") }
        return connected(state, needsLogin: "Token no longer valid")
    }

    public static func lastFM(user: String?, hasKey: Bool, state: ServiceState) -> AccountStatus {
        if case .keyRejected(let code) = state {
            return AccountStatus(tone: .problem, text: code == 13 ? "Secret doesn't match key" : "Key refused")
        }
        guard hasKey else { return AccountStatus(tone: .neutral, text: "Needs an API key") }
        guard user != nil else { return AccountStatus(tone: .neutral, text: "Not logged in") }
        return connected(state, needsLogin: "Log in again")
    }

    private static func connected(_ state: ServiceState, needsLogin: String) -> AccountStatus {
        switch state {
        case .unknown: AccountStatus(tone: .good, text: "Connected")
        case .ok: AccountStatus(tone: .good, text: "Working")
        case .notConnected: AccountStatus(tone: .neutral, text: "Not connected")
        case .needsLogin: AccountStatus(tone: .problem, text: needsLogin)
        case .keyRejected: AccountStatus(tone: .problem, text: "Key refused")
        case .failing: AccountStatus(tone: .attention, text: "Retrying")
        }
    }
}

/// Words both apps use on the account screens, so they say the same thing.
/// One short line each.
public enum AccountCopy {
    public static let lastfmKeyWhere = "Old keys work without Pro. A new one needs Last.fm Pro."
    public static let lastfmKeyPrivacy = "Kept in your Keychain and sent only to Last.fm."
    public static let lastfmNoKey = "Free, and it can import your Last.fm history."
    public static let listenbrainzTokenPrivacy = "Checked with ListenBrainz, then kept in your Keychain."
    /// Step 1's links: the keys already made, and a new one.
    public static let lastfmAPIAccountsLink = "Your API Accounts"
    public static let lastfmCreateKeyLink = "Create API Account"
    /// Under the key form when step 1 isn't on screen (replacing a key).
    public static let lastfmFindKeyLink = "Find a key you already made"
    public static let lastfmUseListenBrainz = "No key? Use ListenBrainz instead"
}

/// The notice both apps show when Last.fm stopped taking the API key.
public enum RejectedKeyCopy {
    public static func title(_ code: Int) -> String {
        switch code {
        case 13: "The shared secret doesn't match the key"
        case 26: "Last.fm suspended the API key"
        case 33: "Last.fm asks for Pro on this key"
        default: "Last.fm refused the API key"
        }
    }

    /// What to do, and where plays go meanwhile. `listenbrainzConnected`:
    /// whether they still go somewhere.
    public static func message(_ code: Int, listenbrainzConnected: Bool = true) -> String {
        let todo = switch code {
        case 10: "Check the key on your Last.fm API account."
        case 13: "Copy the shared secret again."
        case 26: "Use another key."
        case 33: "Scrobbling doesn't need Pro. Check again later."
        default: "Check the key, then Check Again."
        }
        return todo + (listenbrainzConnected ? " Plays still go to ListenBrainz." : " Plays wait here.")
    }
}
