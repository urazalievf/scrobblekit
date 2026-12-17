#if DEBUG
import Foundation
import Security

/// Debug builds only: the Keychain of a preview run (`-ScrobbleKitPreview YES`
/// on either app), kept in memory. It starts empty, never touches the real
/// Keychain, and holds only the made-up logins the launch arguments ask for:
///
///     -ScrobbleKitPreviewListenBrainz <name>   ListenBrainz connected as <name>
///     -ScrobbleKitPreviewLastFM <name>         Last.fm with a key of the user's own, logged in as <name>
///     -ScrobbleKitPreviewLastFMKey YES         Last.fm with a key of the user's own, not logged in
///
/// The token, key, shared secret and session are made up as well, and a
/// preview run sends nothing with them.
public enum PreviewKeychain {
    public static let listenBrainzArgument = "ScrobbleKitPreviewListenBrainz"
    public static let lastfmArgument = "ScrobbleKitPreviewLastFM"
    public static let lastfmKeyArgument = "ScrobbleKitPreviewLastFMKey"

    /// Seeded from the launch arguments.
    public static func fromLaunchArguments(_ arguments: UserDefaults = .standard) -> KeychainStore {
        make(listenBrainzUser: arguments.string(forKey: listenBrainzArgument),
             lastfmUser: arguments.string(forKey: lastfmArgument),
             lastfmKey: arguments.bool(forKey: lastfmKeyArgument))
    }

    public static func make(listenBrainzUser: String?, lastfmUser: String?, lastfmKey: Bool) -> KeychainStore {
        let store = KeychainStore(backend: MemoryKeychainBackend())
        if let listenBrainzUser {
            try? store.setString("00000000-0000-4000-8000-000000000000", service: .listenbrainz, account: "token")
            try? store.setString(listenBrainzUser, service: .listenbrainz, account: "username")
        }
        let apiKey = "0123456789abcdef0123456789ab3f7c"
        if lastfmUser != nil || lastfmKey {
            try? store.setString(#"{"apiKey":"\#(apiKey)","sharedSecret":"fedcba9876543210fedcba9876543210"}"#,
                                 service: .lastfm, account: "ownAPIKey")
        }
        if let lastfmUser {
            try? store.setString("preview-session", service: .lastfm, account: "sessionKey")
            try? store.setString(lastfmUser, service: .lastfm, account: "username")
            try? store.setString(apiKey, service: .lastfm, account: "sessionAPIKey")
        }
        return store
    }
}

/// Generic-password items in a dictionary, for preview runs only.
final class MemoryKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    private static func key(_ query: [String: Any]) -> String? {
        guard let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String
        else { return nil }
        return service + "/" + account
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        guard let key = Self.key(attributes), let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        return lock.withLock {
            guard items[key] == nil else { return errSecDuplicateItem }
            items[key] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        guard let key = Self.key(query) else { return (errSecParam, nil) }
        return lock.withLock {
            guard let data = items[key] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as NSData)
        }
    }

    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus {
        guard let key = Self.key(query), let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        return lock.withLock {
            guard items[key] != nil else { return errSecItemNotFound }
            items[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        guard let key = Self.key(query) else { return errSecParam }
        return lock.withLock { items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess }
    }
}
#endif
