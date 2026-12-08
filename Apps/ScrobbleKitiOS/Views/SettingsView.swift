import ScrobbleCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    /// The account screen shown, if any; the Scrobbles tab sets it to open one.
    @Binding var path: [ServiceKind]

    var body: some View {
        @Bindable var model = model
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
                    Toggle("Ignore other devices", isOn: $model.ignoreOtherDevices)
                } header: {
                    Text("Capture")
                } footer: {
                    Text("Skips plays already in your ListenBrainz history, such as ones ScrobbleKit on your Mac sent. Needs ListenBrainz.")
                }

                Section {
                    LabeledContent("Apple Music access") {
                        StateLabel(model.musicAccess.label, isOn: model.musicAuthorized)
                    }
                    if let note = model.musicAccess.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                    MusicAccessButton()

                    LabeledContent("Background App Refresh") {
                        StateLabel(refresh.label, isOn: refresh.isOn, isPaused: refresh.status == .available)
                    }
                    if let note = refresh.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                    // One button serves both: Settings shows them on the same page.
                    if refresh.status == .denied && model.musicAccess != .denied {
                        OpenSettingsButton()
                    }
                } header: {
                    Text("Background")
                } footer: {
                    Text("iPhone apps can't watch Apple Music all the time, so ScrobbleKit catches plays while it's open, when iOS lets it check in the background, and when a “Sync Scrobbles” automation runs. Add one in Shortcuts for when headphones or CarPlay disconnect. ScrobbleKit for Mac can catch the rest.")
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
