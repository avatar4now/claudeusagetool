import Charts
import SwiftUI

// Pure views with no live state, so they can be rendered and checked in isolation.

enum HistoryRange: String, CaseIterable, Identifiable {
    case twoWeeks
    case month
    case quarter

    var id: String { rawValue }
    var days: Int {
        switch self {
        case .twoWeeks: return 14
        case .month: return 30
        case .quarter: return 90
        }
    }
    var title: String {
        switch self {
        case .twoWeeks: return "2 weeks"
        case .month: return "30 days"
        case .quarter: return "90 days"
        }
    }
}

/// An account the dashboard can switch to.
struct DashboardAccountChoice: Identifiable, Hashable {
    let id: String
    let name: String
}

/// The app's main window: current limits, a forecast, then charts built from the saved history.
struct DashboardContent: View {
    let snapshot: UsageSnapshot?
    let lastSuccessAt: Date?
    let error: UsageError?
    let cooldown: Cooldown?
    let isRefreshing: Bool
    let refreshSeconds: Int
    let samples: [UsageSample]
    let isHistoryEnabled: Bool
    let now: Date
    var calendar: Calendar = .current
    @Binding var range: HistoryRange
    var appearance: Appearance = .standard
    /// True when no account is connected yet.
    var needsSetup = false
    var onSetUp: () -> Void = {}
    var onRefresh: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onCustomize: () -> Void = {}
    /// Every account, when there's more than one, so the header can switch between them.
    var accounts: [DashboardAccountChoice] = []
    var selectedAccount: Binding<String>? = nil
    /// Off only for image previews, which can't draw scroll views.
    var scrolls = true
    /// How the "Past weeks" card opens. The card remembers a change while the dashboard is open.
    var pastWeeksStyle: PastWeeksStyle = .byWeek

    private var palette: Palette { appearance.palette }

    private var isStale: Bool {
        snapshot != nil && Freshness.isStale(fetchedAt: lastSuccessAt, refreshSeconds: refreshSeconds, now: now)
    }

    /// Weekly limits for single models, from the current reading and the saved history, in the server's order.
    private var modelKinds: [LimitKind] {
        var kinds = snapshot?.reportedLimits.filter { $0.modelName != nil } ?? []
        for kind in UsageHistoryAnalysis.modelLimits(in: samples) where !kinds.contains(kind) {
            kinds.append(kind)
        }
        return kinds
    }

    private var chartSeries: [ChartSeries] {
        ChartSeries.series(for: [.weekly] + modelKinds, palette: palette)
    }

    /// The limits with a card: the ones this account has.
    private var visibleLimits: [LimitKind] { LimitKind.visible(in: snapshot) }

    /// The last 24 hours of 5-hour readings stay on screen for a while after the limit goes away.
    private var showsFiveHourCard: Bool {
        visibleLimits.contains(.fiveHour) || !UsageHistoryAnalysis.recentFiveHour(samples, now: now).isEmpty
    }

    var body: some View {
        if scrolls {
            ScrollView { page }
        } else {
            page
        }
    }

    private var page: some View {
        // Worked out once per redraw and shared by the cards and charts below.
        let displays = Dictionary(uniqueKeysWithValues: visibleLimits.map {
            ($0, LimitDisplay.make($0, snapshot: snapshot, now: now, isStale: isStale, appearance: appearance, calendar: calendar))
        })
        let outcomes = Dictionary(uniqueKeysWithValues: visibleLimits.map {
            ($0, UsageForecast.make($0, snapshot: snapshot, samples: samples, now: now, isStale: isStale))
        })
        let days = UsageHistoryAnalysis.daily(samples, days: range.days, endingOn: now, calendar: calendar)
        let pastWeeks = UsageHistoryAnalysis.pastWeeks(samples, kinds: chartSeries.map(\.kind), now: now)
        return VStack(alignment: .leading, spacing: 18) {
            header
            problems
            // Before an account is connected there's nothing to show here, so the setup card stands alone.
            if !needsSetup {
                if isHistoryEnabled, let trend = UsageTrend.make(weeks: pastWeeks, outcome: outcomes[.weekly] ?? .unavailable) {
                    UsageTrendLine(trend: trend)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 14, alignment: .top)], spacing: 14) {
                    ForEach(visibleLimits, id: \.self) { kind in
                        if let display = displays[kind] {
                            DashboardLimitCard(display: display,
                                               detail: GlanceNote.detail(display, forecast: outcomes[kind],
                                                                         credits: snapshot?.credits, now: now,
                                                                         calendar: calendar),
                                               trend: UsageHistoryAnalysis.currentWindow(samples, kind: kind,
                                                                                         resetsAt: snapshot?.resetsAt(for: kind), now: now),
                                               seriesColor: chartSeries.first { $0.kind == kind }?.color
                                                   ?? palette.seriesColors(for: [kind])[kind]?.color ?? .gray)
                        }
                    }
                    if let credits = snapshot?.credits {
                        CreditsCard(credits: credits, appearance: appearance)
                    }
                }
                if let note = snapshot?.missingLimitNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForecastCard(rows: visibleLimits.map { kind in
                    ForecastRow.make(outcomes[kind] ?? .unavailable, kind: kind, now: now, credits: snapshot?.credits,
                                     calendar: calendar)
                }, palette: palette)
            }
            dailyCard(days: days)
            PastWeeksCard(weeks: pastWeeks, series: chartSeries, calendar: calendar, palette: palette,
                          isHistoryEnabled: isHistoryEnabled, style: pastWeeksStyle)
            HStack(alignment: .top, spacing: 18) {
                thisWeekCard(forecasts: outcomes)
                if showsFiveHourCard {
                    fiveHourCard
                }
            }
            rhythmCard
            footer
        }
        .padding(24)
    }

    // MARK: Header and problems

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("Claude Usage")
                .font(.largeTitle.bold())
            if accounts.count > 1, let selectedAccount {
                Picker("Account", selection: selectedAccount) {
                    ForEach(accounts) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                UpdatedLabel(lastSuccessAt: lastSuccessAt, hasNumbers: snapshot != nil, refreshSeconds: refreshSeconds, now: now)
                    .font(.body)
            }
            Spacer()
            Button(action: onCustomize) { Label("Customize", systemImage: "paintpalette") }
                .help("Change colors, numbers, the menu bar, and charts")
            Button(action: onRefresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(isRefreshing)
                .keyboardShortcut("r")
            Button(action: onOpenSettings) { Label("Settings", systemImage: "gearshape") }
                .keyboardShortcut(",")
        }
    }

    @ViewBuilder
    private var problems: some View {
        if needsSetup {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect your Claude account")
                        .font(.headline)
                    Text("The setup assistant walks you through it in a few steps.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Set Up…", action: onSetUp)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.accentColor.opacity(0.08)))
        }
        if let cooldown, cooldown.until > now {
            ProblemLine(text: "Rate limited. Next try at \(cooldown.until.formatted(date: .omitted, time: .shortened)).",
                        symbol: "hourglass")
                .font(.body)
        }
        if let error, !needsSetup, !(cooldown.map { $0.until > now } ?? false && error.isRateLimited) {
            let cause = ProblemCause(error)
            HStack(spacing: 10) {
                ProblemLine(text: error.message, symbol: cause.symbol)
                    .font(.body)
                if cause == .signIn || cause == .setup {
                    Button(cause == .signIn ? "Paste a New Key…" : "Finish Setup…", action: onSetUp)
                }
            }
        }
    }

    // MARK: Trend

    /// Not a card: it sums up the page, so it sits above the cards as plain text.
    private struct UsageTrendLine: View {
        let trend: UsageTrend

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(trend.headline)
                        .font(.title3)
                    if let detail = trend.detail {
                        Text(detail)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }

        private var symbol: String {
            switch trend.direction {
            case .up: return "arrow.up.right"
            case .down: return "arrow.down.right"
            case .steady: return "arrow.right"
            case nil: return "chart.xyaxis.line"
            }
        }
    }

    // MARK: Used per day

    private func dailyCard(days: [DailyUsage]) -> some View {
        DashboardCard {
            HStack(alignment: .firstTextBaseline) {
                CardTitle("Weekly limit used per day", systemImage: "chart.bar.fill",
                          caption: "Percentage points of your weekly limits used each day. Hover for details.")
                Spacer()
                Picker("Range", selection: $range) {
                    ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            if samples.isEmpty {
                EmptyHistory(isHistoryEnabled: isHistoryEnabled)
                    .frame(height: 220)
            } else {
                DailyUsageChart(days: days, series: chartSeries, calendar: calendar, palette: palette,
                                resets: UsageHistoryAnalysis.weeklyResets(samples, from: days.first?.day ?? now, to: now))
                    .frame(height: 230)
                DailyStats(days: days, showFiveHour: visibleLimits.contains(.fiveHour),
                           firstReading: samples.first?.at, rangeStart: days.first?.day)
            }
        }
    }

    // MARK: This week and the five-hour session

    private func thisWeekCard(forecasts: [LimitKind: ForecastOutcome]) -> some View {
        DashboardCard {
            if let week = UsageHistoryAnalysis.currentWeek(samples, now: now), !week.points.isEmpty {
                CardTitle("This week", systemImage: "calendar",
                          caption: "Resets \(week.end.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                WeekChart(week: week, series: chartSeries, now: now, appearance: appearance,
                          projections: Dictionary(uniqueKeysWithValues: chartSeries.map {
                              ($0.kind, projection(forecasts[$0.kind], within: week))
                          }))
                    .frame(height: 210)
            } else {
                CardTitle("This week", systemImage: "calendar", caption: nil)
                EmptyHistory(isHistoryEnabled: isHistoryEnabled)
                    .frame(height: 210)
            }
        }
    }

    /// The dashed forecast line for one limit, or nothing when there is no forecast or forecast lines are off.
    private func projection(_ outcome: ForecastOutcome?, within week: WeekSeries) -> [SeriesPoint] {
        guard appearance.showForecastLines, case .forecast(let forecast) = outcome else { return [] }
        return forecast.projection(now: now, within: week)
    }

    private var fiveHourCard: some View {
        DashboardCard {
            let series = UsageHistoryAnalysis.recentFiveHour(samples, now: now)
            if series.isEmpty {
                CardTitle("5-hour session · last 24 hours", systemImage: "timer", caption: nil)
                EmptyHistory(isHistoryEnabled: isHistoryEnabled)
                    .frame(height: 210)
            } else {
                CardTitle("5-hour session · last 24 hours", systemImage: "timer",
                          caption: "Peak \(Int((series.map(\.value).max() ?? 0).rounded(.down)))%")
                FiveHourChart(series: series, now: now, appearance: appearance)
                    .frame(height: 210)
            }
        }
    }

    // MARK: When you use Claude

    private var rhythmCard: some View {
        // Whole weeks only, so every weekday is counted the same number of times.
        let weeks = max(1, range.days / 7)
        let cells = UsageHistoryAnalysis.hourlyRhythm(samples, days: weeks * 7, endingOn: now, calendar: calendar)
        return DashboardCard {
            CardTitle("When you use Claude", systemImage: "square.grid.3x3.fill",
                      caption: "Weekly limit points used in each hour, over the last \(weeks) weeks. Hover for details.")
            if cells.allSatisfy({ $0.points == 0 }) {
                EmptyHistory(isHistoryEnabled: isHistoryEnabled)
                    .frame(height: 190)
            } else {
                RhythmChart(cells: cells, calendar: calendar, color: palette.allModels.color)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let first = samples.first {
                Text("\(samples.count) readings since \(first.at.formatted(date: .abbreviated, time: .shortened)), saved only on this Mac.")
            } else {
                Text(isHistoryEnabled ? "History is saved only on this Mac." : "Usage history is turned off in Settings.")
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

// MARK: - Pieces

struct DashboardCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }
}

/// A card's title with a small symbol, and an optional caption underneath.
struct CardTitle: View {
    let title: String
    let systemImage: String
    let caption: String?

    init(_ title: String, systemImage: String, caption: String?) {
        self.title = title
        self.systemImage = systemImage
        self.caption = caption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .labelStyle(TitleWithTintedIcon())
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TitleWithTintedIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
                .foregroundStyle(.secondary)
                .imageScale(.small)
            configuration.title
        }
    }
}

/// One current limit: a ring with the number inside, when it resets, where it's heading, and a trend line for this window.
struct DashboardLimitCard: View {
    let display: LimitDisplay
    /// The reset, then the forecast's warning or the pace.
    var detail: String = ""
    var trend: [SeriesPoint] = []
    /// The limit's color in the charts below, shown as a small dot so the two are easy to match.
    var seriesColor: Color = .secondary

    private var windowStart: Date? {
        display.resetsAt.map { $0.addingTimeInterval(-display.kind.windowLength) }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                // The ring wears the limit's chart color, like the dot and the sparkline; the warning label below
                // says when it's getting full.
                UsageRingTrack(display: display, lineWidth: 9, tint: seriesColor)
                VStack(spacing: -1) {
                    // The ring carries the color; the number stays in the text color so it's always readable.
                    Text(display.numberText)
                        .font(.system(size: 26, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .minimumScaleFactor(0.6)
                        .contentTransition(.numericText(value: Double(display.percent ?? 0)))
                        .animation(.snappy, value: display.percent)
                    Text(display.percent == nil ? " " : "% \(display.appearance.numberCaption)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
            .frame(width: 88, height: 88)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(seriesColor)
                        .frame(width: 7, height: 7)
                    Text(display.kind.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                if let warning = display.warningText {
                    Label {
                        Text(warning).fontWeight(.semibold)
                    } icon: {
                        Image(systemName: display.usingCredits ? "creditcard.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(display.color)
                    }
                    .font(.caption)
                }
                Text(detail.isEmpty ? " " : detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let windowStart, let end = display.resetsAt, trend.count > 1 {
                    Sparkline(points: trend, start: windowStart, end: end, color: seriesColor,
                              showsLeft: display.appearance.numbers == .left, shaded: display.appearance.shadeCharts)
                        .frame(height: 26)
                        .padding(.top, 2)
                } else {
                    Spacer(minLength: 0)
                        .frame(height: 28)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(display.kind.title), \(display.accessibilityValue)" + (detail.isEmpty ? "" : ", \(detail)"))
    }
}

/// Usage credits: what they've cost this billing period, and whether they'll pay once a limit runs out.
struct CreditsCard: View {
    let credits: UsageCredits
    let appearance: Appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "creditcard")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                Text("Usage credits")
                    .font(.subheadline.weight(.semibold))
            }
            Text(credits.amountText())
                .font(.system(size: 26, weight: .heavy, design: .rounded))
            if let capPercent = credits.capPercent {
                UsageProgressBar(fraction: capPercent / 100,
                                 tint: credits.capTint(appearance: appearance)?.color ?? Color.primary.opacity(0.45),
                                 height: 6)
            }
            Text(credits.detailText())
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage credits, \(credits.amountText()), \(credits.detailText())")
    }
}

/// "If you keep using Claude at the same pace": one row per limit with a status chip, when it runs out, and a budget.
struct ForecastCard: View {
    let rows: [ForecastRow]
    var palette: Palette = ColorTheme.classic.palette

    var body: some View {
        DashboardCard {
            CardTitle("Forecast", systemImage: "chart.line.uptrend.xyaxis",
                      caption: "If you keep using Claude at the same pace")
            ForEach(Array(rows.enumerated()), id: \.element.kind) { index, row in
                if index > 0 { Divider() }
                ForecastRowView(row: row, palette: palette)
            }
        }
    }
}

struct ForecastRowView: View {
    let row: ForecastRow
    var palette: Palette = ColorTheme.classic.palette

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.kind.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForecastChip(status: row.status, palette: palette)
            }
            .frame(width: 180, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.headline)
                    .font(.body.weight(.medium))
                if let detail = row.detail {
                    Text(detail)
                        .font(.callout)
                }
                if let basis = row.basis {
                    Text(basis)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityLabel)
    }
}

/// A small colored label in the theme's colors: alert when the limit runs out or is used up, caution when close,
/// calm when it should last.
struct ForecastChip: View {
    let status: ForecastStatus
    var palette: Palette = ColorTheme.classic.palette

    private var color: Color {
        switch status {
        case .runsOut, .limitReached: return palette.alert.color
        case .cuttingItClose, .creditsAhead, .usingCredits: return palette.caution.color
        case .shouldLast: return palette.calm.color
        case .tooEarly, .noUsageYet, .unavailable: return .secondary
        }
    }

    /// A symbol as well as a color, so the status reads without color.
    private var symbol: String? {
        switch status {
        case .runsOut, .limitReached: return "exclamationmark.triangle.fill"
        case .cuttingItClose: return "exclamationmark.circle.fill"
        case .creditsAhead, .usingCredits: return "creditcard.fill"
        case .shouldLast: return "checkmark.circle.fill"
        case .tooEarly, .noUsageYet, .unavailable: return nil
        }
    }

    var body: some View {
        // The chip's fill carries the color; its words stay in the text color.
        Label {
            Text(status.title)
        } icon: {
            if let symbol { Image(systemName: symbol).foregroundStyle(color) }
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct EmptyHistory: View {
    let isHistoryEnabled: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title)
                .foregroundStyle(.secondary)
            Text(isHistoryEnabled ? "This fills in as readings come in." : "Usage history is turned off in Settings.")
                .foregroundStyle(.secondary)
            if isHistoryEnabled {
                Text("The app saves a reading every few minutes while it runs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// One plain sentence about the range, instead of a row of number tiles.
struct DailyStats: View {
    let days: [DailyUsage]
    /// Off once the account has no 5-hour limit, unless sessions in the range still count toward the total.
    var showFiveHour = true
    let firstReading: Date?
    let rangeStart: Date?

    private var summary: String {
        let tracked = days.filter(\.hasReadings)
        guard !tracked.isEmpty else { return "No readings in this range yet." }
        let average = tracked.map(\.weeklyPoints).reduce(0, +) / Double(tracked.count)
        var parts = ["\(tracked.count) \(tracked.count == 1 ? "day" : "days") with readings",
                     "all models averaged \(Int(average.rounded())) pts a day"]
        if let busiest = tracked.filter({ $0.weeklyPoints > 0 }).max(by: { $0.weeklyPoints < $1.weeklyPoints }) {
            parts.append("busiest was \(busiest.day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) "
                         + "at \(Int(busiest.weeklyPoints.rounded())) pts")
        }
        let sessions = days.map(\.fiveHourSessionsOverNinety).reduce(0, +)
        if showFiveHour || sessions > 0 {
            parts.append(sessions == 1 ? "1 five-hour session reached 90%" : "\(sessions) five-hour sessions reached 90%")
        }
        return parts.joined(separator: " · ") + "."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(summary)
                .font(.callout)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            if let firstReading, let rangeStart, firstReading > rangeStart {
                Text("History started \(firstReading.formatted(date: .abbreviated, time: .omitted)); earlier days have no readings. Usage from while the app was closed counts on the next day it ran.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct Stat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.headline)
                .monospacedDigit()
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
