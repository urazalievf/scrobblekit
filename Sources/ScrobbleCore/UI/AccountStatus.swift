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

    /// One line for a settings row or onboarding.
    public var tagline: String {
        switch self {
        case .listenbrainz: "Free and open. Run by the nonprofit MetaBrainz Foundation."
        case .lastfm: "The original scrobbling service. Log in with your Last.fm account."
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
            return AccountStatus(tone: .problem, text: code == 13 ? "Secret doesn't match key" : "Key refused (error \(code))")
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
        case .keyRejected(let code): AccountStatus(tone: .problem, text: "Key refused (error \(code))")
        case .failing: AccountStatus(tone: .attention, text: "Retrying")
        }
    }
}

/// Words both apps use on the account screens, so they say the same thing.
public enum AccountCopy {
    public static let lastfmKeyNeeded = "This copy of ScrobbleKit has no Last.fm API key built in. Paste one once; after that you just log in."
    public static let lastfmKeyWhere = "A key you made before still works, even without Pro. Making a new one needs Last.fm Pro, and the key keeps working after Pro ends."
    public static let lastfmKeyPrivacy = "Your key and secret stay in your Keychain. ScrobbleKit talks to Last.fm directly; nothing goes through anyone else."
    public static let lastfmNoKey = "No key? ListenBrainz is free, takes every play Last.fm would, and can import your Last.fm history."
    public static let listenbrainzAbout = "ListenBrainz keeps your listening history in the open, for free. Connecting takes a token from your ListenBrainz settings."
    public static let listenbrainzTokenPrivacy = "The token is checked with ListenBrainz, then kept in your Keychain."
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

    /// `listenbrainzConnected`: whether plays still go somewhere meanwhile.
    public static func message(_ code: Int, listenbrainzConnected: Bool = true) -> String {
        let saved = listenbrainzConnected ? "Your plays are saved and still go to ListenBrainz." : "Your plays are saved and wait here."
        let stopped = "Last.fm answered with error \(code), so sending to Last.fm has stopped. " + saved
        return switch code {
        case 10: stopped + " Check that the key is the one your Last.fm API account shows."
        case 33: stopped + " Last.fm says scrobbling needs no Pro, so this may be a problem on its side: Check Again later."
        default: stopped
        }
    }
}
