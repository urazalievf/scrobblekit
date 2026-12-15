import MusicKit
import ScrobbleCore
import SwiftUI

#if DEBUG
extension ScrobblesTab {
    /// `-ScrobbleKitSampleStates YES`: the sample send states (`SamplePlays`)
    /// show against both services, whatever is connected.
    static var demoServices: Set<ServiceKind>? {
        UserDefaults.standard.bool(forKey: SamplePlays.statesArgument) ? Set(ServiceKind.allCases) : nil
    }
}

extension StatusCard.Shown {
    /// `-ScrobbleKitStatusDemo ok|seconds|busy|failed`: the card in a made-up
    /// state, short or long, for checking that it keeps its size.
    static func demo(_ name: String?) -> Self? {
        let connected = AccountStatus(tone: .good, text: "Working")
        return switch name {
        case "ok":
            Self(summary: StatusSummary(level: .good, headline: "All caught up"), listenbrainz: connected, lastfm: connected,
                 nothingConnected: false, lastSync: Date().addingTimeInterval(-60), isSyncing: false, failuresLead: false,
                 musicAccess: .authorized)
        case "seconds":
            Self(summary: StatusSummary(level: .good, headline: "All caught up"), listenbrainz: connected, lastfm: connected,
                 nothingConnected: false, lastSync: Date().addingTimeInterval(-45), isSyncing: false, failuresLead: false,
                 musicAccess: .authorized)
        case "busy":
            Self(summary: StatusSummary(level: .attention, headline: "12,345 scrobbles waiting"), listenbrainz: connected,
                 lastfm: AccountStatus(tone: .attention, text: "Retrying"), nothingConnected: false, lastSync: nil,
                 isSyncing: true, failuresLead: false, musicAccess: .authorized)
        case "failed":
            Self(summary: StatusSummary(level: .problem, headline: "12,345 scrobbles failed"),
                 listenbrainz: AccountStatus(tone: .problem, text: "Token no longer valid"),
                 lastfm: AccountStatus(tone: .problem, text: "Key refused"), nothingConnected: false,
                 lastSync: Date().addingTimeInterval(-59 * 60), isSyncing: false, failuresLead: true, musicAccess: .authorized)
        default:
            nil
        }
    }
}
#endif
