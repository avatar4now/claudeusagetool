import Charts
import SwiftUI

/// How the "Past weeks" card lays the weeks out.
enum PastWeeksStyle: String, CaseIterable, Identifiable {
    case byWeek
    case byMonth

    var id: String { rawValue }
    var title: String {
        switch self {
        case .byWeek: return "By week"
        case .byMonth: return "By month"
        }
    }
}

/// How much of each weekly limit every past week used: a chart of the weeks, or a list of them under each month.
struct PastWeeksCard: View {
    /// Oldest first, the week in progress last.
    let weeks: [PastWeek]
    /// "All models" first, then each model with a weekly limit of its own.
    let series: [ChartSeries]
    let calendar: Calendar
    var palette: Palette
    var isHistoryEnabled: Bool
    @State private var style: PastWeeksStyle

    init(weeks: [PastWeek], series: [ChartSeries], calendar: Calendar, palette: Palette = ColorTheme.classic.palette,
         isHistoryEnabled: Bool = true, style: PastWeeksStyle = .byWeek) {
        self.weeks = weeks
        self.series = series
        self.calendar = calendar
        self.palette = palette
        self.isHistoryEnabled = isHistoryEnabled
        _style = State(initialValue: style)
    }

    private var hasLowerBounds: Bool {
        weeks.contains { week in week.used.values.contains(where: \.isLowerBound) }
    }

    var body: some View {
        DashboardCard {
            HStack(alignment: .firstTextBaseline) {
                CardTitle("Past weeks", systemImage: "calendar.badge.clock",
                          caption: "How much of each week's limit you used before it reset."
                              + (style == .byWeek ? " Hover for details." : ""))
                Spacer()
                Picker("Show", selection: $style) {
                    ForEach(PastWeeksStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            if weeks.isEmpty {
                EmptyHistory(isHistoryEnabled: isHistoryEnabled)
                    .frame(height: 200)
            } else {
                switch style {
                case .byWeek:
                    PastWeeksChart(weeks: weeks, series: series, calendar: calendar)
                        .frame(height: 230)
                    Text(PastWeeksSummary.text(weeks, series: series, calendar: calendar))
                        .font(.callout)
                case .byMonth:
                    PastWeeksMonthList(months: UsageHistoryAnalysis.months(weeks, calendar: calendar),
                                       series: series, calendar: calendar, palette: palette)
                }
                if hasLowerBounds {
                    Text("≥ marks a week whose last reading came well before it reset, while the Mac was asleep or the app was closed, so it may have ended higher.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The sentence under the chart.
enum PastWeeksSummary {
    static func text(_ weeks: [PastWeek], series: [ChartSeries], calendar: Calendar) -> String {
        guard let main = series.first else { return "" }
        let finished = weeks.filter { !$0.isCurrent && $0.used[main.kind] != nil }
        guard !finished.isEmpty else {
            if let current = weeks.last(where: \.isCurrent) {
                return "Your first full week ends \(current.end.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))."
            }
            return "No finished weeks yet."
        }
        let name = main.kind == .weekly ? "all models" : main.name
        let values = finished.compactMap { $0.used[main.kind]?.percent }
        let average = values.reduce(0, +) / Double(values.count)
        var parts = ["\(finished.count) finished \(finished.count == 1 ? "week" : "weeks")",
                     "\(name) averaged \(Int(average.rounded()))% of the weekly limit"]
        if finished.count > 1,
           let fullest = finished.max(by: { ($0.used[main.kind]?.percent ?? 0) < ($1.used[main.kind]?.percent ?? 0) }),
           let usage = fullest.used[main.kind] {
            parts.append("fullest was \(fullest.rangeText(calendar: calendar)) at \(usage.text)")
        }
        let hit = weeks.filter { week in week.used.values.contains { $0.percent >= 100 } }.count
        if hit > 0 {
            parts.append("a limit ran out in \(hit) \(hit == 1 ? "week" : "weeks")")
        }
        return parts.joined(separator: " · ") + "."
    }
}

// MARK: - By week

struct PastWeeksChart: View {
    let weeks: [PastWeek]
    let series: [ChartSeries]
    let calendar: Calendar
    @State private var selection: String?

    /// Week start dates can repeat as labels, so the chart tells weeks apart by when they reset.
    private func key(_ week: PastWeek) -> String { String(Int(week.end.timeIntervalSinceReferenceDate)) }

    private var yMax: Double {
        max(100, weeks.flatMap { $0.used.values.map(\.percent) }.max() ?? 0)
    }

    /// With many weeks every other one is labeled, counting back from the newest so it always has a label.
    private var labeledKeys: Set<String> {
        let step = weeks.count > 9 ? 2 : 1
        return Set(weeks.reversed().enumerated().filter { $0.offset % step == 0 }.map { key($0.element) })
    }

    var body: some View {
        GeometryReader { geometry in
            chart(barWidth: barWidth(for: geometry.size.width))
        }
    }

    /// Bars stay thin however few weeks there are: at most 18 points each, with a 2-point gap inside a week.
    private func barWidth(for width: CGFloat) -> CGFloat {
        let band = max(width - 48, 100) / CGFloat(max(weeks.count, 1))
        return min(18, max(3, band * 0.7 / CGFloat(max(series.count, 1)) - 2))
    }

    private func chart(barWidth: CGFloat) -> some View {
        let selected = selection.flatMap { selection in weeks.first { key($0) == selection } }
        let groupWidth = (barWidth + 2) * CGFloat(max(series.count, 1))
        return Chart {
            ForEach(weeks) { week in
                let faded = selected != nil && selected?.id != week.id
                ForEach(series) { line in
                    if let usage = week.used[line.kind] {
                        BarMark(x: .value("Week", key(week)), y: .value("Used", usage.percent), width: .fixed(barWidth))
                            .foregroundStyle(by: .value("Limit", line.name))
                            .position(by: .value("Limit", line.name), axis: .horizontal, span: .fixed(groupWidth))
                            .cornerRadius(3)
                            // The week in progress is lighter: its bars are still growing.
                            .opacity((week.isCurrent ? 0.45 : 1) * (faded ? 0.35 : 1))
                    }
                }
            }
            if let week = selected {
                RuleMark(x: .value("Week", key(week)))
                    .foregroundStyle(Color.clear)
                    .annotation(position: .top, spacing: 0,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        ChartCallout(title: week.rangeText(calendar: calendar) + (week.isCurrent ? " · so far" : ""),
                                     lines: calloutLines(for: week))
                    }
            }
        }
        .chartXSelection(value: $selection)
        .chartXScale(domain: weeks.map(key))
        .chartYScale(domain: 0...yMax)
        .chartForegroundStyleScale(domain: series.map(\.name), range: series.map(\.color))
        .chartLegend(position: .top, alignment: .leading, spacing: 14)
        .chartLegend(series.count > 1 ? .visible : .hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let percent = value.as(Double.self) { Text("\(Int(percent))%") }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: weeks.map(key)) { value in
                AxisValueLabel {
                    if let key = value.as(String.self), labeledKeys.contains(key),
                       let week = weeks.first(where: { self.key($0) == key }) {
                        VStack(spacing: 0) {
                            Text(week.startText(calendar: calendar))
                            if week.isCurrent {
                                Text("so far").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .accessibilityLabel("Weekly limit used in each of the last \(weeks.count) weeks, for "
                            + series.map(\.name).joined(separator: ", "))
    }

    private func calloutLines(for week: PastWeek) -> [CalloutLine] {
        guard week.hasReadings else { return [CalloutLine(color: nil, text: "No readings this week")] }
        var lines = series.map { line in
            CalloutLine(color: line.color, text: "\(line.name) · \(week.used[line.kind]?.text ?? "no reading")")
        }
        if week.used.values.contains(where: { $0.percent >= 100 }) {
            lines.append(CalloutLine(color: nil, text: "A limit ran out this week"))
        }
        return lines
    }
}

// MARK: - By month

struct PastWeeksMonthList: View {
    /// Newest month first.
    let months: [PastWeekMonth]
    let series: [ChartSeries]
    let calendar: Calendar
    var palette: Palette = ColorTheme.classic.palette

    private var columnCount: Int { series.count + 2 }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                Text("Week")
                ForEach(series) { line in
                    HStack(spacing: 5) {
                        Circle().fill(line.color).frame(width: 7, height: 7)
                        Text(line.name)
                    }
                }
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            ForEach(months) { month in
                Divider()
                GridRow {
                    Text(monthTitle(month))
                        .font(.subheadline.weight(.semibold))
                    ForEach(series) { line in
                        Text(averageText(month, line.kind))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                }
                ForEach(month.weeks) { week in
                    GridRow {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(week.rangeText(calendar: calendar))
                            if week.isCurrent {
                                Text("So far")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(series) { line in
                            WeekMeter(name: line.name, usage: week.used[line.kind], color: line.color,
                                      isCurrent: week.isCurrent)
                        }
                        note(for: week)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func monthTitle(_ month: PastWeekMonth) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).year()
        style.timeZone = calendar.timeZone
        return month.month.formatted(style)
    }

    private func averageText(_ month: PastWeekMonth, _ kind: LimitKind) -> String {
        guard let average = month.average(kind) else { return "–" }
        return "Average \(Int(average.rounded()))%"
    }

    @ViewBuilder
    private func note(for week: PastWeek) -> some View {
        let ranOut = series.filter { (week.used[$0.kind]?.percent ?? 0) >= 100 }
        if let first = ranOut.first {
            Label {
                Text(ranOut.count == 1
                     ? "\(first.kind == .weekly ? "All-models" : first.name) limit ran out"
                     : "\(ranOut.count) limits ran out")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.alert.color)
            }
            .font(.caption)
        } else if !week.hasReadings {
            Text("No readings")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
        }
    }
}

/// One limit in one week: a thin bar against the whole limit, and the number.
struct WeekMeter: View {
    let name: String
    let usage: PastWeekUsage?
    let color: Color
    var isCurrent = false

    private let trackWidth: CGFloat = 84

    private var fraction: CGFloat {
        CGFloat(min(max((usage?.percent ?? 0) / 100, 0), 1))
    }

    var body: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.18))
                Capsule()
                    .fill(color.opacity(isCurrent ? 0.55 : 1))
                    .frame(width: trackWidth * fraction)
            }
            .frame(width: trackWidth, height: 6)
            Text(usage?.text ?? "–")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(usage == nil ? .secondary : .primary)
                .frame(minWidth: 44, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(usage.map { "\($0.text) used" } ?? "no reading")")
    }
}
