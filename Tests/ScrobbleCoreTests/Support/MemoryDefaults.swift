import Foundation

/// UserDefaults kept in memory, for tests. A suite made with
/// `UserDefaults(suiteName:)` is written to ~/Library/Preferences by
/// cfprefsd whenever it likes, even after the test removes it, so every run
/// used to leave files there. The typed getters and setters all go through
/// these three methods.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }
}
