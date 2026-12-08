import ScrobbleCore
import SwiftData
import SwiftUI

/// This iPhone's scrobbles, a day at a time, under the sync status and
/// what's playing.
struct ScrobblesTab: View {
    @Environment(AppModel.self) private var model
    /// Opens Settings: nil for the list, or one account.
    let openSettings: (ServiceKind?) -> Void

    var body: some View {
        NavigationStack {
            ScrobbleBrowser {
                Section {
                    StatusCard(openSettings: openSettings)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                if let track = model.nowPlaying {
                    Section("Now Playing") {
                        NowPlayingRow(track: track)
                    }
                }
            } actions: { record in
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
            .animation(.smooth, value: model.nowPlaying?.id)
            .navigationTitle("Scrobbles")
            .refreshable { await model.sync() }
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                StatusDot(summary.level)
                Text(summary.headline)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .contentTransition(.opacity)
                Spacer(minLength: 8)
                if !nothingConnected {
                    Button {
                        Task { await model.sync() }
                    } label: {
                        HStack(spacing: 5) {
                            if model.isSyncing {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text("Sync")
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(model.isSyncing)
                }
            }

            HStack(spacing: 8) {
                ServiceChip(kind: .listenbrainz, status: model.listenbrainzStatus) { openSettings(.listenbrainz) }
                ServiceChip(kind: .lastfm, status: model.lastfmStatus) { openSettings(.lastfm) }
                Spacer(minLength: 4)
                if !nothingConnected {
                    Group {
                        if let lastSync = model.lastSync {
                            Text(lastSync, format: .relative(presentation: .named))
                        } else {
                            Text("Not synced yet")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            if let note = model.musicAccess.note {
                MusicAccessButton(fillsWidth: true)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if nothingConnected {
                Group {
                    // Second to Apple Music access when both are missing.
                    if model.musicAuthorized {
                        connectButton.buttonStyle(.borderedProminent)
                    } else {
                        connectButton.buttonStyle(.bordered)
                    }
                }
                .buttonBorderShape(.capsule)
                Text("Plays are saved on this iPhone until an account is connected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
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
        .animation(.smooth, value: model.musicAccess)
    }

    private var connectButton: some View {
        Button {
            openSettings(.listenbrainz)
        } label: {
            Label("Connect an Account", systemImage: "link")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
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
