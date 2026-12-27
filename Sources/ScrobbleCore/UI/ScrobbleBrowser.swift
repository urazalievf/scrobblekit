import Combine
import SwiftData
import SwiftUI

/// This device's scrobbles a day at a time: a week strip to pick the day,
/// then that day's plays, newest first. Earlier weeks are a tap away
/// instead of at the bottom of one long list.
///
/// Rows show send badges for `\.connectedServices`; set it on this view
/// or above.
public struct ScrobbleBrowser<Header: View, Actions: View>: View {
    @State private var day = BrowserDays.firstDay()
    /// Today as of the last check. It moves on at midnight, when the time
    /// zone changes and when the app comes back, taking `day` with it when
    /// today was showing.
    @State private var today = Calendar.current.startOfDay(for: Date())
    @Environment(\.scenePhase) private var scenePhase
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
        // `day` is a stored midnight; after a time-zone change it's no
        // longer midnight here, so the day it falls on is what's shown.
        let shown = calendar.startOfDay(for: day)
        let week = calendar.dateInterval(of: .weekOfYear, for: shown) ?? DateInterval(start: shown, duration: 7 * 86_400)
        List {
            header
            WeekSections(week: week, day: $day, today: today, actions: actions)
                .id(week.start)
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            catchUpWithToday()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: RunLoop.main)) { _ in
            catchUpWithToday()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { catchUpWithToday() }
        }
    }

    private func catchUpWithToday() {
        let now = Calendar.current.startOfDay(for: Date())
        guard now != today else { return }
        day = BrowserDays.day(day, afterTodayMovedFrom: today, to: now)
        today = now
    }
}

/// The day and week arithmetic behind the browser, apart from the views.
enum BrowserDays {
    /// Today. In debug builds `-ScrobbleKitWeeksBack <n>` starts that many
    /// weeks back instead, for screenshots of an earlier week.
    static func firstDay(calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: Date())
        #if DEBUG
        let weeks = UserDefaults.standard.integer(forKey: "ScrobbleKitWeeksBack")
        if weeks > 0, let day = calendar.date(byAdding: .weekOfYear, value: -weeks, to: today) { return day }
        #endif
        return today
    }

    /// Whether `week` holds `date`. Weeks are half-open: last week's
    /// interval ends at the first moment of this one, which belongs to this
    /// week only (`DateInterval.contains` counts it in both).
    static func week(_ week: DateInterval, holds date: Date) -> Bool {
        week.start <= date && date < week.end
    }

    /// "This Week", "Last Week", or its days, "Nov 22 to 28".
    static func title(of week: DateInterval, today: Date, calendar: Calendar, locale: Locale = .current) -> String {
        if self.week(week, holds: today) { return "This Week" }
        if let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: today), self.week(week, holds: lastWeek) {
            return "Last Week"
        }
        return DayLabel.days(week, calendar: calendar, locale: locale)
    }

    /// The day to show after moving `weeks` from `week`: the most recent
    /// day there that isn't in the future, its last day or today.
    static func day(moving weeks: Int, from week: DateInterval, today: Date, calendar: Calendar) -> Date? {
        guard let target = calendar.date(byAdding: .weekOfYear, value: weeks, to: week.start),
              let lastDay = DayLabel.week(containing: target, calendar: calendar).last else { return nil }
        return min(lastDay, today)
    }

    /// The day to show once today has moved on: the new today when the old
    /// one was showing, else the day that was picked.
    static func day(_ day: Date, afterTodayMovedFrom oldToday: Date, to newToday: Date) -> Date {
        day == oldToday ? newToday : min(day, newToday)
    }

    /// What an empty day says: "Nothing scrobbled yesterday.",
    /// "Nothing scrobbled on Thursday."
    static func emptyMessage(for day: Date, today: Date, calendar: Calendar, locale: Locale = .current) -> String {
        switch DayLabel.daysBetween(day, today, calendar: calendar) {
        case ...0: "Nothing scrobbled yet today. Play something in Apple Music."
        case 1: "Nothing scrobbled yesterday."
        default: "Nothing scrobbled on \(DayLabel.title(for: day, now: today, calendar: calendar, locale: locale))."
        }
    }
}

/// The week strip and the chosen day's plays, for one week's records.
private struct WeekSections<Actions: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query private var records: [ScrobbleRecord]
    @Binding var day: Date
    let week: DateInterval
    let today: Date
    let actions: (ScrobbleRecord) -> Actions

    init(week: DateInterval, day: Binding<Date>, today: Date, actions: @escaping (ScrobbleRecord) -> Actions) {
        let start = week.start
        let end = week.end
        _records = Query(filter: #Predicate<ScrobbleRecord> { $0.listenedAt >= start && $0.listenedAt < end },
                         sort: \.listenedAt, order: .reverse)
        _day = day
        self.week = week
        self.today = today
        self.actions = actions
    }

    var body: some View {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: records) { calendar.startOfDay(for: $0.listenedAt) }
        let shown = calendar.startOfDay(for: day)
        let plays = byDay[shown] ?? []

        Section {
            WeekStrip(week: week, counts: byDay.mapValues(\.count), day: $day, today: today)
        }

        Section {
            if plays.isEmpty {
                Text(BrowserDays.emptyMessage(for: shown, today: today, calendar: calendar))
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
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    // The count gets a line of its own rather than breaking
                    // "scrobbles" beside the day. The line stays on a day
                    // without plays, so the header keeps its height.
                    VStack(alignment: .leading, spacing: 2) {
                        dayTitle(shown)
                        playCount(plays.count)
                            .opacity(plays.isEmpty ? 0 : 1)
                            .accessibilityHidden(plays.isEmpty)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        dayTitle(shown)
                        Spacer()
                        if !plays.isEmpty {
                            playCount(plays.count)
                        }
                    }
                }
            }
            .textCase(nil)
        }
        .animation(.settle, value: plays.map(\.id))
    }

    private func dayTitle(_ day: Date) -> some View {
        Text(DayLabel.title(for: day, now: today))
            .font(.headline)
            .foregroundStyle(.primary)
    }

    private func playCount(_ count: Int) -> some View {
        Text("\(count.formatted()) \(count == 1 ? "scrobble" : "scrobbles")")
            .font(.caption.monospacedDigit())
            // `Color.secondary`, not `.secondary`: a list header's text is
            // already grey, and a grey of that grey can't be read.
            .foregroundStyle(Color.secondary)
    }
}

/// Seven days with their scrobble counts; tap a day to show it, or move a
/// week back or forward.
struct WeekStrip: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let week: DateInterval
    let counts: [Date: Int]
    @Binding var day: Date
    let today: Date

    var body: some View {
        let calendar = Calendar.current
        let shown = calendar.startOfDay(for: day)
        let days = DayLabel.week(containing: week.start, calendar: calendar)
        let isThisWeek = BrowserDays.week(week, holds: today)
        let most = max(1, counts.values.max() ?? 1)

        VStack(spacing: 12) {
            // The title takes the width it needs, and two flexible slots
            // either side share the rest: with room to spare the title sits
            // in the middle; when space is short it can sit a few points off
            // it, since "Today" never shrinks, but it's never cut. "Today"
            // keeps its place in this week too, just hidden. From xxxLarge
            // text the title gets a line of its own, above the buttons.
            Group {
                if titleOnItsOwnLine {
                    VStack(spacing: 8) {
                        title(calendar: calendar)
                        HStack(spacing: 12) {
                            previousButton
                            Spacer(minLength: 0)
                            todayButton(isThisWeek: isThisWeek)
                            nextButton(isThisWeek: isThisWeek)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        // As wide as the other side (Today and next, hidden
                        // here), so the title sits in the middle, not off it.
                        ZStack(alignment: .leading) {
                            HStack(spacing: 12) {
                                todayButton(isThisWeek: true)
                                nextButton(isThisWeek: true)
                            }
                            .hidden()
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                            HStack(spacing: 12) {
                                previousButton
                                Spacer(minLength: 0)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        title(calendar: calendar)
                            .layoutPriority(1)
                        HStack(spacing: 12) {
                            Spacer(minLength: 0)
                            todayButton(isThisWeek: isThisWeek)
                            nextButton(isThisWeek: isThisWeek)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .buttonStyle(.borderless)

            // Seven equal columns, tops in line. A compact control: its
            // text stops growing at xxxLarge, where seven days still fit
            // across a small iPhone with whole numbers. Each day's date and
            // count are in its VoiceOver label, and the chosen day's are in
            // the list's header at full size.
            HStack(alignment: .top, spacing: 0) {
                ForEach(days, id: \.self) { date in
                    DayCell(date: date, plays: counts[date] ?? 0, most: most,
                            isSelected: date == shown, isToday: date == today, isFuture: date > today) {
                        day = date
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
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
        .animation(.settle, value: day)
    }

    private var titleOnItsOwnLine: Bool { dynamicTypeSize >= .xxxLarge }

    private func title(calendar: Calendar) -> some View {
        VStack(spacing: 1) {
            Text(BrowserDays.title(of: week, today: today, calendar: calendar))
                .font(.headline)
                .lineLimit(titleOnItsOwnLine ? 2 : 1)
                .multilineTextAlignment(.center)
            let total = counts.values.reduce(0, +)
            Text("\(total.formatted()) \(total == 1 ? "scrobble" : "scrobbles")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var previousButton: some View {
        Button { move(by: -1) } label: {
            Image(systemName: "chevron.left")
        }
        .accessibilityLabel("Previous week")
    }

    private func todayButton(isThisWeek: Bool) -> some View {
        Button("Today") { day = today }
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .opacity(isThisWeek ? 0 : 1)
            .disabled(isThisWeek)
            .accessibilityHidden(isThisWeek)
    }

    private func nextButton(isThisWeek: Bool) -> some View {
        Button { move(by: 1) } label: {
            Image(systemName: "chevron.right")
        }
        .disabled(isThisWeek)
        .accessibilityLabel("Next week")
    }

    /// Shows the most recent day of the week before or after that isn't in
    /// the future: its last day, or today in this week.
    private func move(by weeks: Int) {
        if let target = BrowserDays.day(moving: weeks, from: week, today: today, calendar: .current) {
            day = target
        }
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
                    .lineLimit(1)
                Text(date.formatted(.dateTime.day()))
                    .font(.callout.weight(isSelected || isToday ? .bold : .medium).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    // Large text shrinks to fit the circle rather than turning into "…".
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(2)
                    .frame(width: 34, height: 34)
                    .background {
                        // Today has a ring, so its number isn't told apart
                        // by colour alone.
                        if isSelected {
                            Circle().fill(Color.accentFill)
                        } else if isToday {
                            Circle().strokeBorder(Color.accentFill, lineWidth: 1.5)
                        }
                    }
                // How busy the day was: half the plays is half the bar, and
                // a day without plays has none, only its room.
                Rectangle()
                    .fill(Color.accentFill)
                    .frame(width: 22 * CGFloat(plays) / CGFloat(most), height: 3)
                    .frame(width: 22)
                // One line: a count never splits a digit per line.
                Text(plays > 0 ? plays.formatted() : " ")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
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
