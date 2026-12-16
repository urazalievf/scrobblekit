import MusicKit
import ScrobbleCore
import SwiftData
import SwiftUI
import UIKit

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
            .environment(\.connectedServices, connectedServices)
            .animation(.smooth, value: model.nowPlaying?.id)
            .navigationTitle("Scrobbles")
            .refreshable { await model.sync() }
        }
    }

    private var connectedServices: Set<ServiceKind> {
        #if DEBUG
        if let demo = Self.demoServices { return demo }
        #endif
        return model.connectedServices
    }
}

/// Internal rather than private only so the debug demo states can live in
/// their own file.
struct StatusCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Opens Settings: nil for the list, or one account.
    let openSettings: (ServiceKind?) -> Void

    /// What the card shows. `StatusCardDemo.swift` has made-up ones for debug builds.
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
        // change. From xLarge text the last sync gets its own line, and the
        // services stack if they don't fit side by side, so they keep their
        // full names on a small iPhone; at accessibility sizes everything
        // stacks. Decided by the text size and the width alone.
        let stacks = dynamicTypeSize.isAccessibilitySize
        let syncLine = dynamicTypeSize >= .xLarge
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
            } else if syncLine {
                VStack(alignment: .leading, spacing: 8) {
                    // Full names, side by side when they fit and one above
                    // the other when they don't (a narrow screen, such as
                    // Display Zoom on a small iPhone): a shrunk name is
                    // harder to read, and a fixed row would run past the
                    // card. The names never change, so neither does this.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { chips }
                        VStack(alignment: .leading, spacing: 8) { chips }
                    }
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
        // Always its full height: a list row can offer less while it
        // settles, and the service names would shrink to fit.
        .fixedSize(horizontal: false, vertical: true)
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
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    // The card's full width, wrapped in full. It keeps the
                    // room of the longest headline the card can show, so the
                    // card grows with the text size, not with the state.
                    ZStack(alignment: .topLeading) {
                        ForEach(StatusSummary.headlineTemplates, id: \.self) { Text(verbatim: $0).hidden() }
                            .accessibilityHidden(true)
                        Text(summary.headline)
                            .contentTransition(.numericText())
                    }
                } else {
                    Text(summary.headline)
                        .lineLimit(2)
                        .contentTransition(.numericText())
                }
            }
            .font(font)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Sync, or Retry when failed plays are the headline: they can be on any
    /// day, so the list's swipe actions are no way to find them all. The
    /// icon and the word each keep the room of the wider of their two forms,
    /// with the spinner in the icon's place, so the button is one width
    /// whatever it shows and the headline beside it never re-wraps.
    private var syncButton: some View {
        let retries = shown.failuresLead
        let syncing = shown.isSyncing
        return Button {
            Task {
                if retries { await model.retryFailed() } else { await model.sync() }
            }
        } label: {
            HStack(spacing: 5) {
                ZStack {
                    Image(systemName: "arrow.triangle.2.circlepath").hidden()
                    Image(systemName: "arrow.clockwise").hidden()
                }
                .overlay {
                    if syncing {
                        // Shown only while the button is disabled: grey, so
                        // it reads on the pale disabled capsule in light mode
                        // and the dark one in dark mode.
                        ProgressView().controlSize(.mini).tint(Color(.secondaryLabel))
                    } else {
                        Image(systemName: retries ? "arrow.clockwise" : "arrow.triangle.2.circlepath")
                    }
                }
                ZStack {
                    Text("Retry").hidden()
                    Text("Sync").hidden()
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

    /// The widest last-sync texts, in the user's language: every form it
    /// can show (now, seconds, minutes, hours, days, weeks, months, years and
    /// "Not synced yet"), measured in the slot's font. The three widest
    /// leave room for the small differences between text sizes.
    private static let lastSyncTemplates: [String] = {
        let now = Date()
        let style = Date.RelativeFormatStyle(presentation: .named)
        let minute = 60, hour = 3600, day = 86_400
        let ago = Array(0...59) + (1...59).map { $0 * minute } + (1...23).map { $0 * hour }
            + (1...6).map { $0 * day } + (1...4).map { $0 * 7 * day } + (1...11).map { $0 * 30 * day }
            + (1...30).map { $0 * 365 * day }
        let texts = Set(ago.map { now.addingTimeInterval(-Double($0)).formatted(style) })
            .union([String(localized: "Not synced yet")])
        let size = UIFont.preferredFont(forTextStyle: .caption2).pointSize
        let font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        return Array(texts.sorted { width($0) > width($1) }.prefix(3))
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(releaseMBID: model.nowPlayingReleaseMBID, size: 56)
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            VStack(alignment: .leading, spacing: 2) {
                // Two lines at accessibility sizes, so a long title isn't cut
                // after one. Both kept, so the card doesn't change height, and
                // move the list, when the next track's title is shorter.
                let lines = dynamicTypeSize.isAccessibilitySize ? 2 : 1
                Text(track.title).font(.headline).lineLimit(lines, reservesSpace: true)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(lines, reservesSpace: true)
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
