import ScrobbleCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: [ServiceKind]

    /// `account` opens straight to that account's screen.
    init(account: ServiceKind? = nil) {
        _path = State(initialValue: account.map { [$0] } ?? [])
    }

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
                    Text("Every play goes to each connected account. ListenBrainz alone is a complete setup.")
                }

                Section {
                    Toggle("Ignore other devices", isOn: $model.ignoreOtherDevices)
                } header: {
                    Text("Capture")
                } footer: {
                    Text("Recently Played covers every device on your Apple ID and doesn't say which one played a song. With this on, a play that already appears in your ListenBrainz history (for example because ScrobbleKit on your Mac sent it) is skipped. This check needs ListenBrainz connected. Plays from devices that don't scrobble, like a HomePod, are still picked up.")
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
                    Text("For better coverage, add personal automations in Shortcuts that run “Sync Scrobbles” without asking: when your headphones disconnect (Bluetooth), when CarPlay disconnects, and once late at night (Time of Day). Turn off “Ask Before Running” for each. With ScrobbleKit for Mac running and “Catch plays from my other devices” on, your iPhone's plays are covered without any of this.")
                }

                Section {
                    LabeledContent("Version", value: Self.version)
                    Link("ScrobbleKit on GitHub", destination: URL(string: "https://github.com/urazalievf/scrobblekit")!)
                    Link("Privacy Policy", destination: URL(string: "https://github.com/urazalievf/scrobblekit/blob/main/PRIVACY.md")!)
                }
            }
            .accountDestinations()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}
