import Charts
import SwiftUI

/// Which list the charts show under the activity chart.
public enum TopKind: String, CaseIterable, Identifiable, Sendable {
    case artists, albums, tracks

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .artists: "Artists"
        case .albums: "Albums"
        case .tracks: "Tracks"
        }
    }
}

/// Charts for one period at a time, Last.fm style: the number of
/// scrobbles, when they happened, and the top artists, albums and tracks.
/// Everything fits on one screen; the period and list pickers switch what
/// it shows instead of stacking more below.
public struct ChartsView: View {
    public typealias Load = @MainActor (ReportRange) async throws -> ListeningReport

    private let load: Load
    private let sourceLabel: String
    private let weekNote: String?
    private let refreshID: Int

    @AppStorage("chartsRange") private var range: ReportRange = .week
    @AppStorage("chartsTopKind") private var kind: TopKind = .artists
    @State private var reports: [ReportRange: ListeningReport] = [:]
    @State private var failures: [ReportRange: String] = [:]
    @State private var loading: Set<ReportRange> = []

    /// `sourceLabel` says where counted plays come from; `weekNote` is an
    /// optional sentence about this week; a new `refreshID` (for example
    /// after a sync) loads the period again.
    public init(sourceLabel: String, weekNote: String? = nil, refreshID: Int = 0, load: @escaping Load) {
        self.load = load
        self.sourceLabel = sourceLabel
        self.weekNote = weekNote
        self.refreshID = refreshID
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Picker("Period", selection: $range) {
                        ForEach(ReportRange.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    #if os(macOS)
                    Button { Task { await refresh(range) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(loading.contains(range))
                    .help("Load again")
                    .keyboardShortcut("r", modifiers: .command)
                    #endif
                }

                if let report = reports[range] {
                    content(report)
                        .transition(.opacity)
                } else if let failure = failures[range] {
                    ContentUnavailableView {
                        Label("Couldn't Load Charts", systemImage: "chart.bar.xaxis")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again") { Task { await refresh(range) } }
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .animation(.smooth, value: range)
        .animation(.smooth, value: reports[range])
        .task(id: TaskKey(range: range, refreshID: refreshID)) { await refresh(range) }
        #if os(iOS)
        .refreshable { await refresh(range) }
        #endif
    }

    private struct TaskKey: Hashable {
        let range: ReportRange
        let refreshID: Int
    }

    @ViewBuilder
    private func content(_ report: ListeningReport) -> some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 16) {
                headline(report)
                ActivityChart(report: report).frame(height: 170)
                note(report)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            top(report)
                .frame(width: 290)
        }
        #else
        headline(report)
        ActivityChart(report: report).frame(height: 150)
        note(report)
        top(report)
        #endif
        Text(report.fromStatistics ? "From ListenBrainz's statistics, which update about once a day." : sourceLabel)
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    private func headline(_ report: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(report.plays, format: .number)
                    .font(.system(size: 42, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(report.plays)))
                Text(report.plays == 1 ? "scrobble" : "scrobbles")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if loading.contains(report.range) {
                    ProgressView().controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                Text(DayLabel.period(report))
                    .font(.subheadline.weight(.medium))
                ForEach(facts(report), id: \.self) { fact in
                    Text(fact)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                }
            }
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// "23 a day" and "Busiest: Saturday": what Last.fm's reports lead with.
    private func facts(_ report: ListeningReport) -> [String] {
        guard report.plays > 0 else { return [] }
        var facts: [String] = []
        if report.range != .day {
            let end = min(Date(), report.period.end)
            let days = max(1, Int((end.timeIntervalSince(report.period.start) / 86_400).rounded(.up)))
            let perDay = Double(report.plays) / Double(days)
            facts.append(perDay >= 10 ? "\(Int(perDay.rounded())) a day" : "\(perDay.formatted(.number.precision(.fractionLength(0...1)))) a day")
        }
        if let busiest = report.activity.max(by: { $0.plays < $1.plays }), busiest.plays > 0, report.activity.count > 1 {
            facts.append("Busiest: \(busiestName(busiest.start, report.range))")
        }
        return facts
    }

    private func busiestName(_ date: Date, _ range: ReportRange) -> String {
        switch range {
        case .day: date.formatted(.dateTime.hour())
        case .week: date.formatted(.dateTime.weekday(.wide))
        case .month: date.formatted(.dateTime.month(.abbreviated).day())
        case .year: date.formatted(.dateTime.month(.wide))
        case .allTime: date.formatted(.dateTime.year())
        }
    }

    @ViewBuilder
    private func note(_ report: ListeningReport) -> some View {
        if report.range == .week, let weekNote {
            Text(weekNote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func top(_ report: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Top", selection: $kind) {
                ForEach(TopKind.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let rows = topRows(report)
            if rows.isEmpty {
                Text(report.plays == 0 ? "Nothing scrobbled yet." : "No albums in these plays.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                let most = max(1, rows.map(\.count).max() ?? 1)
                VStack(spacing: 10) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        TopRow(rank: index + 1, row: row, most: most, showsArtwork: kind == .albums)
                    }
                }
            }
        }
        .animation(.smooth, value: kind)
    }

    private func topRows(_ report: ListeningReport) -> [TopRow.Item] {
        switch kind {
        case .artists:
            report.topArtists.map { .init(title: $0.name, subtitle: nil, count: $0.listens, releaseMBID: nil) }
        case .albums:
            report.topAlbums.map { .init(title: $0.album, subtitle: $0.artist, count: $0.listens, releaseMBID: $0.releaseMBID) }
        case .tracks:
            report.topTracks.map { .init(title: $0.track, subtitle: $0.artist, count: $0.listens, releaseMBID: nil) }
        }
    }

    private func refresh(_ range: ReportRange) async {
        loading.insert(range)
        defer { loading.remove(range) }
        do {
            let report = try await load(range)
            reports[range] = report
            failures[range] = nil
        } catch is CancellationError {
        } catch {
            if (error as? URLError)?.code == .cancelled { return }
            failures[range] = ConnectionMessage.text(for: error, service: "ListenBrainz")
        }
    }
}

/// Scrobbles per hour, day, month or year of the period.
struct ActivityChart: View {
    let report: ListeningReport

    var body: some View {
        Chart(report.activity, id: \.start) { bucket in
            BarMark(
                x: .value("When", bucket.start, unit: report.range.slice),
                y: .value("Scrobbles", bucket.plays)
            )
            .foregroundStyle(Color.accentColor.gradient)
            .cornerRadius(3)
        }
        .chartXAxis {
            AxisMarks(values: axisValues) { _ in
                AxisValueLabel(format: axisFormat, centered: report.range != .day && report.range != .month)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .accessibilityLabel("Scrobbles over \(report.range == .day ? "the day" : "the period")")
    }

    private var axisValues: AxisMarkValues {
        switch report.range {
        case .day: .stride(by: .hour, count: 6)
        case .week: .stride(by: .day)
        case .month: .stride(by: .day, count: 7)
        case .year: .stride(by: .month)
        case .allTime: .automatic(desiredCount: 6)
        }
    }

    private var axisFormat: Date.FormatStyle {
        switch report.range {
        case .day: .dateTime.hour()
        case .week: .dateTime.weekday(.narrow)
        case .month: .dateTime.day()
        case .year: .dateTime.month(.narrow)
        case .allTime: .dateTime.year()
        }
    }
}

/// A ranked row with a bar sized against the first row, as on Last.fm.
struct TopRow: View {
    struct Item {
        let title: String
        let subtitle: String?
        let count: Int
        let releaseMBID: String?
    }

    let rank: Int
    let row: Item
    let most: Int
    let showsArtwork: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("\(rank)")
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 16, alignment: .trailing)
            if showsArtwork {
                ArtworkView(releaseMBID: row.releaseMBID, size: 38)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(.callout.weight(.medium)).lineLimit(1)
                        if let subtitle = row.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(row.count, format: .number)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    Capsule()
                        .fill(Color.accentColor.opacity(rank == 1 ? 0.9 : 0.55))
                        .frame(width: max(4, proxy.size.width * CGFloat(row.count) / CGFloat(most)))
                }
                .frame(height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(rank). \(row.title)\(row.subtitle.map { ", \($0)" } ?? ""), \(row.count) \(row.count == 1 ? "scrobble" : "scrobbles")"))
    }
}
