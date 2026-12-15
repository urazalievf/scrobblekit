import MusicKit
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
                // Only plays a send failed on: one just waiting for its turn,
                // or for a service that isn't connected, has nothing to retry.
                if record.canRetry(for: model.connectedServices) {
                    Button { model.retry(record) } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .tint(.blue)
                }
            }
            .environment(\.connectedServices, model.connectedServices)
            .animation(.smooth, value: model.nowPlaying?.id)
            .navigationTitle("Scrobbles")
            .refreshable { await model.sync() }
        }
    }
}

private struct StatusCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Opens Settings: nil for the list, or one account.
    let openSettings: (ServiceKind?) -> Void

    /// What the card shows.
    struct Shown: Equatable {
        var summary: StatusSummary
        var listenbrainz: AccountStatus
        var lastfm: AccountStatus
        var nothingConnected: Bool
        var lastSync: Date?
        var isSyncing: Bool
        var failuresLead: Bool
        var musicAccess: MusicAuthorization.Status
    }

    private var shown: Shown {
        #if DEBUG
        if let demo = Shown.demo(UserDefaults.standard.string(forKey: "ScrobbleKitStatusDemo")) { return demo }
        #endif
        return Shown(
            summary: model.summary, listenbrainz: model.listenbrainzStatus, lastfm: model.lastfmStatus,
            nothingConnected: model.lastfmUser == nil && model.listenbrainzUser == nil,
            lastSync: model.lastSync, isSyncing: model.isSyncing, failuresLead: model.failuresLead,
            musicAccess: model.musicAccess
        )
    }

    private var nothingConnected: Bool { shown.nothingConnected }

    var body: some View {
        let shown = self.shown
        let summary = shown.summary
        // Two fixed rows: the state and Sync, then the services and when it
        // last synced. Nothing in them changes size as numbers and times
        // change. At accessibility text sizes they stack, decided by the text
        // size alone.
        let stacks = dynamicTypeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 12) {
            if stacks {
                headline(summary)
                if !nothingConnected { syncButton }
            } else {
                HStack(spacing: 10) {
                    headline(summary)
                    Spacer(minLength: 8)
                    if !nothingConnected { syncButton }
                }
            }

            if stacks {
                VStack(alignment: .leading, spacing: 8) {
                    chips
                    if !nothingConnected { lastSyncText }
                }
            } else {
                HStack(spacing: 8) {
                    chips
                    Spacer(minLength: 4)
                    if !nothingConnected { lastSyncSlot }
                }
            }

            if shown.musicAccess != .authorized {
                MusicAccessButton(fillsWidth: true)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                // Asking needs no words; once turned down, say where to allow it.
                if shown.musicAccess != .notDetermined, let note = shown.musicAccess.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if nothingConnected {
                Group {
                    // Second to Apple Music access when both are missing.
                    if shown.musicAccess == .authorized {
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
        .animation(.smooth, value: shown)
    }

    private func headline(_ summary: StatusSummary) -> some View {
        let font = Font.subheadline.weight(.semibold)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            // As tall as a line of the headline, so the dot stays on its
            // first line when it wraps.
            Text(verbatim: " ").font(font).hidden()
                .frame(width: 9)
                .overlay { StatusDot(summary.level) }
            Text(summary.headline)
                .font(font)
                .monospacedDigit()
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.numericText())
        }
    }

    /// Sync, or Retry when failed plays are the headline: they can be on any
    /// day, so the list's swipe actions are no way to find them all. As wide
    /// as the wider of the two whatever it shows, with the spinner in the
    /// icon's place, so the headline beside it never re-wraps.
    private var syncButton: some View {
        let retries = shown.failuresLead
        let syncing = shown.isSyncing
        return Button {
            Task {
                if retries { await model.retryFailed() } else { await model.sync() }
            }
        } label: {
            ZStack {
                syncLabel(symbol: "arrow.clockwise", title: "Retry").hidden()
                syncLabel(symbol: "arrow.triangle.2.circlepath", title: "Sync").hidden()
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .hidden()
                        .overlay {
                            if syncing {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: retries ? "arrow.clockwise" : "arrow.triangle.2.circlepath")
                            }
                        }
                    Text(retries ? "Retry" : "Sync")
                }
            }
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .disabled(syncing)
        .accessibilityHint(retries ? Text("Sends the failed scrobbles again") : Text(""))
    }

    private func syncLabel(symbol: String, title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(title)
        }
    }

    @ViewBuilder
    private var chips: some View {
        ServiceChip(kind: .listenbrainz, status: shown.listenbrainz) { openSettings(.listenbrainz) }
        ServiceChip(kind: .lastfm, status: shown.lastfm) { openSettings(.lastfm) }
    }

    /// When it last synced, in a slot as wide as the longest it says, so a
    /// longer time never pushes the services aside or onto another line.
    private var lastSyncSlot: some View {
        ZStack(alignment: .trailing) {
            ForEach(Self.lastSyncTemplates, id: \.self) { Text(verbatim: $0).hidden() }
        }
        .accessibilityHidden(true)
        .overlay(alignment: .trailing) {
            lastSyncText.truncationMode(.tail)
        }
        .font(.caption2.monospacedDigit())
        .fixedSize()
    }

    /// The longest last-sync texts, in the user's language.
    private static let lastSyncTemplates: [String] = {
        let now = Date()
        let style = Date.RelativeFormatStyle(presentation: .named)
        return [String(localized: "Not synced yet")]
            + [59 * 60, 23 * 3600, 6 * 86_400].map { now.addingTimeInterval(-Double($0)).formatted(style) }
    }()

    @ViewBuilder
    private var lastSyncText: some View {
        Group {
            if let lastSync = shown.lastSync {
                // Formatted again every few seconds, so "2 minutes ago"
                // keeps up while the app stays open.
                TimelineView(.periodic(from: .now, by: 10)) { _ in
                    Text(lastSync.formatted(.relative(presentation: .named)))
                }
            } else {
                Text("Not synced yet")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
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

#if DEBUG
extension StatusCard.Shown {
    /// `-ScrobbleKitStatusDemo ok|busy|failed`: the card in a made-up state,
    /// short or long, for checking that it keeps its size.
    fileprivate static func demo(_ name: String?) -> Self? {
        let connected = AccountStatus(tone: .good, text: "Working")
        return switch name {
        case "ok":
            Self(summary: StatusSummary(level: .good, headline: "All caught up"), listenbrainz: connected, lastfm: connected,
                 nothingConnected: false, lastSync: Date().addingTimeInterval(-60), isSyncing: false, failuresLead: false,
                 musicAccess: .authorized)
        case "busy":
            Self(summary: StatusSummary(level: .attention, headline: "12,345 scrobbles waiting"), listenbrainz: connected,
                 lastfm: AccountStatus(tone: .attention, text: "Retrying"), nothingConnected: false, lastSync: nil,
                 isSyncing: true, failuresLead: false, musicAccess: .authorized)
        case "failed":
            Self(summary: StatusSummary(level: .problem, headline: "12,345 scrobbles failed"),
                 listenbrainz: AccountStatus(tone: .problem, text: "Token no longer valid"),
                 lastfm: AccountStatus(tone: .problem, text: "Key refused"), nothingConnected: false,
                 lastSync: Date().addingTimeInterval(-59 * 60), isSyncing: false, failuresLead: true, musicAccess: .authorized)
        default:
            nil
        }
    }
}
#endif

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
                // Shrinks rather than breaking the name over lines.
                Text(kind.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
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
