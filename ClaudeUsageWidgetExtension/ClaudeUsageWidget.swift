import WidgetKit
import SwiftUI
import Security
import os

/// Logs outcomes only, never credential values. To read the log:
/// /usr/bin/log show --last 10m --predicate 'subsystem == "dev.huan.ClaudeUsageWidget"'
private let logger = Logger(subsystem: "dev.huan.ClaudeUsageWidget", category: "widget")

// MARK: - Entry

struct ClaudeUsageEntry: TimelineEntry {
    var date: Date
    let snapshot: UsageSnapshot?
    /// When the numbers were fetched, which is not when the widget was drawn.
    let fetchedAt: Date?
    let refreshSeconds: Int
    /// A problem to show: on its own when there are no numbers, or under numbers that are being kept as stale.
    let notice: String?
    /// What kind of problem the notice is about, for its icon and title. Nil when there is no notice.
    var cause: ProblemCause? = nil
    /// When the next request may be sent, while a rate limit is in force.
    let nextAttempt: Date?
    /// When to check again because the app promised to publish by then.
    var reloadHint: Date? = nil
    /// The look chosen in the app: theme, used or left, reset times, and pace marks.
    var appearance: Appearance = .standard

    var isStale: Bool {
        snapshot != nil && Freshness.isStale(fetchedAt: fetchedAt, refreshSeconds: refreshSeconds, now: date)
    }

    func display(_ kind: LimitKind) -> LimitDisplay {
        LimitDisplay.make(kind, snapshot: snapshot, now: date, isStale: isStale, appearance: appearance)
    }

    /// The limits this account has, ready to draw. Never empty.
    var limits: [LimitDisplay] { LimitKind.visible(in: snapshot).map(display) }

    /// The limit closest to full, for the small widget's big number.
    var headline: Headline {
        Headline.make(for: snapshot, metric: .auto, now: date, warningAt: Double(appearance.redAt))
    }

    /// The same data, drawn at a later moment (a reset time, or when it goes stale).
    func at(_ later: Date) -> ClaudeUsageEntry {
        var copy = self
        copy.date = later
        return copy
    }

    static func problem(_ error: UsageError, refreshSeconds: Int, now: Date, nextAttempt: Date? = nil) -> ClaudeUsageEntry {
        ClaudeUsageEntry(date: now, snapshot: nil, fetchedAt: nil, refreshSeconds: refreshSeconds,
                         notice: error.message, cause: ProblemCause(error), nextAttempt: nextAttempt)
    }

    static var placeholder: ClaudeUsageEntry {
        let now = Date()
        return ClaudeUsageEntry(
            date: now,
            snapshot: UsageSnapshot(fiveHourPercent: 42, fiveHourResetsAt: now.addingTimeInterval(3 * 3600),
                                    weeklyPercent: 28, weeklyResetsAt: now.addingTimeInterval(3 * 86400),
                                    fableWeeklyPercent: 61, fableWeeklyResetsAt: now.addingTimeInterval(3 * 86400)),
            fetchedAt: now, refreshSeconds: RefreshSchedule.defaultSeconds, notice: nil, nextAttempt: nil)
    }
}

// MARK: - Widget's own rate-limit memory

/// The widget remembers its own cooldown in its sandbox container. The app can't see it, and the widget never
/// writes into the app's shared keychain item.
enum WidgetCooldown {
    private static let untilKey = "rateLimitUntil"
    private static let fromServerKey = "rateLimitFromServer"
    private static let reviewKey = "rateLimitNeedsReview"
    private static let countKey = "rateLimitCount"
    private static let lastAtKey = "rateLimitLastAt"

    static func load() -> Cooldown? {
        let defaults = UserDefaults.standard
        guard let until = defaults.object(forKey: untilKey) as? Date else { return nil }
        return Cooldown(until: until, fromServer: defaults.bool(forKey: fromServerKey),
                        needsReview: defaults.bool(forKey: reviewKey))
    }

    static func record(retryAfter: TimeInterval?, refreshSeconds: Int, now: Date) -> Cooldown {
        let defaults = UserDefaults.standard
        let count = RateLimitStreak.next(previous: defaults.integer(forKey: countKey),
                                         lastRateLimitAt: defaults.object(forKey: lastAtKey) as? Date, now: now)
        defaults.set(now, forKey: lastAtKey)
        let cooldown = BackoffPolicy.cooldown(afterRateLimit: count, retryAfter: retryAfter, refreshSeconds: refreshSeconds,
                                              now: now, jitter: Double.random(in: 0...1))
        defaults.set(count, forKey: countKey)
        defaults.set(cooldown.until, forKey: untilKey)
        defaults.set(cooldown.fromServer, forKey: fromServerKey)
        defaults.set(cooldown.needsReview, forKey: reviewKey)
        return cooldown
    }

    static func clear() {
        let defaults = UserDefaults.standard
        [untilKey, fromServerKey, reviewKey, countKey, lastAtKey].forEach { defaults.removeObject(forKey: $0) }
    }
}

// MARK: - Fetching

struct ClaudeAPIFetcher {
    /// Shows the app's latest numbers when they're fresh and belong to the saved credentials. Otherwise it fetches,
    /// unless a rate limit says to wait, and keeps the last good numbers (marked stale) through unclear failures.
    static func currentEntry(now: Date = Date()) async -> ClaudeUsageEntry {
        // The widget runs in the background, so a keychain problem must become a message, never a dialog.
        KeychainCredentialStore.preventKeychainDialogs()
        let state = KeychainUsageStateStore().load()
        var entry = await entry(now: now, state: state)
        entry.appearance = state?.appearance ?? .standard
        return entry
    }

    private static func entry(now: Date, state: SharedUsageState?) async -> ClaudeUsageEntry {
        let refreshSeconds = RefreshSchedule.sanitized(state?.refreshSeconds)

        let config: WidgetConfig
        do {
            guard let stored = try KeychainCredentialStore().load(), !stored.isEmpty else {
                logger.notice("No credentials in the keychain")
                return .problem(.noCredentials, refreshSeconds: refreshSeconds, now: now)
            }
            config = stored
        } catch {
            let usageError = error as? UsageError ?? .keychain(errSecInternalComponent)
            logger.error("Keychain read failed: \(usageError.message, privacy: .public)")
            return .problem(usageError, refreshSeconds: refreshSeconds, now: now)
        }

        let cached: CachedReading?
        switch WidgetPlan.decide(state: state, generation: config.generation, widgetCooldown: WidgetCooldown.load(), now: now) {
        case .showFresh(let reading):
            logger.notice("Showing usage shared by the app")
            return ClaudeUsageEntry(date: now, snapshot: reading.snapshot, fetchedAt: reading.fetchedAt,
                                    refreshSeconds: refreshSeconds, notice: nil, nextAttempt: nil)
        case .waitForApp(let reading, let appNotice, let appCause, let until):
            logger.notice("The app is running; waiting for its next reading")
            // The app's own problem comes first. With no problem and no reading yet, say the widget is waiting.
            let notice = appNotice ?? (reading == nil ? "Waiting for the app's first reading." : nil)
            let cause = appNotice != nil ? appCause : (reading == nil ? .waiting : nil)
            return ClaudeUsageEntry(date: now, snapshot: reading?.snapshot, fetchedAt: reading?.fetchedAt,
                                    refreshSeconds: refreshSeconds, notice: notice, cause: cause,
                                    nextAttempt: nil, reloadHint: until)
        case .waitForCooldown(let reading, let until):
            logger.notice("Waiting out a rate limit before fetching")
            return ClaudeUsageEntry(date: now, snapshot: reading?.snapshot, fetchedAt: reading?.fetchedAt,
                                    refreshSeconds: refreshSeconds,
                                    notice: UsageError.rateLimited(retryAfter: nil).message, cause: .rateLimited,
                                    nextAttempt: until)
        case .fetch(let reading):
            cached = reading
        }

        var fetcher = UsageFetcher.live
        fetcher.now = { now }
        switch await fetcher.fetch(config: config) {
        case .success(let report):
            WidgetCooldown.clear()
            logger.notice("Usage fetched via \(report.route.rawValue, privacy: .public)")
            return ClaudeUsageEntry(date: now, snapshot: report.snapshot, fetchedAt: now, refreshSeconds: refreshSeconds,
                                    notice: nil, nextAttempt: nil)
        case .failure(let error):
            logger.error("Usage fetch failed: \(error.message, privacy: .public)")
            var nextAttempt: Date?
            if error.isRateLimited {
                nextAttempt = WidgetCooldown.record(retryAfter: error.retryAfter, refreshSeconds: refreshSeconds, now: now).until
            }
            if RefreshPolicy.keepsLastReport(after: error), let cached {
                return ClaudeUsageEntry(date: now, snapshot: cached.snapshot, fetchedAt: cached.fetchedAt,
                                        refreshSeconds: refreshSeconds, notice: error.message, cause: ProblemCause(error),
                                        nextAttempt: nextAttempt)
            }
            return .problem(error, refreshSeconds: refreshSeconds, now: now, nextAttempt: nextAttempt)
        }
    }
}

// MARK: - Timeline Provider

struct ClaudeUsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClaudeUsageEntry {
        .placeholder
    }

    func getSnapshot(in context: Context, completion: @escaping (ClaudeUsageEntry) -> Void) {
        if context.isPreview {
            completion(.placeholder)
            return
        }
        Task {
            completion(await ClaudeAPIFetcher.currentEntry())
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ClaudeUsageEntry>) -> Void) {
        Task {
            let now = Date()
            let entry = await ClaudeAPIFetcher.currentEntry(now: now)
            let cooldown = entry.nextAttempt.map { Cooldown(until: $0, fromServer: false, needsReview: false) }
            // While the app runs it pushes a redraw after every refresh, so this is only the fallback schedule.
            let next: Date
            if let hint = entry.reloadHint {
                next = max(hint, now.addingTimeInterval(30))
            } else {
                next = RefreshSchedule.nextRefresh(after: now, refreshSeconds: entry.refreshSeconds,
                                                   snapshot: entry.snapshot, cooldown: cooldown)
            }
            // Extra entries redraw the same data when a limit's reset time passes and when the reading goes stale,
            // even if WidgetKit delays the next reload.
            var dates = ResetBoundary.entryDates(for: entry.snapshot, now: now, before: .distantFuture)
            if entry.snapshot != nil, let fetchedAt = entry.fetchedAt {
                let staleAt = Freshness.staleAt(fetchedAt: fetchedAt, refreshSeconds: entry.refreshSeconds).addingTimeInterval(1)
                if staleAt > now { dates.append(staleAt) }
            }
            let entries = [entry] + Set(dates).sorted().map { entry.at($0) }
            completion(Timeline(entries: entries, policy: .after(next)))
        }
    }
}

// MARK: - Subviews

// UsageProgressBar, UsageRingTrack, and LimitDisplay's text and color live in Shared/, so the menu bar matches.

extension LimitKind {
    /// The label over a bar in the small and medium widgets.
    var widgetTitle: String {
        switch self {
        case .fiveHour: return "5h Session"
        case .weekly: return "Weekly"
        case .fableWeekly: return "Fable weekly"
        }
    }

    /// The label on a card in the large widget.
    var cardTitle: String {
        switch self {
        case .fiveHour: return "5-Hour Session"
        case .weekly: return "Weekly Usage"
        case .fableWeekly: return "Fable Weekly"
        }
    }

    /// The short name in front of a reset time, and under a number in the large widget.
    var resetLabel: String {
        switch self {
        case .fiveHour: return "5h"
        case .weekly: return "Weekly"
        case .fableWeekly: return "Fable"
        }
    }
}

/// The bottom line: a problem, a stale warning, or (when all is well) the given text.
struct StatusLine: View {
    let entry: ClaudeUsageEntry
    let normalText: String?
    var size: CGFloat = 10

    var body: some View {
        if let notice = entry.notice {
            // A smaller icon with a tight gap, so a two-line notice still fits in the small and medium widgets.
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Image(systemName: entry.cause?.symbol ?? ProblemCause.fallbackSymbol)
                    .font(.system(size: size - 2))
                    .accessibilityHidden(true)
                Text(notice)
                    .font(.system(size: size - 1))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(.orange)
        } else if entry.isStale, let fetchedAt = entry.fetchedAt {
            Text("Data from \(fetchedAt.formatted(date: .omitted, time: .shortened))")
                .font(.system(size: size, design: .monospaced))
                .foregroundStyle(.orange)
        } else if let normalText {
            Text(normalText)
                .font(.system(size: size, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// Shown when there are no numbers at all: the cause's icon, a short title, then the message.
struct ProblemView: View {
    let message: String
    let style: Style
    var cause: ProblemCause? = nil

    enum Style { case small, medium, large }

    private var symbol: String {
        cause?.symbol ?? ProblemCause.fallbackSymbol
    }

    private var needsAction: Bool {
        cause?.needsAction ?? false
    }

    /// Orange means "open the app and fix this", yellow means "this should clear up by itself",
    /// and gray means nothing is wrong yet.
    private var tint: Color {
        if needsAction { return .orange }
        return cause == .waiting ? .secondary : .yellow
    }

    var body: some View {
        switch style {
        case .small:
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(tint)
                    .padding(.bottom, 2)
                if let cause {
                    Text(cause.title)
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(message)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .minimumScaleFactor(0.8)
            }
            .padding(12)
        case .medium:
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 3) {
                    if let cause {
                        Text(cause.title)
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1)
                    }
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding()
        case .large:
            VStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.largeTitle)
                    .foregroundStyle(tint)
                VStack(spacing: 4) {
                    if let cause {
                        Text(cause.title)
                            .font(.system(size: 15, weight: .bold))
                    }
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if needsAction {
                    Text("Open the Claude Usage Widget app to fix this.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding()
        }
    }
}

// MARK: - Small Widget View

struct ClaudeUsageSmallView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if entry.snapshot == nil {
            ProblemView(message: entry.notice ?? "No usage yet.", style: .small, cause: entry.cause)
        } else {
            let limits = entry.limits
            // The big number is the limit closest to full, labeled with which limit it is (for example "F 94%").
            let headline = entry.headline
            let headlineDisplay = headline.limit.map { entry.display($0) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("Claude")
                        .font(.system(size: 13, weight: .bold))
                    Spacer()
                    Text(headline.limit.map { "\($0.shortLabel) \(headlineDisplay?.percentText ?? "—")" } ?? headline.text)
                        .font(.system(size: 18, weight: .heavy, design: .rounded))
                        .foregroundStyle(headlineDisplay?.color ?? Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }

                ForEach(limits, id: \.kind) { limit in
                    SmallBar(title: limit.kind.widgetTitle, display: limit, height: 5)
                }

                Spacer(minLength: 0)
                StatusLine(entry: entry, normalText: limits.first.flatMap { first in
                    first.resetText.map { "\(first.kind.resetLabel): \($0)" }
                }, size: 9)
            }
            .opacity(entry.isStale ? 0.75 : 1)
            .padding(12)
        }
    }
}

struct SmallBar: View {
    let title: String
    let display: LimitDisplay
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
            UsageProgressBar(display: display, height: height)
        }
        .opacity(display.awaitingReset ? 0.6 : 1)
    }
}

// MARK: - Medium Widget View

struct ClaudeUsageMediumView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if entry.snapshot == nil {
            ProblemView(message: entry.notice ?? "No usage yet.", style: .medium, cause: entry.cause)
        } else {
            let limits = entry.limits
            let main = limits[0]
            let others = limits.dropFirst()
            HStack(spacing: 16) {
                // Left: the first limit's gauge
                VStack(spacing: 6) {
                    UsageRing(display: main)
                        .frame(width: 70, height: 70)
                    Text(main.kind.widgetTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                // Right: details
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Claude Usage")
                            .font(.system(size: 14, weight: .bold))
                        Spacer()
                        if entry.isStale {
                            Image(systemName: "clock.badge.exclamationmark")
                                .foregroundStyle(.orange)
                        }
                    }

                    ForEach(others, id: \.kind) { limit in
                        MiniMetric(title: limit.kind.widgetTitle, display: limit)
                    }

                    Text("\(main.kind.resetLabel): " + ([main.resetText, main.pace?.status.label].compactMap { $0 }.joined(separator: " · ")))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    StatusLine(entry: entry, normalText: others.first.flatMap { next in
                        next.resetText.map { "\(next.kind.resetLabel): \($0)" }
                    })

                    Spacer(minLength: 0)
                }
            }
            .opacity(entry.isStale ? 0.8 : 1)
            .padding(14)
        }
    }
}

/// The medium widget's ring, with a tick where an even pace would be.
struct UsageRing: View {
    let display: LimitDisplay

    var body: some View {
        ZStack {
            UsageRingTrack(display: display, lineWidth: 6)
            VStack(spacing: 0) {
                Text(display.numberText)
                    .font(.system(size: 22, weight: .heavy, design: .rounded))
                    .foregroundStyle(display.color)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText(value: Double(display.percent ?? 0)))
                Text(display.percent == nil ? " " : "% \(display.appearance.numberCaption)")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .opacity(display.awaitingReset ? 0.6 : 1)
    }
}

// MARK: - Large Widget View

struct ClaudeUsageLargeView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if entry.snapshot == nil {
            ProblemView(message: entry.notice ?? "No usage yet.", style: .large, cause: entry.cause)
        } else {
            let limits = entry.limits
            VStack(spacing: 0) {
                // Title bar
                HStack {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(limits[0].color)
                            .frame(width: 4, height: 18)
                        Text("Claude Usage Monitor")
                            .font(.system(size: 14, weight: .bold))
                    }
                    Spacer()
                    if let fetchedAt = entry.fetchedAt {
                        Text("\(entry.isStale ? "Data from" : "Updated") \(fetchedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(entry.isStale ? Color.orange : Color.secondary)
                    }
                }
                .padding(.bottom, 14)

                ForEach(limits, id: \.kind) { limit in
                    UsageCard(title: limit.kind.cardTitle, display: limit, barHeight: limit.kind == limits[0].kind ? 10 : 8)
                        .padding(.bottom, 12)
                }

                Spacer(minLength: 0)
                if let notice = entry.notice {
                    Label(notice, systemImage: entry.cause?.symbol ?? ProblemCause.fallbackSymbol)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 0) {
                        ForEach(limits.prefix(2), id: \.kind) { limit in
                            StatBox(label: limit.kind.resetLabel, value: limit.percentText, color: limit.color)
                            Divider().frame(height: 30).padding(.horizontal, 8)
                        }
                        let tightest = entry.headline.limit.map { entry.display($0) }
                        StatBox(label: tightest.map { "Status · \($0.kind.shortLabel)" } ?? "Status",
                                value: tightest?.percent.map(statusText) ?? "—", color: tightest?.color ?? Color.secondary)
                    }
                }
            }
            .opacity(entry.isStale ? 0.85 : 1)
            .padding(16)
        }
    }

    func statusText(for util: Int) -> String {
        switch util {
        case 0..<30: return "Low"
        case 30..<60: return "Normal"
        case 60..<80: return "High"
        case 80..<95: return "Heavy"
        default: return "Limit!"
        }
    }
}

struct UsageCard: View {
    let title: String
    let display: LimitDisplay
    let barHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(display.percentText)
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
                    .foregroundStyle(display.color)
                    .contentTransition(.numericText(value: Double(display.percent ?? 0)))
            }
            UsageProgressBar(display: display, height: barHeight)
            let detail = [display.resetText, display.pace?.status.label].compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
        )
        .opacity(display.awaitingReset ? 0.6 : 1)
    }
}

/// A compact labeled bar for the medium widget.
struct MiniMetric: View {
    let title: String
    let display: LimitDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(display.percentText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(display.color)
            }
            UsageProgressBar(display: display, height: 5)
        }
        .opacity(display.awaitingReset ? 0.6 : 1)
    }
}

struct StatBox: View {
    let label: String
    let value: String
    let color: Color

    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Widget View Dispatcher

struct ClaudeUsageWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: ClaudeUsageEntry

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                ClaudeUsageSmallView(entry: entry)
            case .systemMedium:
                ClaudeUsageMediumView(entry: entry)
            case .systemLarge:
                ClaudeUsageLargeView(entry: entry)
            default:
                ClaudeUsageLargeView(entry: entry)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Widget Definition

struct ClaudeUsageWidget: Widget {
    // Keep this string stable: changing it removes widgets already placed on the desktop.
    let kind = "ClaudeUsageWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClaudeUsageProvider()) { entry in
            ClaudeUsageWidgetView(entry: entry)
        }
        .configurationDisplayName("Claude Usage")
        .description("Monitor your Claude AI usage limits and reset times.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: - Preview

#Preview("Large", as: .systemLarge) {
    ClaudeUsageWidget()
} timeline: {
    ClaudeUsageEntry.placeholder
}

#Preview("Medium", as: .systemMedium) {
    ClaudeUsageWidget()
} timeline: {
    ClaudeUsageEntry.placeholder
}

#Preview("Small", as: .systemSmall) {
    ClaudeUsageWidget()
} timeline: {
    ClaudeUsageEntry.placeholder
}
