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
        .animation(.settle, value: controller.nowPlaying?.id)
        .animation(.settle, value: recent.map(\.id))
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Recent scrobbles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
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
                        .transition(.opacity)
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
                HStack(spacing: ServiceButton.spacing) {
                    // The spinner takes the icon's place, so the words stay
                    // put, in the column of the service names above.
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .opacity(controller.isSyncing ? 0 : 1)
                        .overlay {
                            if controller.isSyncing { ProgressView().controlSize(.mini) }
                        }
                        .frame(width: ServiceButton.tile)
                    Text("Sync Now")
                }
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
                    .id(track.id)
                    .transition(.opacity)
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
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    playbackLine(for: track)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ArtworkView(releaseMBID: nil, size: 64)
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

    private func playbackLine(for track: PlayingTrack) -> some View {
        Group {
            if controller.nowPlayingScrobbled {
                StateLine("Scrobbled", symbol: "checkmark.circle.fill", tint: .statusGood)
                    .transition(.opacity)
            } else if track.isPodcast {
                StateLine("Podcasts aren't scrobbled", symbol: "mic")
            } else if controller.isPlaying {
                StateLine(scrobbleHint(for: track), symbol: "waveform")
            } else {
                StateLine("Paused", symbol: "pause.fill")
            }
        }
        .font(.caption.monospacedDigit())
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
            HStack(spacing: ServiceButton.spacing) {
                // As wide as a service's tile, so the headline and the
                // service names start in one column.
                StatusDot(summary.level)
                    .frame(width: ServiceButton.tile)
                Text(summary.headline)
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(2)
                    .contentTransition(.opacity)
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
                HStack(spacing: 16) {
                    ServiceButton(kind: .listenbrainz, status: controller.listenbrainzStatus) { open(.listenbrainz) }
                    ServiceButton(kind: .lastfm, status: controller.lastfmStatus) { open(.lastfm) }
                    Spacer()
                    if controller.pendingCount > 0 {
                        Text("\(controller.pendingCount.formatted()) queued")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .animation(.settle, value: summary)
        .animation(.settle, value: controller.pendingCount)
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
private struct ServiceButton: View {
    static let tile: CGFloat = 14
    static let spacing: CGFloat = 6

    let kind: ServiceKind
    let status: AccountStatus
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Self.spacing) {
                ServiceIcon(kind, size: Self.tile)
                Text(kind.name)
                    .font(.caption.weight(.medium))
                Circle()
                    .fill(status.tone.color)
                    .frame(width: 6, height: 6)
            }
            .padding(3)
            .background(.quaternary.opacity(hovering ? 1 : 0), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            // The background shows under the pointer only and reaches past
            // the words, so the tile stays in the column of the dot above.
            .padding(-3)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(kind.name): \(status.text). Click to open its account.")
        .accessibilityLabel("\(kind.name): \(status.text)")
        .accessibilityHint("Opens the account in Preferences")
    }
}
