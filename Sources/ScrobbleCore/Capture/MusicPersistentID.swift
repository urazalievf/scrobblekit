import Foundation

/// Music.app names a track's persistent ID two ways: its playerInfo
/// notification sends a signed 64-bit number, and AppleScript's
/// `persistent ID` is the same 64 bits as 16 hex digits. Both become one
/// track ID, so the launch-time read and the next notification agree.
public enum MusicPersistentID {
    public static func key(number: Int64) -> String? {
        number == 0 ? nil : "pid:\(number)"
    }

    public static func key(hex: String) -> String? {
        let digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.count <= 16, let bits = UInt64(digits, radix: 16) else { return nil }
        return key(number: Int64(bitPattern: bits))
    }
}
