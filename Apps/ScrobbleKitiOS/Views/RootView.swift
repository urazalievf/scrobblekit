import ScrobbleCore
import SwiftUI

/// The app's tabs: this iPhone's scrobbles by day, charts, and settings.
struct RootView: View {
    enum Tab: String {
        case scrobbles, charts, settings
    }

    @AppStorage("rootTab") private var tab: Tab = .scrobbles
    @State private var settingsPath: [ServiceKind] = []

    var body: some View {
        TabView(selection: $tab) {
            ScrobblesTab { open($0) }
                .tabItem { Label("Scrobbles", systemImage: "music.note.list") }
                .tag(Tab.scrobbles)
            ChartsTab()
                .tabItem { Label("Charts", systemImage: "chart.bar.xaxis") }
                .tag(Tab.charts)
            SettingsView(path: $settingsPath)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        #if DEBUG
        // `-ScrobbleKitOpen scrobbles|charts|settings|listenbrainz|lastfm`
        // opens that screen at launch, for screenshots and UI checks.
        .task {
            guard let target = UserDefaults.standard.string(forKey: "ScrobbleKitOpen") else { return }
            if let screen = Tab(rawValue: target) {
                tab = screen
            } else if let account = ServiceKind(rawValue: target) {
                open(account)
            }
        }
        #endif
    }

    /// Opens Settings, on one account when given.
    private func open(_ account: ServiceKind?) {
        settingsPath = account.map { [$0] } ?? []
        tab = .settings
    }
}

/// Last.fm-style charts: a period at a time, from ListenBrainz when it's
/// connected (every device), otherwise from this iPhone's plays.
struct ChartsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ChartsView(sourceLabel: model.historySourceLabel, weekNote: model.recapSentence, refreshID: refreshID) { range in
                try await model.history.report(range)
            }
            .navigationTitle("Charts")
            .task { await model.refreshRecap() }
        }
    }

    /// Changes after a sync, or when ListenBrainz is connected or removed.
    private var refreshID: Int {
        var hasher = Hasher()
        hasher.combine(model.lastSync)
        hasher.combine(model.listenbrainzUser)
        return hasher.finalize()
    }
}
