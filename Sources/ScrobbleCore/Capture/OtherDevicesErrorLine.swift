import Foundation

/// The line under the other-devices setting when a Recently Played check
/// fails, for both apps.
public enum OtherDevicesErrorLine {
    /// When the next check is, in the line's words.
    public enum Retry: Sendable {
        /// The Mac checks every 3 minutes.
        case mac
        /// The iPhone checks when the app opens and when iOS allows.
        case iPhone

        var text: String {
            switch self {
            case .mac: "in 3 minutes"
            case .iPhone: "later"
            }
        }
    }

    /// What to show for a failed check, or nil for none: a check turned off
    /// meanwhile (cancelled) is no failure, and an empty Recently Played list
    /// is Apple Music answering, not a failure to reach it.
    public static func text(for error: Error, retry: Retry) -> String? {
        if error is CancellationError { return nil }
        if let error = error as? RecentPlaysPoller.CheckError, error == .emptyList { return nil }
        if error is RecentPlaysSync.SaveError {
            return "Couldn't save plays from other devices. Trying again \(retry.text)."
        }
        return "Couldn't reach Apple Music. Trying again \(retry.text)."
    }
}
