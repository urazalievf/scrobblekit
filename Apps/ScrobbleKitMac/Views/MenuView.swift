import ScrobbleCore
import SwiftData
import SwiftUI

/// The menu bar popover: now playing, status, the last few scrobbles, and
/// Sync / Preferences / Quit.
struct MenuView: View {
    @Environment(MenuBarController.self) private var controller
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PreferencesTab.storageKey) private var tab: PreferencesTab = .general
    /// The latest plays: the first five are listed, and those from today
    /// are counted.
    @Query private var latest: [ScrobbleRecord]

    init() {
        var descriptor = FetchDescriptor<ScrobbleRecord>(sortBy: [SortDescriptor(\.listenedAt, order: .reverse)])
        descriptor.fetchLimit = 300
        _latest = Query(descriptor)
    }

    private var recent: ArraySlice<ScrobbleRecord> { latest.prefix(5) }

    var body: some View {
        VStack(spacing: 0) {
            NowPlayingCard()
                .padding(14)
            Divider()
            StatusSection()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()
            recentSection
            Divider()
            footer
        }
        .frame(width: 340)
        .animation(.smooth(duration: 0.3), value: controller.nowPlaying?.id)
        .animation(.smooth(duration: 0.3), value: recent.map(\.id))
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Recent scrobbles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                let today = latest.prefix { Calendar.current.isDateInToday($0.listenedAt) }.count
                Button {
                    tab = .charts
                    NSApp.activate()
                    openSettings()
                } label: {
                    HStack(spacing: 4) {
                        Text("Today \(today.formatted())")
                            .monospacedDigit()
                            .contentTransition(.numericText(value: Double(today)))
                        Image(systemName: "chart.bar.xaxis")
                    }
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .help("Open Charts")
            }
            if recent.isEmpty {
                Text("Nothing scrobbled yet. Play something in Music.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(recent) { record in
                    ScrobbleRowView(record: record, artworkSize: 30)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                .environment(\.connectedServices, controller.connectedServices)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Button {
                Task { await controller.syncNow(retryingWaits: true) }
            } label: {
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    .symbolEffect(.pulse, isActive: controller.isSyncing)
            }
            .disabled(controller.isSyncing)

            Spacer()

            Button("Preferences…") {
                NSApp.activate()
                openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("Quit") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct NowPlayingCard: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        HStack(spacing: 12) {
            if let track = controller.nowPlaying {
                ArtworkView(releaseMBID: controller.nowPlayingReleaseMBID, size: 64)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                    .id(track.id)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let album = track.album {
                        Text(album)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    playbackLine(for: track)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 64, height: 64)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nothing playing")
                        .font(.headline)
                    Text("Play something in Music and it shows up here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func playbackLine(for track: PlayingTrack) -> some View {
        if controller.nowPlayingScrobbled {
            Label("Scrobbled", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption.weight(.medium))
                .transition(.opacity)
        } else if track.isPodcast {
            Label("Podcasts aren't scrobbled", systemImage: "mic")
                .foregroundStyle(.secondary)
                .font(.caption)
        } else if controller.isPlaying {
            Label(scrobbleHint(for: track), systemImage: "waveform")
                .symbolEffect(.variableColor.iterative, isActive: true)
                .foregroundStyle(.secondary)
                .font(.caption.monospacedDigit())
        } else {
            Label("Paused", systemImage: "pause.fill")
                .foregroundStyle(.secondary)
                .font(.caption)
        }
    }

    private func scrobbleHint(for track: PlayingTrack) -> String {
        // The unrounded length when the player gave one: Last.fm counts a
        // track longer than 30 seconds, so 30.2 s counts although it rounds to 30.
        let exact = track.exactDuration.flatMap { $0 > 0 ? $0 : nil }
        guard let length = exact ?? track.durationSec.map(Double.init) else { return "Scrobbles after 4:00" }
        guard length > Double(PlaybackTracker.minimumDuration) else { return "Too short to scrobble" }
        let seconds = Int(min(length / 2, PlaybackTracker.maximumRequiredPlay))
        return "Scrobbles after \(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}

private struct StatusSection: View {
    @Environment(MenuBarController.self) private var controller
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PreferencesTab.storageKey) private var tab: PreferencesTab = .general
    @AppStorage(PreferencesTab.accountStorageKey) private var account: ServiceKind = .listenbrainz

    var body: some View {
        let summary = controller.summary
        let nothingConnected = controller.lastfmUser == nil && controller.listenbrainzUser == nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(summary.level)
                Text(summary.headline)
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(2)
                    .contentTransition(.numericText())
                Spacer()
            }
            if nothingConnected {
                Text("Plays are saved here until an account is connected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    open(.listenbrainz)
                } label: {
                    Label("Connect an Account…", systemImage: "person.crop.circle.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                HStack(spacing: 6) {
                    ServicePill(kind: .listenbrainz, status: controller.listenbrainzStatus) { open(.listenbrainz) }
                    ServicePill(kind: .lastfm, status: controller.lastfmStatus) { open(.lastfm) }
                    Spacer()
                    if controller.pendingCount > 0 {
                        Text("\(controller.pendingCount.formatted()) queued")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                }
            }
        }
        .animation(.smooth, value: summary)
        .animation(.smooth, value: controller.pendingCount)
    }

    /// Opens Preferences on the Accounts tab with this account selected.
    private func open(_ kind: ServiceKind) {
        account = kind
        tab = .accounts
        NSApp.activate()
        openSettings()
    }
}

/// A service's name and status dot; opens its account in Preferences.
private struct ServicePill: View {
    let kind: ServiceKind
    let status: AccountStatus
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ServiceIcon(kind, size: 14)
                Text(kind.name)
                    .font(.caption.weight(.medium))
                Circle()
                    .fill(status.tone.color)
                    .frame(width: 6, height: 6)
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(hovering ? 1 : 0.6), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(kind.name): \(status.text). Click to open its account.")
        .accessibilityLabel("\(kind.name): \(status.text)")
        .accessibilityHint("Opens the account in Preferences")
    }
}
