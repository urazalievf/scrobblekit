import Foundation
import Observation

/// A Last.fm API account: the key and shared secret every request is signed
/// with.
///
/// Since December 1, 2026 making a new key needs Last.fm Pro, but logging in
/// and scrobbling work with any key, Pro or not (Last.fm's update of
/// November 26, 2026). A key can come from the build (`.env`, see
/// scripts/inject-lastfm-keys.sh) or from the user, who pastes their own in
/// the app. The user's own key wins.
public struct LastFMAPIKeys: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// Copied into the app at build time from `.env`.
        case builtIn
        /// Pasted by the user and kept in the Keychain.
        case own
    }

    public let apiKey: String
    public let sharedSecret: String
    public let source: Source

    public init(apiKey: String, sharedSecret: String, source: Source) {
        self.apiKey = apiKey
        self.sharedSecret = sharedSecret
        self.source = source
    }

    /// The key built into the app: `LastFMAPIKey` and `LastFMSharedSecret`
    /// in Info.plist. A build without `.env` has empty strings there.
    public static func builtIn(info: [String: Any]?) -> LastFMAPIKeys? {
        guard let key = (info?["LastFMAPIKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty,
              let secret = (info?["LastFMSharedSecret"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !secret.isEmpty
        else { return nil }
        return LastFMAPIKeys(apiKey: key, sharedSecret: secret, source: .builtIn)
    }

    /// Removes what copying from a web page tends to bring along: spaces,
    /// line breaks and quotes.
    static func cleaned(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’")))
    }
}

public enum LastFMKeyError: Error, Equatable, LocalizedError {
    case missingAPIKey
    case missingSharedSecret
    /// Logging in was attempted with no API key at all.
    case noAPIKey
    /// Last.fm came back to the app without a login token.
    case noTokenInCallback
    /// The API key was replaced or removed while the login was finishing.
    case keyChangedDuringLogin

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: "Paste the API key from your Last.fm API account."
        case .missingSharedSecret: "Paste the shared secret from your Last.fm API account."
        case .noAPIKey: "Add a Last.fm API key first."
        case .noTokenInCallback: "Last.fm didn't finish the login. Try again, and choose Yes, Allow Access on Last.fm."
        case .keyChangedDuringLogin: "The API key changed while you were logging in. Log in again."
        }
    }
}

/// The Last.fm session key and user name, in the Keychain, with the API key
/// that made the session: a session only works with that key. Reading needs
/// no API key, so the queue can check for a login from any thread.
public struct LastFMSessionStore: Sendable {
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    public var sessionKey: String? { try? keychain.getString(service: .lastfm, account: Account.sessionKey) }
    /// Nil without a session: a name left behind by a removal that stopped
    /// halfway isn't a login.
    public var username: String? {
        guard sessionKey != nil else { return nil }
        return try? keychain.getString(service: .lastfm, account: Account.username)
    }
    /// The API key the session was made with; nil for a session saved before
    /// ScrobbleKit recorded it.
    public var apiKey: String? { try? keychain.getString(service: .lastfm, account: Account.apiKey) }

    /// Whether the saved session can be used with `apiKey`. A session saved
    /// without its key is taken to match.
    public func belongs(to apiKey: String) -> Bool {
        self.apiKey.map { $0 == apiKey } ?? true
    }

    /// Saves the login. The session key, which the queue sends with, is
    /// written last. If a write fails, the error is thrown and the saved
    /// login, an older one included, is removed, so one login's name never
    /// sits beside another's session.
    public func save(_ session: LastFMSession, apiKey: String) throws {
        do {
            try keychain.setString(apiKey, service: .lastfm, account: Account.apiKey)
            try keychain.setString(session.username, service: .lastfm, account: Account.username)
            try keychain.setString(session.key, service: .lastfm, account: Account.sessionKey)
        } catch {
            try? clear()
            throw error
        }
    }

    /// Records which key an older session was made with.
    func stamp(apiKey: String) {
        try? keychain.setString(apiKey, service: .lastfm, account: Account.apiKey)
    }

    /// Removes the login, the session key first: once it's gone nothing more
    /// is sent to the account. Throws the Keychain's error and stops there;
    /// what couldn't be removed is still saved.
    public func clear() throws {
        try keychain.delete(service: .lastfm, account: Account.sessionKey)
        try keychain.delete(service: .lastfm, account: Account.username)
        try keychain.delete(service: .lastfm, account: Account.apiKey)
    }

    private enum Account {
        static let sessionKey = "sessionKey"
        static let username = "username"
        static let apiKey = "sessionAPIKey"
    }
}

/// Last.fm web login: open `authorizationURL` in a web authentication
/// session, Last.fm redirects to `scrobblekit://lastfm-callback?token=…`
/// (the session returns it; the apps don't register the scheme, so nothing
/// else can hand them a login), and `completeLogin` exchanges the token for
/// a session key. The session key and user name are kept in
/// the Keychain.
public struct LastFMAuth: Sendable {
    public static let callbackScheme = "scrobblekit"
    public static let callbackHost = "lastfm-callback"

    private let client: LastFMClient
    private let sessions: LastFMSessionStore

    public init(client: LastFMClient, keychain: KeychainStore = KeychainStore()) {
        self.client = client
        sessions = LastFMSessionStore(keychain: keychain)
    }

    public static func authorizationURL(apiKey: String) -> URL {
        URL(string: "https://www.last.fm/api/auth/?api_key=\(apiKey.percentEncodedUnreserved)"
            + "&cb=\(callbackScheme)://\(callbackHost)")!
    }

    /// The token from a login callback URL, or nil if the URL isn't one.
    public static func token(from url: URL) -> String? {
        guard url.scheme == callbackScheme, url.host == callbackHost else { return nil }
        let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "token" }?.value
        return token?.isEmpty == false ? token : nil
    }

    @discardableResult
    public func completeLogin(token: String) async throws -> LastFMSession {
        let session = try await client.getSession(token: token)
        try sessions.save(session, apiKey: client.apiKey)
        Log.auth.info("Logged in to Last.fm as \(session.username, privacy: .public)")
        return session
    }

    public var sessionKey: String? { sessions.sessionKey }
    public var username: String? { sessions.username }

    /// Throws when the Keychain won't remove the login; it is then still saved.
    public func logOut() throws {
        try sessions.clear()
    }
}

/// Everything about the Last.fm connection that both apps show and change:
/// which API key is in use, the user's own key, and the login.
///
/// A Last.fm session key only works with the API key that made it, so a key
/// change ends the login.
@MainActor
@Observable
public final class LastFMAccount {
    /// The key in use: the user's own when saved, otherwise the build's.
    public private(set) var keys: LastFMAPIKeys?
    /// The client for `keys`; nil when there is no key.
    public private(set) var client: LastFMClient?
    public private(set) var username: String?

    @ObservationIgnored private let builtIn: LastFMAPIKeys?
    @ObservationIgnored private let keychain: KeychainStore
    @ObservationIgnored private let sessions: LastFMSessionStore
    @ObservationIgnored private let transport: any HTTPTransport

    public init(
        builtIn: LastFMAPIKeys?, keychain: KeychainStore = KeychainStore(),
        transport: any HTTPTransport = URLSession.shared
    ) {
        self.builtIn = builtIn
        self.keychain = keychain
        sessions = LastFMSessionStore(keychain: keychain)
        self.transport = transport
        let own = Self.readOwnKeys(keychain)
        keys = own ?? builtIn
        client = keys.map { LastFMClient(apiKey: $0.apiKey, sharedSecret: $0.sharedSecret, transport: transport) }
        // Sessions from before 0.3.0 were all made with the build's key.
        if let builtIn, sessions.sessionKey != nil, sessions.apiKey == nil {
            sessions.stamp(apiKey: builtIn.apiKey)
        }
        username = Self.login(for: keys, in: sessions)
    }

    /// The saved login's user name, if that login works with `keys`: a
    /// login is only usable with the key that made it.
    private static func login(for keys: LastFMAPIKeys?, in sessions: LastFMSessionStore) -> String? {
        keys.flatMap { sessions.belongs(to: $0.apiKey) ? sessions.username : nil }
    }

    public var isConnected: Bool { username != nil && client != nil }
    public var hasBuiltInKey: Bool { builtIn != nil }
    /// The session for the key in use, if there is one.
    public var sessionKey: String? {
        guard let keys, sessions.belongs(to: keys.apiKey) else { return nil }
        return sessions.sessionKey
    }

    /// The Last.fm page that asks the user to allow ScrobbleKit.
    public var authorizationURL: URL? {
        keys.map { LastFMAuth.authorizationURL(apiKey: $0.apiKey) }
    }

    /// Checks the pair with Last.fm (`auth.getToken`), then keeps it in the
    /// Keychain. Throws `LastFMKeyError` for an empty field and `LastFMError`
    /// when Last.fm refuses: `.invalidAPIKey` (10) for an unknown key,
    /// `.invalidSignature` (13) for the wrong secret.
    public func verifyAndSaveOwnKey(apiKey rawKey: String, sharedSecret rawSecret: String) async throws {
        let apiKey = LastFMAPIKeys.cleaned(rawKey)
        let secret = LastFMAPIKeys.cleaned(rawSecret)
        guard !apiKey.isEmpty else { throw LastFMKeyError.missingAPIKey }
        guard !secret.isEmpty else { throw LastFMKeyError.missingSharedSecret }

        let candidate = LastFMClient(apiKey: apiKey, sharedSecret: secret, transport: transport)
        _ = try await candidate.getToken()

        // One item, so a key is never paired with an older secret.
        let pair = try JSONEncoder().encode(StoredKeys(apiKey: apiKey, sharedSecret: secret))
        try keychain.setString(String(decoding: pair, as: UTF8.self), service: .lastfm, account: Account.ownKeys)
        let changed = keys?.apiKey != apiKey || keys?.sharedSecret != secret
        keys = LastFMAPIKeys(apiKey: apiKey, sharedSecret: secret, source: .own)
        client = candidate
        if changed { endLoginOfOldKey() }
        Log.auth.info("Saved the user's own Last.fm API key")
    }

    /// Forgets the user's own key. The build's key, if any, takes over.
    ///
    /// Returns the Keychain's error when the key couldn't be removed. Nothing
    /// changes then: the key would be back on the next launch, so it stays in
    /// use. `try removeOwnKey().get()` throws it.
    @discardableResult
    public func removeOwnKey() -> Result<Void, Error> {
        do {
            try keychain.delete(service: .lastfm, account: Account.ownKeys)
        } catch {
            Log.auth.error("Couldn't remove the saved Last.fm key: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
        keys = builtIn
        client = builtIn.map { LastFMClient(apiKey: $0.apiKey, sharedSecret: $0.sharedSecret, transport: transport) }
        endLoginOfOldKey()
        return .success(())
    }

    /// After a key change. If the Keychain won't remove the old login, it
    /// stays saved but isn't used: it belongs to the old key.
    private func endLoginOfOldKey() {
        logOut()
        username = Self.login(for: keys, in: sessions)
    }

    /// Finishes the web login from Last.fm's `scrobblekit://lastfm-callback`
    /// redirect. Returns the Last.fm user name.
    @discardableResult
    public func completeLogin(callbackURL: URL) async throws -> String {
        guard let client else { throw LastFMKeyError.noAPIKey }
        guard let token = LastFMAuth.token(from: callbackURL) else { throw LastFMKeyError.noTokenInCallback }
        let session = try await client.getSession(token: token)
        // The key may have changed while Last.fm answered; this session
        // only works with the key that asked for it.
        guard keys?.apiKey == client.apiKey else { throw LastFMKeyError.keyChangedDuringLogin }
        try sessions.save(session, apiKey: client.apiKey)
        username = session.username
        Log.auth.info("Logged in to Last.fm as \(session.username, privacy: .public)")
        return session.username
    }

    /// Forgets the login.
    ///
    /// Returns the Keychain's error when the session couldn't be removed. It
    /// is then still saved, the queue still sends with it and it would be back
    /// on the next launch, so the account stays shown as logged in.
    /// `try logOut().get()` throws it.
    @discardableResult
    public func logOut() -> Result<Void, Error> {
        do {
            try sessions.clear()
        } catch {
            Log.auth.error("Couldn't remove the Last.fm login: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
        username = nil
        return .success(())
    }

    /// The user's own key, or nil when there is none. A Keychain error is
    /// logged and treated as none: the build's key takes over for now, and
    /// the saved login isn't used with it (see `LastFMSessionStore.belongs`).
    private static func readOwnKeys(_ keychain: KeychainStore) -> LastFMAPIKeys? {
        do {
            guard let json = try keychain.getString(service: .lastfm, account: Account.ownKeys),
                  let stored = try? JSONDecoder().decode(StoredKeys.self, from: Data(json.utf8)),
                  !stored.apiKey.isEmpty, !stored.sharedSecret.isEmpty
            else { return nil }
            return LastFMAPIKeys(apiKey: stored.apiKey, sharedSecret: stored.sharedSecret, source: .own)
        } catch {
            Log.auth.error("Couldn't read the saved Last.fm key: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private struct StoredKeys: Codable {
        let apiKey: String
        let sharedSecret: String
    }

    private enum Account {
        /// The user's own API key and shared secret, as one JSON item.
        static let ownKeys = "ownAPIKey"
    }
}
