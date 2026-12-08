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
                        HStack(spacing: 5) {
                            Image(systemName: model.musicAuthorized ? "checkmark.circle.fill" : "xmark.circle.fill")
                            Text(model.musicAuthorized ? "Allowed" : "Not allowed")
                        }
                        .foregroundStyle(model.musicAuthorized ? .green : .red)
                    }
                    if !model.musicAuthorized {
                        Button("Allow Apple Music Access") { Task { await model.requestMusicAccess() } }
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
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}
