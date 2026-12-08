#if DEBUG
import AppKit
import ScrobbleCore
import Security
import SwiftUI

/// Debug builds only. `-ScrobbleKitPreview YES` runs the app on an in-memory
/// database and Keychain, without watching Music or sending anything, and
/// opens Preferences. For screenshots of the account screens:
///
///     -preferencesTab accounts -preferencesAccount lastfm   which pane to show
///     -ScrobbleKitPreviewListenBrainz <user>   ListenBrainz connected
///     -ScrobbleKitPreviewLastFM <user>         Last.fm with the user's own key, logged in
///     -ScrobbleKitPreviewLastFMKey YES         Last.fm with the user's own key, not logged in
///     -ScrobbleKitSamplePlays YES              four weeks of made-up plays (Scrobbles, Charts)
///     -ScrobbleKitSnapshot <name>              save the Preferences window as <name>.png in
///                                              the app's temporary folder (it's sandboxed), then quit
enum PreviewMode {
    static let isOn = UserDefaults.standard.bool(forKey: "ScrobbleKitPreview")

    /// Settings the app and its queue, Recently Played poller and capture
    /// check keep (such as a refused key or "Catch plays from my other
    /// devices"), apart from the real app's and emptied at each launch.
    /// Call it once: each call empties it again.
    static func defaults() -> UserDefaults {
        let name = "ScrobbleKitPreview"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// An in-memory Keychain, seeded from the launch arguments.
    static func keychain() -> KeychainStore {
        let store = KeychainStore(backend: PreviewKeychain())
        let defaults = UserDefaults.standard
        if let user = defaults.string(forKey: "ScrobbleKitPreviewListenBrainz") {
            try? store.setString("00000000-0000-4000-8000-000000000000", service: .listenbrainz, account: "token")
            try? store.setString(user, service: .listenbrainz, account: "username")
        }
        let lastfmUser = defaults.string(forKey: "ScrobbleKitPreviewLastFM")
        let apiKey = "0123456789abcdef0123456789ab3f7c"
        if lastfmUser != nil || defaults.bool(forKey: "ScrobbleKitPreviewLastFMKey") {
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

    /// Saves the Preferences window once it has had time to draw.
    @MainActor
    static func scheduleSnapshot() {
        guard let name = UserDefaults.standard.string(forKey: "ScrobbleKitSnapshot") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".png")
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 }),
               let view = window.contentView?.superview,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                print("Snapshot: \(url.path)")
            } else {
                print("Snapshot: no Preferences window among \(NSApp.windows.map(\.frame))")
            }
            NSApp.terminate(nil)
        }
    }
}

/// Opens Preferences at launch. It sits on the menu bar icon, the only view
/// SwiftUI draws at launch, because `openSettings` is the only way in.
struct PreviewOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.task {
            guard PreviewMode.isOn else { return }
            NSApp.activate()
            openSettings()
            PreviewMode.scheduleSnapshot()
        }
    }
}

/// Generic-password items in a dictionary, for the preview only.
private final class PreviewKeychain: KeychainBackend, @unchecked Sendable {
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
