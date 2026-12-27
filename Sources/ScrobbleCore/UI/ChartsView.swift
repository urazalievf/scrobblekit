import Charts
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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
    private let fromListenBrainz: Bool
    private let refreshID: Int

    @AppStorage("chartsRange") private var range: ReportRange = .week
    @AppStorage("chartsTopKind") private var kind: TopKind = .artists
    // Kept per source too, so plays counted from one source never show
    // under another's label after connecting or disconnecting ListenBrainz.
    @State private var reports: [Key: ListeningReport] = [:]
    @State private var failures: [Key: String] = [:]
    @State private var loading: Set<Key> = []
    /// The period shown before this one. While a period loads for the first
    /// time, that one stays on screen, dimmed, so nothing collapses to a
    /// spinner and back.
    @State private var shownBefore: Key?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct Key: Hashable {
        let range: ReportRange
        let source: String
    }

    private func key(_ range: ReportRange) -> Key {
        Key(range: range, source: sourceLabel)
    }

    /// `sourceLabel` says where counted plays come from; a new `refreshID`
    /// (for example after a sync) loads the period again.
    /// `fromListenBrainz` says whether `load` asks ListenBrainz (rather than
    /// the plays stored on this device), so a failure names the right source.
    public init(sourceLabel: String, fromListenBrainz: Bool, refreshID: Int = 0, load: @escaping Load) {
        self.load = load
        self.sourceLabel = sourceLabel
        self.fromListenBrainz = fromListenBrainz
        self.refreshID = refreshID
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // The same place in every state: loading, failed or loaded.
                HStack(spacing: 10) {
                    Picker("Period", selection: $range) {
                        ForEach(ReportRange.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    #if os(macOS)
                    .fixedSize()
                    #endif
                    #if os(macOS)
                    Spacer(minLength: 0)
                    Button { Task { await refresh(range) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(loading.contains(key(range)))
                    .help("Load again")
                    .keyboardShortcut("r", modifiers: .command)
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                let current = reports[key(range)]
                let previous = current == nil && failures[key(range)] == nil ? shownBefore.flatMap { reports[$0] } : nil
                if let report = current ?? previous {
                    // The last good report stays, with what went wrong loading it again.
                    if current != nil, let failure = failures[key(range)] {
                        failureNote(failure)
                    }
                    content(report, waiting: current == nil)
                        .transition(.opacity)
                } else if let failure = failures[key(range)] {
                    ContentUnavailableView {
                        Label("Couldn't Load Charts", systemImage: "chart.bar.xaxis")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again") { Task { await refresh(range) } }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    // The first load: grey blocks where the period will be,
                    // so nothing moves when it arrives.
                    content(.blank(range), waiting: false)
                        .redacted(reason: .placeholder)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text("Loading"))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .animation(.settle, value: range)
        .animation(.settle, value: reports[key(range)])
        .task(id: TaskKey(range: range, refreshID: refreshID, source: sourceLabel)) { await refresh(range) }
        .onChange(of: range) { old, _ in
            // Only a period that was on screen; one left before it loaded
            // leaves the one before it.
            if reports[key(old)] != nil { shownBefore = key(old) }
        }
        .onChange(of: sourceLabel) {
            reports = reports.filter { $0.key.source == sourceLabel }
            failures = failures.filter { $0.key.source == sourceLabel }
        }
        #if os(iOS)
        .refreshable { await refresh(range) }
        #endif
    }

    private struct TaskKey: Hashable {
        let range: ReportRange
        let refreshID: Int
        let source: String
    }

    private func failureNote(_ failure: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.statusAttention)
                .accessibilityHidden(true)
            Text(failure)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Try Again") { Task { await refresh(range) } }
                .buttonStyle(.borderless)
                .disabled(loading.contains(key(range)))
        }
        .font(.callout)
    }

    /// `waiting`: `report` is the period shown before, dimmed while the
    /// chosen one loads; the spinner says so.
    @ViewBuilder
    private func content(_ report: ListeningReport, waiting: Bool) -> some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 16) {
                headline(report, waiting: waiting)
                ActivityChart(report: report).frame(height: 170).dimmed(waiting)
                note(report).dimmed(waiting)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            top(report)
                .dimmed(waiting)
                .frame(width: 290)
        }
        #else
        headline(report, waiting: waiting)
        ActivityChart(report: report).frame(height: 150).dimmed(waiting)
        note(report).dimmed(waiting)
        top(report).dimmed(waiting)
        #endif
        Text(report.fromStatistics ? "From ListenBrainz's statistics, which update about once a day." : sourceLabel)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .dimmed(waiting)
    }

    private func headline(_ report: ListeningReport, waiting: Bool) -> some View {
        // At accessibility sizes the count and its word don't fit side by side.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                layout {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(report.plays, format: .number)
                        // Only the newest plays could be counted; there are more.
                        if report.playsAreLowerBound {
                            Text("+")
                        }
                    }
                    .font(.largeTitle.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    Text(report.plays == 1 ? "scrobble" : "scrobbles")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .dimmed(waiting)
                Spacer()
                if waiting || loading.contains(key(range)) {
                    ProgressView().controlSize(.small)
                }
            }
            FactsRow(period: DayLabel.period(report, calendar: .reports), facts: ChartFacts.facts(report, now: Date()))
                .foregroundStyle(.secondary)
                .dimmed(waiting)
        }
        .accessibilityElement(children: .combine)
    }

    /// Dates in the reports' calendar, so a month or year reads as the one
    /// that was counted.
    static var reportStyle: Date.FormatStyle {
        let calendar = Calendar.reports
        return Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
    }

    @ViewBuilder
    private func note(_ report: ListeningReport) -> some View {
        if let sample = report.sampleSize {
            let wait = report.range == .year || report.range == .allTime ? " until ListenBrainz's statistics are ready" : ""
            Text("Counts your latest \(sample.formatted()) listens\(wait).")
                .font(.callout)
                .monospacedDigit()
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
            // Its words are known before the plays are, so they show at once.
            .unredacted()

            let rows = topRows(report)
            if rows.isEmpty {
                Text(emptyTopMessage(report))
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
        .animation(.settle, value: kind)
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

    /// Why a top list is empty. Counted plays always have artists and
    /// tracks but can lack albums; ListenBrainz may not have counted a list yet.
    private func emptyTopMessage(_ report: ListeningReport) -> String {
        guard report.plays > 0 else { return "Nothing scrobbled yet." }
        let things = kind.name.lowercased()
        if kind != .albums, report.fromStatistics {
            return "ListenBrainz hasn't counted top \(things) for this period yet."
        }
        return "No \(things) in these plays."
    }

    private func refresh(_ range: ReportRange) async {
        // The source this load is for, even if it changes before it finishes.
        let slot = key(range)
        loading.insert(slot)
        defer { loading.remove(slot) }
        do {
            let report = try await load(range)
            reports[slot] = report
            failures[slot] = nil
        } catch is CancellationError {
        } catch {
            if (error as? URLError)?.code == .cancelled { return }
            failures[slot] = ChartFailure.text(for: error, fromListenBrainz: fromListenBrainz)
        }
    }
}

private extension ListeningReport {
    /// What the first load is drawn from, as grey blocks: a count and five
    /// rows of usual length, and no bars.
    static func blank(_ range: ReportRange) -> ListeningReport {
        let now = Date()
        let calendar = Calendar.reports
        let component: Calendar.Component = switch range {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year, .allTime: .year
        }
        let period = calendar.dateInterval(of: component, for: now) ?? DateInterval(start: now, duration: 86_400)
        let titles = ["Artist or album", "A longer artist name", "Some artist", "Another artist name", "Artist name"]
        return ListeningReport(
            range: range, period: period, plays: 100,
            activity: slices(of: period, by: range.slice, calendar: calendar).map { ActivityBucket(start: $0, plays: 0) },
            topArtists: titles.map { ArtistCount(name: $0, listens: 0) },
            topAlbums: titles.map { AlbumCount(album: $0, artist: "Artist", listens: 0) },
            topTracks: titles.map { TrackCount(track: $0, artist: "Artist", listens: 0) },
            fromStatistics: false
        )
    }
}

private extension View {
    /// The period shown before, faded and out of VoiceOver's way while the
    /// chosen one loads.
    func dimmed(_ waiting: Bool) -> some View {
        opacity(waiting ? 0.35 : 1).accessibilityHidden(waiting)
    }
}

/// What a chart says when its period can't load: the source that failed.
enum ChartFailure {
    static let local = "Couldn't read your plays on this device."

    static func text(for error: Error, fromListenBrainz: Bool) -> String {
        fromListenBrainz ? ConnectionMessage.text(for: error, service: "ListenBrainz") : local
    }
}

/// The words of the facts row, apart from the view: "23 a day",
/// "Busiest: Saturday", and the widest each period can say.
enum ChartFacts {
    /// A period's widest label and facts.
    struct Row: Equatable, Sendable {
        let range: ReportRange
        let period: String
        let facts: [String]
    }

    /// "23 a day", "4.5 a day".
    static func perDay(_ perDay: Double) -> String {
        perDay >= 10
            ? "\(Int(perDay.rounded()).formatted()) a day"
            : "\(perDay.formatted(.number.precision(.fractionLength(0...1)))) a day"
    }

    /// "Busiest: 10 PM", "Busiest: Saturday", "Busiest: Dec 6",
    /// "Busiest: September", "Busiest: 2025".
    static func busiest(_ date: Date, _ range: ReportRange, calendar: Calendar = .reports) -> String {
        let style = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
        let name = switch range {
        case .day: date.formatted(style.hour())
        case .week: date.formatted(style.weekday(.wide))
        case .month: date.formatted(style.month(.abbreviated).day())
        case .year: date.formatted(style.month(.wide))
        case .allTime: date.formatted(style.year())
        }
        return "Busiest: \(name)"
    }

    /// "23 a day" and "Busiest: Saturday": what Last.fm's reports lead with.
    static func facts(_ report: ListeningReport, now: Date, calendar: Calendar = .reports) -> [String] {
        guard report.plays > 0 else { return [] }
        var facts: [String] = []
        if let perDay = report.averagePerDay(now: now, calendar: calendar) {
            facts.append(self.perDay(perDay))
        }
        // The busiest slice of a sample says little about the whole period.
        if report.sampleSize == nil, let busiest = report.activity.max(by: { $0.plays < $1.plays }),
           busiest.plays > 0, report.activity.count > 1 {
            facts.append(self.busiest(busiest.start, report.range, calendar: calendar))
        }
        return facts
    }

    /// For each period, the widest label and facts it can show in the year
    /// of `now`, by `width`. A daily average is given three digits.
    static func widest(now: Date, calendar: Calendar = .reports, width: (String) -> CGFloat) -> [Row] {
        let locale = calendar.locale ?? .current
        guard let year = calendar.dateInterval(of: .year, for: now),
              let today = calendar.dateInterval(of: .day, for: now) else { return [] }
        let days = ListeningReport.slices(of: year, by: .day, calendar: calendar)
        let months = ListeningReport.slices(of: year, by: .month, calendar: calendar)
        let hours = ListeningReport.slices(of: today, by: .hour, calendar: calendar)
        let weekdays = DayLabel.week(containing: now, calendar: calendar)

        func widest(_ texts: [String]) -> String {
            texts.max { width($0) < width($1) } ?? ""
        }
        func period(_ range: ReportRange, of component: Calendar.Component, at dates: [Date]) -> String {
            widest(dates.compactMap { calendar.dateInterval(of: component, for: $0) }
                .map { DayLabel.period(range, $0, calendar: calendar, locale: locale) })
        }
        func busiest(_ range: ReportRange, at dates: [Date]) -> String {
            widest(dates.map { self.busiest($0, range, calendar: calendar) })
        }
        let perDay = self.perDay(999)
        return [
            Row(range: .day, period: period(.day, of: .day, at: days), facts: [busiest(.day, at: hours)]),
            Row(range: .week, period: period(.week, of: .weekOfYear, at: days),
                facts: [perDay, busiest(.week, at: weekdays)]),
            Row(range: .month, period: period(.month, of: .month, at: months),
                facts: [perDay, busiest(.month, at: days)]),
            Row(range: .year, period: DayLabel.period(.year, year, calendar: calendar, locale: locale),
                facts: [perDay, busiest(.year, at: months)]),
            Row(range: .allTime, period: DayLabel.period(.allTime, year, calendar: calendar, locale: locale),
                facts: [perDay, busiest(.allTime, at: [year.start])]),
        ]
    }

    /// `widest`, measured once in the system font with even digits, as the
    /// row draws them. Only which text is widest matters, not its size.
    static let templates: [Row] = {
        #if canImport(UIKit)
        let font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        #else
        let font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        #endif
        return widest(now: Date()) { ($0 as NSString).size(withAttributes: [.font: font]).width }
    }()
}

/// The period and its facts ("Dec 6 to 12 · 23 a day · Busiest: Saturday").
/// Laid out for the widest any period can say (`ChartFacts.templates`), so
/// switching periods never moves the chart under it and no fact is ever cut
/// short: on one line when every period's widest fits; otherwise the facts
/// go under the period, for every period; at accessibility sizes each fact
/// gets a line. Decided by the text size and the width, never by what this
/// period says. Hidden templates keep the room of facts a period lacks
/// (a day has no daily average, an empty period no facts at all).
struct FactsRow: View {
    let period: String
    let facts: [String]
    var templates: [ChartFacts.Row] = ChartFacts.templates
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    oneLine
                    twoLines
                    stacked
                }
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Facts one after the other, "23 a day · Busiest: Saturday".
    static func line(_ facts: [String]) -> String {
        facts.joined(separator: " · ")
    }

    /// `text` on one line, in room for the widest of `widest`.
    private func slot(_ text: String, among widest: [String]) -> some View {
        ZStack(alignment: .leading) {
            ForEach(Array(widest.enumerated()), id: \.offset) { Text($0.element).lineLimit(1).fixedSize().hidden() }
                .accessibilityHidden(true)
            Text(text).lineLimit(1)
        }
    }

    private var oneLine: some View {
        slot(Self.line([period] + facts), among: templates.map { Self.line([$0.period] + $0.facts) })
    }

    private var twoLines: some View {
        VStack(alignment: .leading, spacing: 2) {
            slot(period, among: templates.map(\.period))
            slot(Self.line(facts), among: templates.map { Self.line($0.facts) })
        }
    }

    private var stacked: some View {
        let slots = templates.map(\.facts.count).max() ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            wrapped(period, among: templates.map(\.period))
            ForEach(0..<slots, id: \.self) { slot in
                wrapped(slot < facts.count ? facts[slot] : "",
                        among: templates.filter { $0.facts.count > slot }.map { $0.facts[slot] })
            }
        }
    }

    /// `text` on as many lines as it needs, in room for the tallest of
    /// `tallest`.
    private func wrapped(_ text: String, among tallest: [String]) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(tallest.enumerated()), id: \.offset) {
                Text($0.element).fixedSize(horizontal: false, vertical: true).hidden()
            }
            .accessibilityHidden(true)
            if !text.isEmpty {
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The activity chart's y-axis, apart from the view.
enum ChartAxis {
    /// A y-axis set by hand: from 0 to `top`, marked at `marks`.
    struct EmptyY: Equatable {
        let top: Int
        let marks: [Int]
    }

    /// A period without plays still gets an axis, 0 to 4 marked at 0, 2
    /// and 4, so its labels and gridlines sit where a period with plays has
    /// them and the plot keeps its width. Nil once there are plays: the
    /// chart picks the axis.
    static func emptyY(for activity: [ActivityBucket]) -> EmptyY? {
        activity.contains { $0.plays > 0 } ? nil : EmptyY(top: 4, marks: [0, 2, 4])
    }

    /// How many hours, days or months lie between two x-axis labels. At
    /// accessibility sizes the labels are fewer so none touch: "12 AM" and
    /// "6 AM" overlap in a Day chart, and twelve months in a Year chart.
    static func labelStride(for range: ReportRange, accessibilitySize: Bool) -> Int {
        switch range {
        case .day: accessibilitySize ? 12 : 6
        case .week: 1
        case .month: accessibilitySize ? 14 : 7
        case .year: accessibilitySize ? 3 : 1
        case .allTime: 1
        }
    }
}

/// Scrobbles per hour, day, month or year of the period.
struct ActivityChart: View {
    let report: ListeningReport
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let emptyY = ChartAxis.emptyY(for: report.activity)
        Chart(report.activity, id: \.start) { bucket in
            BarMark(
                x: .value("When", bucket.start, unit: report.range.slice, calendar: .reports),
                y: .value("Scrobbles", bucket.plays),
                width: barWidth
            )
            .foregroundStyle(Color.accentFill)
            .cornerRadius(2)
        }
        // Chosen by the chart once there are plays; reaching `top` without.
        .chartYScale(domain: .automatic(includesZero: true, dataType: Int.self) { values in
            if let emptyY { values.append(emptyY.top) }
        })
        .chartXAxis {
            AxisMarks(values: axisValues) { _ in
                AxisValueLabel(format: axisFormat, centered: report.range != .day && report.range != .month)
            }
        }
        .chartYAxis {
            if let emptyY {
                AxisMarks(position: .trailing, values: emptyY.marks) { yMark($0) }
            } else {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { yMark($0) }
            }
        }
        .accessibilityLabel("Scrobbles over \(report.range == .day ? "the day" : "the period")")
    }

    @AxisMarkBuilder
    private func yMark(_ value: AxisValue) -> some AxisMark {
        AxisGridLine()
        AxisValueLabel {
            if let plays = value.as(Double.self), plays == plays.rounded() {
                AxisCount(plays: Int(plays))
            }
        }
    }

    private var axisValues: AxisMarkValues {
        let calendar = Calendar.reports
        let every = ChartAxis.labelStride(for: report.range, accessibilitySize: dynamicTypeSize.isAccessibilitySize)
        return switch report.range {
        case .day: .stride(by: .hour, count: every, calendar: calendar)
        case .week: .stride(by: .day, count: every, calendar: calendar)
        case .month: .stride(by: .day, count: every, calendar: calendar)
        case .year: .stride(by: .month, count: every, calendar: calendar)
        // A label per year (every few years for a long history); automatic
        // marks fall several to a year and all read the same year.
        case .allTime: .stride(by: .year, count: max(1, Int((Double(report.activity.count) / 6).rounded(.up))),
                               calendar: calendar)
        }
    }

    /// A year or two of history would be one or two bars as wide as the chart.
    private var barWidth: MarkDimension {
        report.range == .allTime && report.activity.count < 3 ? .fixed(36) : .automatic
    }

    private var axisFormat: Date.FormatStyle {
        let style = ChartsView.reportStyle
        return switch report.range {
        case .day: style.hour()
        case .week: style.weekday(.narrow)
        case .month: style.day()
        case .year: style.month(.narrow)
        case .allTime: style.year()
        }
    }
}

/// A count on the chart's side, in a slot as wide as "000K" whatever the
/// count, so 5 and 1,000 leave the bars where they are.
private struct AxisCount: View {
    let plays: Int

    var body: some View {
        ZStack(alignment: .leading) {
            Text(verbatim: "000K").hidden()
            Text(plays, format: .number.notation(.compactName))
        }
        .font(.caption2)
        .monospacedDigit()
        .lineLimit(1)
    }
}

/// A ranked row with a bar sized against the first row, as on Last.fm. The
/// bar is square at both ends and has no least length, so half the plays is
/// half the bar.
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Two lines at accessibility sizes, so a long title isn't cut after one.
    private var titleLines: Int { dynamicTypeSize.isAccessibilitySize ? 2 : 1 }

    var body: some View {
        // Beside a cover the rank is centred on it. Without one it shares
        // the title's baseline: centred, it would sit low, because the bar
        // under the title counts as height.
        HStack(alignment: showsArtwork ? .center : .firstTextBaseline, spacing: 10) {
            // As wide as "00" in this font, so row 10's title lines up with row 9's.
            Text(verbatim: "00")
                .hidden()
                .overlay(alignment: .trailing) {
                    Text(rank, format: .number)
                        .foregroundStyle(.secondary)
                }
                .font(.callout.weight(.semibold).monospacedDigit())
            if showsArtwork {
                ArtworkView(releaseMBID: row.releaseMBID, size: 38)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(.callout.weight(.medium)).lineLimit(titleLines)
                        if let subtitle = row.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(titleLines)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(row.count, format: .number)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    Rectangle()
                        .fill(Color.accentFill)
                        .frame(width: proxy.size.width * CGFloat(row.count) / CGFloat(most))
                }
                .frame(height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(rank). \(row.title)\(row.subtitle.map { ", \($0)" } ?? ""), \(row.count) \(row.count == 1 ? "scrobble" : "scrobbles")"))
    }
}
