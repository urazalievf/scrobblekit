import ScrobbleCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    /// The account screen shown, if any; the Scrobbles tab sets it to open one.
    @Binding var path: [ServiceKind]

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    NavigationLink(value: ServiceKind.listenbrainz) {
                        AccountSummaryRow(kind: .listenbrainz, user: model.listenbrainzUser, status: model.listenbrainzStatus)
                    }
                    NavigationLink(value: ServiceKind.lastfm) {
                        AccountSummaryRow(kind: .lastfm, user: model.lastfmUser, status: model.lastfmStatus)
                    }
                } header: {
                    Text("Accounts")
                } footer: {
                    Text("Every play goes to each connected account.")
                }

                Section {
                    // ListenBrainz's history is how plays another device sent
                    // are recognised; without it the switch can do nothing.
                    Toggle("Ignore other devices", isOn: Binding(
                        get: { model.ignoreOtherDevices && listenbrainzConnected },
                        set: { model.ignoreOtherDevices = $0 }
                    ))
                    .disabled(!listenbrainzConnected)
                    if model.listenbrainzUnreachable && model.ignoreOtherDevices && listenbrainzConnected {
                        Text(RecentPlaysSync.listenbrainzUnreachableNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Capture")
                } footer: {
                    Text(listenbrainzConnected
                         ? "Skips plays your other devices already sent to ListenBrainz."
                         : "Needs ListenBrainz to skip plays your other devices sent.")
                }

                Section("Apple Music") {
                    LabeledContent("Access") {
                        StateLabel(model.musicAccess.label, isOn: model.musicAuthorized)
                    }
                    if let note = model.musicAccess.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                    // Recently Played is how plays are caught while the app
                    // is away, whatever "Ignore other devices" is set to.
                    if let error = model.recentlyPlayedError {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                    }
                    MusicAccessButton()
                }

                Section {
                    LabeledContent("Background App Refresh") {
                        StateLabel(refresh.label, isOn: refresh.isOn, isPaused: refresh.isPaused)
                    }
                    if let note = refresh.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                    if refresh.isSwitchedOff {
                        OpenSettingsButton()
                    }
                } header: {
                    Text("Background")
                } footer: {
                    Text("Add a “Sync Scrobbles” automation in Shortcuts to catch more plays.")
                }

                Section {
                    LabeledContent("Version", value: Self.version)
                    Link("ScrobbleKit on GitHub", destination: URL(string: "https://github.com/urazalievf/scrobblekit")!)
                    Link("Privacy Policy", destination: URL(string: "https://github.com/urazalievf/scrobblekit/blob/main/PRIVACY.md")!)
                }
            }
            .accountDestinations()
            .navigationTitle("Settings")
            .animation(.smooth, value: model.musicAccess)
            .animation(.smooth, value: refresh)
        }
    }

    private var listenbrainzConnected: Bool { model.listenbrainzUser != nil }

    private var refresh: BackgroundRefreshState {
        BackgroundRefreshState(status: model.backgroundRefresh, lowPowerMode: model.lowPowerMode)
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// A green tick when something is on; orange when it's only paused, red
/// when it's off.
private struct StateLabel: View {
    let text: String
    let isOn: Bool
    let isPaused: Bool

    init(_ text: String, isOn: Bool, isPaused: Bool = false) {
        self.text = text
        self.isOn = isOn
        self.isPaused = isPaused
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: isOn ? "checkmark.circle.fill" : isPaused ? "pause.circle.fill" : "xmark.circle.fill")
            Text(text)
        }
        .foregroundStyle(isOn ? .green : isPaused ? .orange : .red)
    }
}
