import ScrobbleCore
import SwiftUI

/// The Preferences tabs. The selection is kept in user defaults, so the menu
/// can open Preferences on a given tab (and account).
enum PreferencesTab: String {
    case general, accounts, week, scrobbles

    static let storageKey = "preferencesTab"
    static let accountStorageKey = "preferencesAccount"
}

struct PreferencesView: View {
    @AppStorage(PreferencesTab.storageKey) private var tab: PreferencesTab = .general

    var body: some View {
        TabView(selection: $tab) {
            GeneralPane()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(PreferencesTab.general)
            AccountsPane()
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
                .tag(PreferencesTab.accounts)
            WeekPane()
                .tabItem { Label("This Week", systemImage: "chart.bar") }
                .tag(PreferencesTab.week)
            RecentScrobblesView()
                .tabItem { Label("Scrobbles", systemImage: "list.bullet.rectangle") }
                .tag(PreferencesTab.scrobbles)
        }
        .frame(width: 700, height: 580)
    }
}

private struct GeneralPane: View {
    @Environment(MenuBarController.self) private var controller
    @State private var launchAtLogin = false

    var body: some View {
        Form {
            Section {
                Toggle("Open ScrobbleKit at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in controller.launchesAtLogin = newValue }
            }
            OtherDevicesSection()
            Section("When a track counts") {
                Text("A track is scrobbled once it has played for half its length or 4 minutes, whichever comes first. Tracks of 30 seconds or less are never scrobbled. Every scrobble goes to ListenBrainz and Last.fm, whichever are connected; ListenBrainz also gets how long the track actually played.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Version", value: Self.version)
                Link("ScrobbleKit on GitHub", destination: URL(string: "https://github.com/urazalievf/scrobblekit")!)
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = controller.launchesAtLogin }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// "Catch plays from my other devices": the Mac reads the account's Recently
/// Played every few minutes, and says how much of its own listening Apple
/// listed there.
private struct OtherDevicesSection: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        Section {
            Toggle("Catch plays from my other devices", isOn: Binding(
                get: { controller.catchOtherDevices },
                set: { on in Task { await controller.setCatchOtherDevices(on) } }
            ))
            Text("Every 3 minutes while this Mac is awake, ScrobbleKit reads your Apple Music account's Recently Played, which includes your iPhone, iPad and CarPlay, and scrobbles what no device has sent yet. Times are estimated to within a few minutes, and a song replayed between checks counts once. Plays already in your ListenBrainz history, such as ones ScrobbleKit on iPhone sent, are skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = controller.otherDevicesError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if controller.catchOtherDevices {
                LabeledContent("Last checked") {
                    if let last = controller.lastOtherDevicesCheck {
                        Text(last, format: .relative(presentation: .named))
                    } else {
                        Text("Not yet")
                    }
                }
                if let report = controller.captureReport, let percent = report.percent {
                    LabeledContent("Recently Played listed") {
                        Text("\(report.listed) of \(report.total) of this Mac's plays (\(percent)%)")
                            .monospacedDigit()
                    }
                    Text("Of the plays this Mac caught exactly in the last 7 days, the share Apple's Recently Played also listed: a measured figure for how much Recently Played–based capture (ScrobbleKit on iPhone, or this check) picks up.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Other devices")
        }
        .onAppear { controller.refreshCaptureReport() }
    }
}

private struct WeekPane: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        Form {
            Section {
                RecapView(summary: controller.recap, sentence: controller.recapSentence,
                          sourceLabel: controller.historySourceLabel, isLoading: controller.isLoadingRecap)
                    .padding(.vertical, 4)
            } footer: {
                HStack {
                    Text("Ask Siri “What did I listen to in ScrobbleKit” or “My top artists in ScrobbleKit”.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { Task { await controller.refreshRecap() } }
                        .disabled(controller.isLoadingRecap)
                }
            }
        }
        .formStyle(.grouped)
        .task { await controller.refreshRecap() }
    }
}
