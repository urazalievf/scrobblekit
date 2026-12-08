import ScrobbleCore
import SwiftUI

/// The Preferences tabs. The selection is kept in user defaults, so the menu
/// can open Preferences on a given tab (and account).
enum PreferencesTab: String {
    case general, accounts, charts, scrobbles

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
            ChartsPane()
                .tabItem { Label("Charts", systemImage: "chart.bar.xaxis") }
                .tag(PreferencesTab.charts)
            RecentScrobblesView()
                .tabItem { Label("Scrobbles", systemImage: "music.note.list") }
                .tag(PreferencesTab.scrobbles)
        }
        .frame(width: 760, height: 600)
    }
}

private struct GeneralPane: View {
    @Environment(MenuBarController.self) private var controller
    @Environment(\.openURL) private var openURL

    /// Privacy & Security > Automation in System Settings.
    private static let automationSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    var body: some View {
        Form {
            if !controller.musicAutomationAllowed {
                Section {
                    NoticeCard(
                        symbol: "music.note", tint: .orange,
                        title: "ScrobbleKit isn't allowed to control Music",
                        message: "Allow it in System Settings → Privacy & Security → Automation. Until then, a song that's already playing when ScrobbleKit opens isn't scrobbled; songs started after that are."
                    ) {
                        Button("Open Automation Settings…") { openURL(Self.automationSettings) }
                            .controlSize(.small)
                    }
                }
            }
            Section {
                // Bound to the status read back from the system, so showing
                // the pane doesn't register again.
                Toggle("Open ScrobbleKit at login", isOn: Binding(
                    get: { controller.launchesAtLogin },
                    set: { controller.setLaunchesAtLogin($0) }
                ))
                if controller.launchAtLoginNeedsApproval {
                    HStack {
                        Text("Switched off in System Settings → General → Login Items, so ScrobbleKit doesn't open at login yet. Turn it on there.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items…") { controller.openLoginItemsSettings() }
                            .controlSize(.small)
                    }
                }
                if let error = controller.launchAtLoginError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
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
        .onAppear(perform: refresh)
        // Back from System Settings: show what was changed there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        controller.refreshLaunchAtLogin()
        controller.recheckMusicAutomation()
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

/// Last.fm-style charts: from ListenBrainz when it's connected (every
/// device), otherwise from this Mac's plays.
private struct ChartsPane: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        ChartsView(sourceLabel: controller.historySourceLabel, weekNote: controller.recapSentence,
                   refreshID: controller.chartsRefreshID) { range in
            try await controller.history.report(range)
        }
        .task(id: controller.chartsRefreshID) { await controller.refreshRecap() }
    }
}
