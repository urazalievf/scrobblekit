import SwiftUI

extension Animation {
    /// The one animation for a state change: short, with no bounce.
    public static let settle = Animation.smooth(duration: 0.22)
}

extension StatusLevel {
    /// One colour for one meaning, the same as on the account screens.
    public var color: Color {
        switch self {
        case .good: .statusGood
        case .attention: .statusAttention
        case .problem: .statusProblem
        }
    }
}

/// A coloured status dot.
public struct StatusDot: View {
    let level: StatusLevel

    public init(_ level: StatusLevel) {
        self.level = level
    }

    public var body: some View {
        Circle()
            .fill(level.color)
            .frame(width: 8, height: 8)
            .animation(.settle, value: level)
            .accessibilityLabel(Text(level == .good ? "OK" : level == .attention ? "Needs attention" : "Problem"))
    }
}

/// A state in a few words with its symbol: "Scrobbled", "Paused", "Allowed".
/// The symbol carries the colour and the words stay a text colour, which is
/// readable in light mode where green and orange text isn't. The symbol sits
/// on the first line when the words wrap. Not a `Label`: a list row gives a
/// label's icon a wide column of its own.
public struct StateLine: View {
    let text: String
    let symbol: String
    let tint: Color

    public init(_ text: String, symbol: String, tint: Color = .secondary) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

/// Album art from the Cover Art Archive, over a neutral tile that shows while
/// it loads or when there's no release.
public struct ArtworkView: View {
    let releaseMBID: String?
    let size: CGFloat
    let cornerRadius: CGFloat

    public init(releaseMBID: String?, size: CGFloat, cornerRadius: CGFloat? = nil) {
        self.releaseMBID = releaseMBID
        self.size = size
        self.cornerRadius = cornerRadius ?? size * 0.18
    }

    public var body: some View {
        ZStack {
            placeholder
            if let url = releaseMBID.flatMap(CoverArt.url(releaseMBID:)) {
                AsyncImage(url: url, transaction: Transaction(animation: .settle)) { phase in
                    if case .success(let image) = phase {
                        image.resizable().aspectRatio(contentMode: .fill).transition(.opacity)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
        )
    }

    private var placeholder: some View {
        Rectangle()
            .fill(.quaternary)
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(.secondary)
            )
    }
}

/// One service's send state for a record: its symbol alone once the service
/// has the play, with a grey clock while it waits, with a red cross when
/// sending stopped. No service colour: a list repeats the badge on every row, and
/// Last.fm's red would say "sent" beside the red that says "stopped". Grows
/// with the text size, like the row.
public struct ServiceBadge: View {
    let kind: ServiceKind
    let sent: Bool
    let failed: Bool
    @ScaledMetric(relativeTo: .caption2) private var size: CGFloat = 12
    @ScaledMetric(relativeTo: .caption2) private var mark: CGFloat = 7

    public init(_ kind: ServiceKind, sent: Bool, failed: Bool) {
        self.kind = kind
        self.sent = sent
        self.failed = failed
    }

    private var state: String { sent ? "sent" : failed ? "failed" : "waiting" }

    /// How far the mark reaches past the symbol, ring included.
    private var overhang: CGFloat { mark * 0.4 + 1 }

    public var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.8, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            // A hole in the symbol for the mark and a thin gap around it, so
            // the row shows through on any background.
            .overlay(alignment: .bottomTrailing) {
                if !sent {
                    stateMark.hidden()
                        .background(Circle().padding(-1))
                        .offset(x: mark * 0.4, y: mark * 0.4)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
            .overlay(alignment: .bottomTrailing) {
                if !sent {
                    stateMark
                        .foregroundStyle(failed ? Color.statusProblem : Color.secondary)
                        .offset(x: mark * 0.4, y: mark * 0.4)
                }
            }
            // Room for the mark, kept in every state: the badge stays inside
            // the row, lines up with the time above it, and doesn't move
            // when the play is sent.
            .padding(.trailing, overhang)
            .padding(.bottom, overhang)
            .help("\(kind.name): \(state)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(kind.name) \(state)"))
    }

    private var stateMark: some View {
        Image(systemName: failed ? "xmark.circle.fill" : "clock.fill")
            .font(.system(size: mark, weight: .bold))
    }
}

/// A button's label that keeps one size whichever state it shows: as big as
/// the bigger of the two, so neither the button nor what's beside it moves
/// when "Connect" turns into "Checking…".
public struct SteadyLabel<Idle: View, Working: View>: View {
    let busy: Bool
    let idle: Idle
    let working: Working

    public init(busy: Bool, @ViewBuilder idle: () -> Idle, @ViewBuilder working: () -> Working) {
        self.busy = busy
        self.idle = idle()
        self.working = working()
    }

    public var body: some View {
        ZStack {
            idle.hidden()
            working.hidden()
            if busy { working } else { idle }
        }
    }
}

/// Room for a small spinner, kept whether or not it spins, so the buttons
/// beside it stay where they are.
public struct SpinnerSlot: View {
    let busy: Bool

    public init(busy: Bool) {
        self.busy = busy
    }

    public var body: some View {
        ProgressView()
            .controlSize(.small)
            .hidden()
            .overlay {
                if busy { ProgressView().controlSize(.small) }
            }
            .accessibilityHidden(!busy)
    }
}

private struct ConnectedServicesKey: EnvironmentKey {
    static let defaultValue: Set<ServiceKind> = Set(ServiceKind.allCases)
}

extension EnvironmentValues {
    /// The services the user is signed in to. A scrobble row shows a sent
    /// badge for each, and a send error only while one of them still owes
    /// the play. Every service unless the app says otherwise.
    public var connectedServices: Set<ServiceKind> {
        get { self[ConnectedServicesKey.self] }
        set { self[ConnectedServicesKey.self] = newValue }
    }
}

extension ScrobbleRecord {
    /// Whether `service` has accepted the play.
    public func isSent(to service: ServiceKind) -> Bool {
        switch service {
        case .lastfm: lastfmSent
        case .listenbrainz: listenbrainzSent
        }
    }

    /// True while one of `services`, the connected ones, hasn't accepted
    /// the play yet. A service the user isn't signed in to is never sent
    /// anything, so it doesn't count.
    public func needsRetry(for services: Set<ServiceKind>) -> Bool {
        services.contains { !isSent(to: $0) }
    }

    /// Whether a Retry action makes sense: a connected service still owes
    /// the play, and sending it went wrong (not merely waiting its turn).
    public func canRetry(for services: Set<ServiceKind>) -> Bool {
        needsRetry(for: services) && (permanentlyFailed || lastError != nil || listenbrainzRefusal != nil)
    }

    /// Whether sending to `service` has stopped: every service after too
    /// many failures, ListenBrainz alone when it refused this listen, or
    /// Last.fm alone when it answered that it won't count the play.
    public func hasFailed(on service: ServiceKind) -> Bool {
        switch service {
        case .lastfm: permanentlyFailed || lastfmGaveUp
        case .listenbrainz: permanentlyFailed || listenbrainzRefusal != nil
        }
    }

    /// Whether sending has stopped on some service, so the row's error gets
    /// the red cross of the badge rather than an orange clock (still being
    /// retried).
    public var sendingStopped: Bool {
        ServiceKind.allCases.contains { hasFailed(on: $0) }
    }
}

/// A scrobble in a list: artwork, title, artist, time and send state.
public struct ScrobbleRowView: View {
    /// How the row shows when the play happened.
    public enum TimeStyle: Sendable {
        /// "3:22 PM", for a list of one day.
        case clock
        /// The time today, then "Yesterday", "Mon", "Dec 1": for a list that
        /// spans days.
        case dayAware
    }

    let record: ScrobbleRecord
    let artworkSize: CGFloat
    let time: TimeStyle
    @Environment(\.connectedServices) private var connected
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(record: ScrobbleRecord, artworkSize: CGFloat = 36, time: TimeStyle = .dayAware) {
        self.record = record
        self.artworkSize = artworkSize
        self.time = time
    }

    /// The badges a row shows, in the order the status card and Settings
    /// list the services.
    static func badges(for connected: Set<ServiceKind>) -> [ServiceKind] {
        ServiceKind.allCases.filter(connected.contains)
    }

    public var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                HStack(spacing: 10) {
                    ArtworkView(releaseMBID: record.releaseMBID, size: artworkSize)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.track).font(.callout.weight(.medium)).lineLimit(1)
                        Text(record.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        error(lines: 1)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 4) {
                        timeText
                        badges
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    /// At accessibility sizes: the title and artist take the width beside
    /// the artwork and wrap, and the time and send state get a line of their
    /// own under them, so neither is cut short.
    private var stacked: some View {
        HStack(alignment: .top, spacing: 10) {
            ArtworkView(releaseMBID: record.releaseMBID, size: artworkSize)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.track).font(.callout.weight(.medium)).lineLimit(3)
                Text(record.artist).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                error(lines: 3)
                // Side by side when the longest time fits beside the
                // badges, else one above the other: the same for every row.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { timeSlot; badges }
                    VStack(alignment: .leading, spacing: 4) { timeSlot; badges }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// The time, never cut short, in room for the longest it can say.
    private var timeSlot: some View {
        ZStack(alignment: .leading) {
            ForEach(time == .clock ? Self.clockTemplates : [], id: \.self) { Text(verbatim: $0).hidden() }
                .accessibilityHidden(true)
            timeText
        }
        .font(.caption2.monospacedDigit())
        .fixedSize()
    }

    /// The widest times of day, morning and evening, in the user's format.
    private static let clockTemplates: [String] = {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return [10, 22].compactMap { calendar.date(bySettingHour: $0, minute: 58, second: 0, of: today) }
            .map { DayLabel.time($0) }
    }()

    /// An old error stops mattering once every connected service has the
    /// play. The mark is the badge's: a cross when sending stopped, a clock
    /// while it's still being retried.
    @ViewBuilder
    private func error(lines: Int) -> some View {
        if let error = record.lastError, record.needsRetry(for: connected) {
            StateLine(error, symbol: record.sendingStopped ? "xmark.circle.fill" : "clock.fill",
                      tint: record.sendingStopped ? .statusProblem : .statusAttention)
                .font(.caption2).lineLimit(lines)
        }
    }

    private var timeText: some View {
        Text(time == .clock ? DayLabel.time(record.listenedAt) : DayLabel.short(for: record.listenedAt))
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
    }

    /// Each badge already keeps room for its mark on the right.
    private var badges: some View {
        HStack(spacing: 3) {
            ForEach(Self.badges(for: connected)) { service in
                ServiceBadge(service, sent: record.isSent(to: service), failed: record.hasFailed(on: service))
            }
        }
    }
}

/// A button's words that keep the room of the widest of `others`, so the
/// button doesn't change width when its words change.
public struct SteadyTitle: View {
    let title: String
    let others: [String]

    public init(_ title: String, among others: [String]) {
        self.title = title
        self.others = others
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            ForEach(others, id: \.self) { Text($0).hidden() }
                .accessibilityHidden(true)
            Text(title)
        }
    }
}
