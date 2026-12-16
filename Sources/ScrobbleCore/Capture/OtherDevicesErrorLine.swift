import Foundation

/// The line shown when a Recently Played check fails, for both apps: under
/// the Mac's other-devices setting, and in the iPhone's Apple Music settings,
/// where the check is how the app catches plays while it's away.
public enum OtherDevicesErrorLine {
    /// Which app the line is for: when its next check is, and whose plays a
    /// check saves there.
    public enum Retry: Sendable {
        /// The Mac checks every 3 minutes, for plays from other devices.
        case mac
        /// The iPhone checks when the app opens and when iOS allows, for
        /// its own plays while the app was away as well as other devices'.
        case iPhone

        var text: String {
            switch self {
            case .mac: "in 3 minutes"
            case .iPhone: "later"
            }
        }

        var plays: String {
            switch self {
            case .mac: "plays from other devices"
            case .iPhone: "some plays"
            }
        }
    }

    /// What to show for a failed check, or nil for none: a check turned off
    /// meanwhile, or stopped when iOS's time for it ran out (cancelled, which
    /// a request can report as `URLError.cancelled`), is no failure, and an
    /// empty Recently Played list is Apple Music answering, not a failure to
    /// reach it.
    public static func text(for error: Error, retry: Retry) -> String? {
        if error is CancellationError { return nil }
        if let error = error as? URLError, error.code == .cancelled { return nil }
        if let error = error as? RecentPlaysPoller.CheckError, error == .emptyList { return nil }
        if error is RecentPlaysSync.SaveError {
            return "Couldn't save \(retry.plays). Trying again \(retry.text)."
        }
        return "Couldn't reach Apple Music. Trying again \(retry.text)."
    }
}
