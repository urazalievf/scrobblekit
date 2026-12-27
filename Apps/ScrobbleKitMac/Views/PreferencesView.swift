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
                    Notice(
                        symbol: "music.note", tint: .statusAttention,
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
                    StateLine(error, symbol: "exclamationmark.triangle.fill", tint: .statusProblem).font(.caption)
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
/// listed there. It works without ListenBrainz too (for someone with only
/// Last.fm and no iPhone app it's the only way to catch iPhone plays), but
/// then plays ScrobbleKit on iPhone already sent can't be skipped, so the
/// line under it says so.
private struct OtherDevicesSection: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        Section {
            Toggle("Catch plays from my other devices", isOn: Binding(
                get: { controller.catchOtherDevices },
                set: { on in Task { await controller.setCatchOtherDevices(on) } }
            ))
            Text(controller.listenbrainzUser != nil
                 ? "Checks every 3 minutes for plays from your iPhone, iPad and CarPlay."
                 : "Without ListenBrainz, plays your iPhone already sent may count twice.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = controller.otherDevicesError {
                StateLine(error, symbol: "exclamationmark.triangle.fill", tint: .statusProblem).font(.caption)
            }
            if controller.catchOtherDevices {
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
        ChartsView(sourceLabel: controller.historySourceLabel, fromListenBrainz: controller.historyFromListenBrainz, refreshID: controller.chartsRefreshID) { range in
            try await controller.history.report(range)
        }
    }
}
