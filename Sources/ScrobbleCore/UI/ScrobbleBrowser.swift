import SwiftData
import SwiftUI

/// This device's scrobbles a day at a time: a week strip to pick the day,
/// then that day's plays, newest first. Earlier weeks are a tap away
/// instead of at the bottom of one long list.
public struct ScrobbleBrowser<Header: View, Actions: View>: View {
    @State private var day = Calendar.current.startOfDay(for: Date())
    private let header: Header
    private let actions: (ScrobbleRecord) -> Actions

    /// `header` goes above the week (sections of the same list); `actions`
    /// are a play's swipe and context menu actions.
    public init(@ViewBuilder header: () -> Header, @ViewBuilder actions: @escaping (ScrobbleRecord) -> Actions) {
        self.header = header()
        self.actions = actions
    }

    public var body: some View {
        let calendar = Calendar.current
        let week = calendar.dateInterval(of: .weekOfYear, for: day) ?? DateInterval(start: day, duration: 7 * 86_400)
        List {
            header
            WeekSections(week: week, day: $day, actions: actions)
                .id(week.start)
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }
}

/// The week strip and the chosen day's plays, for one week's records.
private struct WeekSections<Actions: View>: View {
    @Query private var records: [ScrobbleRecord]
    @Binding var day: Date
    let week: DateInterval
    let actions: (ScrobbleRecord) -> Actions

    init(week: DateInterval, day: Binding<Date>, actions: @escaping (ScrobbleRecord) -> Actions) {
        let start = week.start
        let end = week.end
        _records = Query(filter: #Predicate<ScrobbleRecord> { $0.listenedAt >= start && $0.listenedAt < end },
                         sort: \.listenedAt, order: .reverse)
        _day = day
        self.week = week
        self.actions = actions
    }

    var body: some View {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: records) { calendar.startOfDay(for: $0.listenedAt) }
        let plays = byDay[day] ?? []

        Section {
            WeekStrip(week: week, counts: byDay.mapValues(\.count), day: $day)
        }

        Section {
            if plays.isEmpty {
                Text(calendar.isDateInToday(day) ? "Nothing scrobbled yet today. Play something in Apple Music."
                     : "Nothing scrobbled on \(DayLabel.title(for: day)).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(plays) { record in
                    ScrobbleRowView(record: record, artworkSize: 42, time: .clock)
                        .swipeActions(edge: .trailing) { actions(record) }
                        .contextMenu { actions(record) }
                }
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text(DayLabel.title(for: day))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                if !plays.isEmpty {
                    Text("\(plays.count) \(plays.count == 1 ? "scrobble" : "scrobbles")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(plays.count)))
                }
            }
            .textCase(nil)
        }
        .animation(.smooth, value: plays.map(\.id))
    }
}

/// Seven days with their scrobble counts; tap a day to show it, or move a
/// week back or forward.
struct WeekStrip: View {
    let week: DateInterval
    let counts: [Date: Int]
    @Binding var day: Date

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let days = DayLabel.week(containing: week.start, calendar: calendar)
        let isThisWeek = week.contains(today)
        let most = max(1, counts.values.max() ?? 1)

        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button { move(by: -1) } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("Previous week")
                Spacer()
                VStack(spacing: 1) {
                    Text(title(isThisWeek: isThisWeek, today: today)).font(.headline)
                    let total = counts.values.reduce(0, +)
                    Text("\(total) \(total == 1 ? "scrobble" : "scrobbles")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !isThisWeek {
                    Button("Today") { day = today }
                        .font(.callout.weight(.semibold))
                }
                Button { move(by: 1) } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(isThisWeek)
                .accessibilityLabel("Next week")
            }
            .buttonStyle(.borderless)

            HStack(spacing: 0) {
                ForEach(days, id: \.self) { date in
                    DayCell(date: date, plays: counts[date] ?? 0, most: most,
                            isSelected: date == day, isToday: date == today, isFuture: date > today) {
                        day = date
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.vertical, 6)
        #if os(iOS)
        .contentShape(Rectangle())
        // Alongside the list's scrolling, so a vertical drag here still scrolls.
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { value in
            let width = value.translation.width
            guard abs(width) > 60, abs(width) > 2 * abs(value.translation.height) else { return }
            if width > 0 { move(by: -1) } else if !isThisWeek { move(by: 1) }
        })
        #endif
        .animation(.smooth, value: day)
    }

    private func title(isThisWeek: Bool, today: Date) -> String {
        if isThisWeek { return "This Week" }
        let calendar = Calendar.current
        if let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: today), week.contains(lastWeek) {
            return "Last Week"
        }
        return DayLabel.days(week)
    }

    /// Shows the most recent day of the week before or after that isn't in
    /// the future: its last day, or today in this week.
    private func move(by weeks: Int) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let target = calendar.date(byAdding: .weekOfYear, value: weeks, to: week.start),
              let lastDay = DayLabel.week(containing: target, calendar: calendar).last else { return }
        day = min(lastDay, today)
    }
}

private struct DayCell: View {
    let date: Date
    let plays: Int
    let most: Int
    let isSelected: Bool
    let isToday: Bool
    let isFuture: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 5) {
                Text(date.formatted(.dateTime.weekday(.narrow)))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(date.formatted(.dateTime.day()))
                    .font(.callout.weight(isSelected || isToday ? .bold : .medium).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.white : isToday ? Color.accentColor : Color.primary)
                    .frame(width: 34, height: 34)
                    .background {
                        Circle().fill(isSelected ? Color.accentColor : Color.clear)
                    }
                // A small bar for how busy the day was.
                Capsule()
                    .fill(plays > 0 ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.2))
                    .frame(width: 4 + 18 * CGFloat(plays) / CGFloat(most), height: 4)
                Text(plays > 0 ? "\(plays)" : " ")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isFuture)
        .opacity(isFuture ? 0.35 : 1)
        .accessibilityLabel(Text("\(DayLabel.title(for: date)), \(plays) \(plays == 1 ? "scrobble" : "scrobbles")"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
