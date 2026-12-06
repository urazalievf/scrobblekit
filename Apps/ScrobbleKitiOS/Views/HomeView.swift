import ScrobbleCore
import SwiftData
import SwiftUI

/// Which Settings screen the sheet opens on: the list, or one account.
struct SettingsSheet: Identifiable {
    var account: ServiceKind?
    var id: String { account?.rawValue ?? "settings" }
}

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Query private var records: [ScrobbleRecord]
    @State private var settingsSheet: SettingsSheet?

    init() {
        var descriptor = FetchDescriptor<ScrobbleRecord>(sortBy: [SortDescriptor(\.listenedAt, order: .reverse)])
        descriptor.fetchLimit = 100
        _records = Query(descriptor)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    StatusCard { settingsSheet = SettingsSheet(account: $0) }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                if let track = model.nowPlaying {
                    Section("Now Playing") {
                        NowPlayingRow(track: track)
                    }
                }

                if !records.isEmpty || model.listenbrainzUser != nil {
                    Section {
                        RecapView(summary: model.recap, sentence: model.recapSentence,
                                  sourceLabel: model.historySourceLabel, isLoading: model.isLoadingRecap)
                            .padding(.vertical, 4)
                    }
                }

                Section {
                    if records.isEmpty {
                        ContentUnavailableView(
                            "No Scrobbles Yet", systemImage: "waveform",
                            description: Text("Play something in Apple Music. Plays show up here once they count.")
                        )
                    } else {
                        ForEach(records) { record in
                            ScrobbleRowView(record: record, artworkSize: 42)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) { model.delete(record) } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    if !record.isFullySent {
                                        Button { model.retry(record) } label: {
                                            Label("Retry", systemImage: "arrow.clockwise")
                                        }
                                        .tint(.blue)
                                    }
                                }
                        }
                    }
                } header: {
                    Text("Recent Scrobbles")
                } footer: {
                    Text("iPhone apps can't watch Apple Music all the time. ScrobbleKit catches plays while it's open, when iOS lets it check in the background, and whenever your Sync Scrobbles automations run. Expect roughly 85–95% of plays; ScrobbleKit for Mac can cover the rest.")
                }
            }
            .listStyle(.insetGrouped)
            .animation(.smooth, value: records.map(\.id))
            .animation(.smooth, value: model.nowPlaying?.id)
            .navigationTitle("ScrobbleKit")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settingsSheet = SettingsSheet() } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .refreshable {
                await model.sync()
                await model.refreshRecap()
            }
            .task { await model.refreshRecap() }
            .sheet(item: $settingsSheet) { sheet in
                SettingsView(account: sheet.account)
            }
            #if DEBUG
            // `-ScrobbleKitOpen settings|listenbrainz|lastfm` opens that screen
            // at launch, for screenshots and UI checks.
            .task {
                if let open = UserDefaults.standard.string(forKey: "ScrobbleKitOpen") {
                    settingsSheet = SettingsSheet(account: ServiceKind(rawValue: open))
                }
            }
            #endif
        }
    }
}

private struct StatusCard: View {
    @Environment(AppModel.self) private var model
    /// Opens Settings: nil for the list, or one account.
    let openSettings: (ServiceKind?) -> Void

    var body: some View {
        let summary = model.summary
        let nothingConnected = model.lastfmUser == nil && model.listenbrainzUser == nil
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                StatusDot(summary.level)
                Text(summary.headline)
                    .font(.headline)
                    .contentTransition(.opacity)
                Spacer()
            }

            HStack(spacing: 8) {
                ServiceChip(kind: .listenbrainz, status: model.listenbrainzStatus) { openSettings(.listenbrainz) }
                ServiceChip(kind: .lastfm, status: model.lastfmStatus) { openSettings(.lastfm) }
            }

            if nothingConnected {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Plays are saved on this iPhone. Connect an account to send them.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        openSettings(.listenbrainz)
                    } label: {
                        Label("Connect an Account", systemImage: "link")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    if let lastSync = model.lastSync {
                        (Text("Synced ") + Text(lastSync, style: .relative) + Text(" ago"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Not synced yet").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await model.sync() }
                    } label: {
                        HStack(spacing: 6) {
                            if model.isSyncing {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text("Sync Now")
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(model.isSyncing)
                }
            }
        }
        .padding(18)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.background.secondary)
                .overlay(alignment: .topTrailing) {
                    LinearGradient(colors: [summary.level.color.opacity(0.25), .clear],
                                   startPoint: .topTrailing, endPoint: .bottomLeading)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
        }
        .animation(.smooth, value: summary)
        .animation(.smooth, value: nothingConnected)
    }
}

/// A service in the status card: its tile, name and a coloured dot. Tapping
/// it opens the account.
private struct ServiceChip: View {
    let kind: ServiceKind
    let status: AccountStatus
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ServiceIcon(kind, size: 18)
                Text(kind.name).font(.caption.weight(.semibold))
                Circle()
                    .fill(status.tone.color)
                    .frame(width: 7, height: 7)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.7), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(kind.name): \(status.text)"))
        .accessibilityHint(Text("Opens the \(kind.name) account"))
    }
}

private struct NowPlayingRow: View {
    @Environment(AppModel.self) private var model
    let track: PlayingTrack

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(releaseMBID: model.nowPlayingReleaseMBID, size: 56)
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.headline).lineLimit(1)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Group {
                    if model.nowPlayingScrobbled {
                        Label("Scrobbled", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if track.isPodcast {
                        Label("Podcasts aren't scrobbled", systemImage: "mic").foregroundStyle(.secondary)
                    } else if model.isPlaying {
                        Label("Listening", systemImage: "waveform")
                            .symbolEffect(.variableColor.iterative, isActive: true)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Paused", systemImage: "pause.fill").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }
}
