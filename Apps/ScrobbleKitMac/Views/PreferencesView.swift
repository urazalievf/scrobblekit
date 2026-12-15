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
                        message: "Without it, a song already playing when ScrobbleKit opens isn't scrobbled."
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
                        Text("Turned off in System Settings → Login Items.")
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
/// listed there. Off and disabled without ListenBrainz: its history is how
/// plays another device already sent are skipped, so without it they would
/// be sent twice.
private struct OtherDevicesSection: View {
    @Environment(MenuBarController.self) private var controller

    private var listenbrainzConnected: Bool { controller.listenbrainzUser != nil }
    private var isOn: Bool { controller.catchOtherDevices && listenbrainzConnected }

    var body: some View {
        Section {
            Toggle("Catch plays from my other devices", isOn: Binding(
                get: { isOn },
                set: { on in Task { await controller.setCatchOtherDevices(on) } }
            ))
            .disabled(!listenbrainzConnected)
            Text(listenbrainzConnected
                 ? "Every 3 minutes, adds plays from your iPhone, iPad and CarPlay that no device sent."
                 : "Needs ListenBrainz to skip plays your other devices sent.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = controller.otherDevicesError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if isOn {
                LabeledContent("Last checked") {
                    if let last = controller.lastOtherDevicesCheck {
                        Text(last, format: .relative(presentation: .named))
                            .monospacedDigit()
                    } else {
                        Text("Not yet")
                    }
                }
                if let report = controller.captureReport, let percent = report.percent {
                    LabeledContent("Recently Played listed") {
                        Text("\(report.listed.formatted()) of \(report.total.formatted()) Mac plays · \(percent)%")
                            .monospacedDigit()
                    }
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
        ChartsView(sourceLabel: controller.historySourceLabel, refreshID: controller.chartsRefreshID) { range in
            try await controller.history.report(range)
        }
    }
}
