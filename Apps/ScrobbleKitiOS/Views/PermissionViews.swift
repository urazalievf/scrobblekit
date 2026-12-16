import MusicKit
import ScrobbleCore
import SwiftUI
import UIKit

/// What Apple Music access means for capture, in the words the status card,
/// Settings and onboarding use.
extension MusicAuthorization.Status {
    /// The status card's headline, or nil when access is allowed. The
    /// state only: the button under it asks.
    var headline: String? {
        switch self {
        case .authorized: nil
        case .denied: MusicAccessCopy.off
        case .restricted: MusicAccessCopy.restricted
        default: MusicAccessCopy.notAllowedYet
        }
    }

    /// Short text for a settings row.
    var label: String {
        switch self {
        case .authorized: "Allowed"
        case .restricted: "Restricted"
        default: "Not allowed"
        }
    }

    /// What's wrong and what to do, or nil when access is allowed.
    var note: String? {
        switch self {
        case .authorized: nil
        case .denied:
            "Turn on Media & Apple Music for ScrobbleKit in Settings."
        case .restricted:
            "Screen Time or a device profile blocks it. Ask whoever manages this iPhone to allow it."
        default:
            "ScrobbleKit can't see what you play until you allow it."
        }
    }
}

/// Asks for Apple Music access while iOS still can, or opens Settings once
/// it was turned down: iOS shows its prompt only once, so asking again does
/// nothing. Shows nothing when access is allowed or restricted.
struct MusicAccessButton: View {
    @Environment(AppModel.self) private var model
    var allowTitle = "Allow Apple Music Access"
    var fillsWidth = false

    var body: some View {
        switch model.musicAccess {
        case .notDetermined:
            Button {
                Task { await model.requestMusicAccess() }
            } label: {
                Text(allowTitle).frame(maxWidth: fillsWidth ? .infinity : nil)
            }
        case .denied:
            OpenSettingsButton(fillsWidth: fillsWidth)
        default:
            EmptyView()
        }
    }
}

/// Opens ScrobbleKit's page in the Settings app, where Media & Apple Music
/// and Background App Refresh are switched on.
struct OpenSettingsButton: View {
    @Environment(\.openURL) private var openURL
    var fillsWidth = false

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            Text("Open Settings").frame(maxWidth: fillsWidth ? .infinity : nil)
        }
    }
}

/// Background App Refresh, as Settings shows it. Low Power Mode comes
/// before "off": iOS can report refresh as denied while it's on, and then
/// the switch in Settings isn't what to change.
struct BackgroundRefreshState: Equatable {
    let status: UIBackgroundRefreshStatus
    let lowPowerMode: Bool

    var isOn: Bool { status == .available && !lowPowerMode }
    var isPaused: Bool { lowPowerMode && status != .restricted }
    /// Off by the user's choice: the switch in Settings turns it back on.
    var isSwitchedOff: Bool { status == .denied && !lowPowerMode }

    var label: String {
        if status == .restricted { return "Restricted" }
        if lowPowerMode { return "Paused" }
        return status == .denied ? "Off" : "On"
    }

    /// What's wrong and what to do, or nil when background checks can run.
    var note: String? {
        if status == .restricted {
            return "Screen Time or a device profile blocks it. Ask whoever manages this iPhone to allow it."
        }
        if lowPowerMode {
            return "Paused while Low Power Mode is on."
        }
        if status == .denied {
            return "Turn on Background App Refresh for ScrobbleKit in Settings."
        }
        return nil
    }
}
