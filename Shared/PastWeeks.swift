import Foundation

/// How much of one limit a weekly window used.
struct PastWeekUsage: Equatable, Sendable {
    /// The highest reading in the window. Usage only rises within a window, so this is where the week ended up.
    let percent: Double
    /// True when no reading came near the end of the window (the Mac was asleep or the app was closed), so the week
    /// may have ended higher.
    let isLowerBound: Bool

    /// "83%", or "≥ 83%" when the week may have ended higher. Rounded down, so 99.6% never passes for a limit that
    /// was hit.
    var text: String {
        "\(isLowerBound ? "≥ " : "")\(Int(percent.rounded(.down)))%"
    }
}

/// One weekly window, for the dashboard's "Past weeks" view: how much of each weekly limit it used before it reset.
struct PastWeek: Identifiable, Equatable, Sendable {
    var id: Date { end }
    /// One week before the reset.
    let start: Date
    /// When the window reset, or will reset for the week in progress.
    let end: Date
    /// True for the week that hasn't reset yet, whose numbers are "so far".
    let isCurrent: Bool
    /// Each limit's usage. Empty for a week with no readings at all, which still takes its place in the list.
    var used: [LimitKind: PastWeekUsage] = [:]

    var hasReadings: Bool { !used.isEmpty }

    /// Midnight on the first day of the month most of the week's days fall in, which is the month it's shown under.
    func month(in calendar: Calendar) -> Date {
        let middle = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
        return calendar.dateInterval(of: .month, for: middle)?.start ?? middle
    }

    /// "Sep 4 – 11", or "Sep 25 – Oct 2" when the week crosses into another month.
    func rangeText(calendar: Calendar, locale: Locale = .current) -> String {
        let sameMonth = calendar.isDate(start, equalTo: end, toGranularity: .month)
        let endStyle = sameMonth ? Self.style(.dateTime.day(), calendar, locale) : Self.style(.dateTime.month(.abbreviated).day(), calendar, locale)
        return "\(startText(calendar: calendar, locale: locale)) – \(end.formatted(endStyle))"
    }

    /// "Sep 25": the day the week started.
    func startText(calendar: Calendar, locale: Locale = .current) -> String {
        start.formatted(Self.style(.dateTime.month(.abbreviated).day(), calendar, locale))
    }

    private static func style(_ base: Date.FormatStyle, _ calendar: Calendar, _ locale: Locale) -> Date.FormatStyle {
        var style = base
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return style.locale(locale)
    }
}

/// The weeks shown under one month.
struct PastWeekMonth: Identifiable, Equatable, Sendable {
    var id: Date { month }
    /// Midnight on the first day of the month.
    let month: Date
    /// Oldest first.
    let weeks: [PastWeek]

    /// The average across the month's finished weeks with a reading of this limit, or nil when there are none.
    func average(_ kind: LimitKind) -> Double? {
        let values = finished(kind)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    func finishedWeeks(_ kind: LimitKind) -> Int { finished(kind).count }

    private func finished(_ kind: LimitKind) -> [Double] {
        weeks.filter { !$0.isCurrent }.compactMap { $0.used[kind]?.percent }
    }
}

extension UsageHistoryAnalysis {
    /// Every weekly window the readings reach, oldest first, with how much of each limit in `kinds` it used.
    ///
    /// The weeks follow the reset times of the weekly limit for all models (or, without it, the first limit that has
    /// some). Another limit's window counts toward the week its own reset falls closest to. Weeks without a single
    /// reading still take their place, so gaps show as gaps. Readings without a reset time can't be placed and are
    /// left out.
    static func pastWeeks(_ samples: [UsageSample], kinds: [LimitKind], now: Date) -> [PastWeek] {
        let sorted = samples.sorted { $0.at < $1.at }
        let length = LimitKind.weekly.windowLength
        let candidates = [LimitKind.weekly] + kinds.filter { $0 != .weekly && $0 != .fiveHour }
        guard let anchor = candidates.first(where: { kind in sorted.contains { $0.reset(for: kind) != nil && $0.value(for: kind) != nil } })
        else { return [] }

        var weeks: [PastWeek] = []
        for reset in windows(of: anchor, in: sorted).map(\.reset).sorted() {
            if let last = weeks.last {
                // A whole week (give or take a day) with no readings gets an empty place of its own.
                var next = last.end.addingTimeInterval(length)
                while reset.timeIntervalSince(next) > 86_400 {
                    weeks.append(PastWeek(start: next.addingTimeInterval(-length), end: next, isCurrent: next > now))
                    next = next.addingTimeInterval(length)
                }
            }
            weeks.append(PastWeek(start: reset.addingTimeInterval(-length), end: reset, isCurrent: reset > now))
        }

        var placedAt: [LimitKind: [Date: Date]] = [:]
        for kind in candidates.filter({ $0 == anchor || kinds.contains($0) }) {
            for window in windows(of: kind, in: sorted) {
                // The week whose reset is closest to this limit's own reset, within half a week.
                guard let index = weeks.indices.min(by: {
                    abs(weeks[$0].end.timeIntervalSince(window.reset)) < abs(weeks[$1].end.timeIntervalSince(window.reset))
                }), abs(weeks[index].end.timeIntervalSince(window.reset)) <= length / 2 else { continue }
                // Two windows of one limit landing on the same week: the later one wins.
                if let earlier = placedAt[kind]?[weeks[index].end], earlier > window.reset { continue }
                placedAt[kind, default: [:]][weeks[index].end] = window.reset
                let endedEarly = !weeks[index].isCurrent && window.reset.timeIntervalSince(window.lastAt) > HistoryPolicy.closedAppGap
                weeks[index].used[kind] = PastWeekUsage(percent: window.peak, isLowerBound: endedEarly)
            }
        }
        return weeks
    }

    /// The weeks grouped by month, newest month first, each month's weeks oldest first.
    static func months(_ weeks: [PastWeek], calendar: Calendar) -> [PastWeekMonth] {
        Dictionary(grouping: weeks) { $0.month(in: calendar) }
            .map { PastWeekMonth(month: $0.key, weeks: $0.value.sorted { $0.start < $1.start }) }
            .sorted { $0.month > $1.month }
    }

    /// One limit's windows in the readings: each reset time (resets a few minutes apart are the same one), the
    /// highest reading, and when the last reading was taken.
    private static func windows(of kind: LimitKind, in sorted: [UsageSample]) -> [(reset: Date, peak: Double, lastAt: Date)] {
        var result: [(reset: Date, peak: Double, lastAt: Date)] = []
        for sample in sorted {
            guard let value = sample.value(for: kind), let reset = sample.reset(for: kind) else { continue }
            if let index = result.lastIndex(where: { !HistoryPolicy.windowChanged($0.reset, reset) }) {
                result[index].peak = max(result[index].peak, value)
                result[index].lastAt = max(result[index].lastAt, sample.at)
            } else {
                result.append((reset, value, sample.at))
            }
        }
        return result
    }
}
