import SwiftUI

extension ServiceKind {
    /// The service's own colour, for its tile only. ListenBrainz has two: the
    /// purple, because orange means "needs attention" in the app.
    public var color: Color {
        switch self {
        case .listenbrainz: .listenbrainzTile
        case .lastfm: .lastfmTile
        }
    }
}

extension AccountStatus.Tone {
    public var color: Color {
        switch self {
        case .good: .statusGood
        case .attention: .statusAttention
        case .problem: .statusProblem
        case .neutral: .secondary
        }
    }

    /// The words beside the coloured dot: in a text colour, which stays
    /// readable in light mode where orange and green don't.
    var textColor: Color {
        switch self {
        case .good, .neutral: .secondary
        case .attention, .problem: .primary
        }
    }
}

/// The service's tile: its symbol on a rounded square in its colour.
public struct ServiceIcon: View {
    let kind: ServiceKind
    let size: CGFloat

    public init(_ kind: ServiceKind, size: CGFloat = 32) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(kind.color, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A coloured dot and a few words. At accessibility text sizes the words
/// wrap rather than being cut short.
public struct AccountStatusBadge: View {
    let status: AccountStatus
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(_ status: AccountStatus) {
        self.status = status
    }

    public var body: some View {
        let wraps = dynamicTypeSize.isAccessibilitySize
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            // As tall as a line of the text, so the dot stays on its first
            // line when it wraps.
            Text(verbatim: " ").hidden()
                .frame(width: 6)
                .overlay { Circle().fill(status.tone.color).frame(width: 6, height: 6) }
            Text(status.text)
                .lineLimit(wraps ? nil : 1)
                // Centred lines would leave the dot on its own at the side.
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: wraps)
        }
        .font(.callout)
        .foregroundStyle(status.tone.textColor)
        .animation(.settle, value: status)
        .accessibilityElement(children: .combine)
    }
}

/// A row for a list of accounts: tile, name, and one status line ("rob ·
/// Working", "Needs an API key"). With `showsTagline`, a service that isn't
/// connected also says what it is.
public struct AccountSummaryRow: View {
    let kind: ServiceKind
    let user: String?
    let status: AccountStatus
    let iconSize: CGFloat
    let showsTagline: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(kind: ServiceKind, user: String?, status: AccountStatus, iconSize: CGFloat = 34, showsTagline: Bool = false) {
        self.kind = kind
        self.user = user
        self.status = status
        self.iconSize = iconSize
        self.showsTagline = showsTagline
    }

    public var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                HStack(spacing: 12) {
                    ServiceIcon(kind, size: iconSize)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(kind.name).font(.body.weight(.semibold))
                        tagline
                        HStack(spacing: 5) {
                            Circle()
                                .fill(status.tone.color)
                                .frame(width: 6, height: 6)
                            Text(statusText)
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(status.tone.textColor)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.vertical, 2)
        .animation(.settle, value: status)
        .accessibilityElement(children: .combine)
    }

    /// At accessibility sizes the tile goes above, so the name has the
    /// row's width (shrinking a little rather than breaking mid-word) and the
    /// status wraps in full on lines of its own.
    private var stacked: some View {
        let font = Font.caption
        return VStack(alignment: .leading, spacing: 6) {
            ServiceIcon(kind, size: iconSize)
            Text(kind.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            tagline
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                // As tall as a line of the status, so the dot stays on its
                // first line when it wraps.
                Text(verbatim: " ").font(font).hidden()
                    .frame(width: 6)
                    .overlay { Circle().fill(status.tone.color).frame(width: 6, height: 6) }
                Text(statusText)
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(status.tone.textColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var tagline: some View {
        if showsTagline, user == nil {
            Text(kind.tagline)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusText: String {
        user.map { "\($0) · \(status.text)" } ?? status.text
    }
}

/// The top of an account screen: a large tile, the name, at most one line
/// under it, and the status. The status shows here only, not again below.
public struct AccountHeader: View {
    let kind: ServiceKind
    let title: String
    let subtitle: String?
    let status: AccountStatus

    public init(kind: ServiceKind, title: String, subtitle: String? = nil, status: AccountStatus) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.status = status
    }

    public var body: some View {
        VStack(spacing: 10) {
            ServiceIcon(kind, size: 64)
            WordWrappedTitle(text: title, centered: true)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
            if let subtitle {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AccountStatusBadge(status)
        }
        // Also used as a form section's header, which would otherwise
        // restyle it.
        .textCase(nil)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

/// One numbered step of a setup.
public struct SetupStep<Accessory: View>: View {
    let number: Int
    let title: String
    let detail: String?
    let done: Bool
    let accessory: Accessory
    /// Grows with the title beside it.
    @ScaledMetric(relativeTo: .callout) private var mark: CGFloat = 22

    public init(_ number: Int, _ title: String, detail: String? = nil, done: Bool = false,
                @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.number = number
        self.title = title
        self.detail = detail
        self.done = done
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // The number and the title share a baseline at every text size.
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .opacity(done ? 0 : 1)
                .frame(width: mark, height: mark)
                .background(done ? AnyShapeStyle(Color.statusGood) : AnyShapeStyle(.quaternary), in: Circle())
                .overlay {
                    if done {
                        // A hole in the circle: white in light mode, dark on
                        // the brighter green of dark mode.
                        Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.background)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                // "ListenBrainz" shrinks rather than breaking over two lines
                // with a hyphen.
                WordWrappedTitle(text: title)
                    .font(.callout.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                accessory
            }
            // The line between steps starts at their words, link or no link.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A symbol, a title and a message, for rules and problems the user should
/// read before acting. It has no box of its own: the form section is the box.
public struct Notice<Actions: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    let actions: Actions

    public init(symbol: String, tint: Color, title: String, message: String,
                @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

/// A one-line result under a form: a red mark for a problem, a green one for
/// success.
public struct InlineMessage: View {
    public enum Kind: Sendable { case error, success }

    let text: String
    let kind: Kind

    public init(_ text: String, kind: Kind = .error) {
        self.text = text
        self.kind = kind
    }

    public var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind == .error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(kind == .error ? Color.statusProblem : Color.statusGood)
        }
        .font(.callout)
        .transition(.opacity)
    }
}

/// A title that wraps only at spaces. A word wider than the line shrinks
/// (down to half) instead of being hyphenated, so "ListenBrainz" is never
/// split over two lines.
struct WordWrappedTitle: View {
    let text: String
    var centered = false
    @ScaledMetric(relativeTo: .body) private var space = 5
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Plain text at usual sizes, where a word never has to break.
        if dynamicTypeSize.isAccessibilitySize {
            WordWrap(spacing: space, centered: centered) {
                ForEach(Array(text.split(separator: " ").enumerated()), id: \.offset) { _, word in
                    Text(String(word)).lineLimit(1).minimumScaleFactor(0.5)
                }
            }
            .accessibilityRepresentation { Text(text) }
        } else {
            Text(text).multilineTextAlignment(centered ? .center : .leading)
        }
    }
}

/// Lays its children out left to right, starting a new row where the next
/// one wouldn't fit. A child wider than the row is offered the row's width.
private struct WordWrap: Layout {
    let spacing: CGFloat
    let centered: Bool

    private struct Placed {
        var origin: CGPoint
        var size: CGSize
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (items: [Placed], rows: [Range<Int>], size: CGSize) {
        var items: [Placed] = []
        var rows: [Range<Int>] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, rowStart = 0, widest: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + spacing + size.width > width {
                rows.append(rowStart..<index)
                y += rowHeight
                x = 0
                rowHeight = 0
                rowStart = index
            }
            if x > 0 { x += spacing }
            items.append(Placed(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x)
        }
        rows.append(rowStart..<subviews.count)
        return (items, rows, CGSize(width: widest, height: y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (items, rows, _) = place(subviews, width: bounds.width)
        for row in rows where !row.isEmpty {
            let rowWidth = items[row.upperBound - 1].origin.x + items[row.upperBound - 1].size.width - items[row.lowerBound].origin.x
            let shift = centered ? (bounds.width - rowWidth) / 2 : 0
            for index in row {
                let item = items[index]
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + item.origin.x + shift, y: bounds.minY + item.origin.y),
                    anchor: .topLeading, proposal: ProposedViewSize(item.size)
                )
            }
        }
    }
}
