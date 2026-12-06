import Foundation

/// ListenBrainz uses a pasted user token (listenbrainz.org/settings). It's
/// validated before anything is stored; the token and user name are kept in
/// the Keychain.
public struct ListenBrainzAuth: Sendable {
    private let client: ListenBrainzClient
    private let keychain: KeychainStore

    public init(client: ListenBrainzClient = ListenBrainzClient(), keychain: KeychainStore = KeychainStore()) {
        self.client = client
        self.keychain = keychain
    }

    /// Validates and stores the token. Throws `ListenBrainzError.invalidToken`
    /// when ListenBrainz rejects it (or nothing was pasted). Returns the user
    /// name.
    @discardableResult
    public func connect(token rawToken: String) async throws -> String {
        let token = Self.normalizedToken(rawToken)
        guard !token.isEmpty else { throw ListenBrainzError.invalidToken }
        guard let username = try await client.validateToken(token) else {
            throw ListenBrainzError.invalidToken
        }
        try keychain.setString(token, service: .listenbrainz, account: Account.token)
        try keychain.setString(username, service: .listenbrainz, account: Account.username)
        Log.auth.info("Connected ListenBrainz as \(username, privacy: .public)")
        return username
    }

    /// ListenBrainz user tokens are UUIDs. When the pasted text contains one
    /// (with "Token " in front, in quotes, inside a sentence), that is the
    /// token; otherwise the text is used trimmed.
    public static func normalizedToken(_ raw: String) -> String {
        let pattern = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
        if let range = raw.range(of: pattern, options: .regularExpression) {
            return String(raw[range])
        }
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’")))
        if token.lowercased().hasPrefix("token") {
            token = String(token.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
        }
        return token
    }

    public var token: String? { try? keychain.getString(service: .listenbrainz, account: Account.token) }
    public var username: String? { try? keychain.getString(service: .listenbrainz, account: Account.username) }

    public func disconnect() {
        try? keychain.delete(service: .listenbrainz, account: Account.token)
        try? keychain.delete(service: .listenbrainz, account: Account.username)
    }

    private enum Account {
        static let token = "token"
        static let username = "username"
    }
}
