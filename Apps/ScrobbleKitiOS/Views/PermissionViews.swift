import MusicKit
import SwiftUI
import UIKit

/// What Apple Music access means for capture, in the words the status card,
/// Settings and onboarding use.
extension MusicAuthorization.Status {
    /// The status card's headline, or nil when access is allowed.
    var headline: String? {
        switch self {
        case .authorized: nil
        case .denied: "Apple Music access is off"
        case .restricted: "Apple Music access is restricted"
        default: "Allow Apple Music access"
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
            "iOS won't ask again. In Settings, turn on Media & Apple Music for ScrobbleKit."
        case .restricted:
            "Screen Time or a device profile restricts Apple Music access on this iPhone, so ScrobbleKit can't ask for it. Whoever manages this iPhone can allow it."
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
            return "Screen Time or a device profile turned off Background App Refresh on this iPhone, so iOS won't run ScrobbleKit's background checks."
        }
        if lowPowerMode {
            return "Low Power Mode is on, so iOS pauses background checks until it's off."
        }
        if status == .denied {
            return "iOS won't run ScrobbleKit's background checks. In Settings, turn on Background App Refresh for ScrobbleKit, and under General › Background App Refresh if it's off there."
        }
        return nil
    }
}
