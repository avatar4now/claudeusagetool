import AppIntents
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
    /// The account shown. Its name is set only when there's more than one account, so a lone account isn't labeled.
    var accountID: String? = nil
    var accountName: String? = nil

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

    /// Where a click goes: Settings when the problem needs a person to fix it, otherwise the dashboard.
    var link: URL {
        let account = accountID == AccountList.defaultID ? nil : accountID
        return (cause?.needsAction == true ? AppLink.settings(account: account) : .dashboard(account: account)).url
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

/// The widget remembers its own cooldown in its sandbox container, one per account. The app can't see it, and the
/// widget never writes into the app's shared keychain items.
enum WidgetCooldown {
    private static let untilKey = "rateLimitUntil"
    private static let fromServerKey = "rateLimitFromServer"
    private static let reviewKey = "rateLimitNeedsReview"
    private static let countKey = "rateLimitCount"
    private static let lastAtKey = "rateLimitLastAt"

    /// The first account keeps the names used before there were several.
    private static func key(_ name: String, _ account: String) -> String {
        account == AccountList.defaultID ? name : "\(name)-\(account)"
    }

    static func load(account: String) -> Cooldown? {
        let defaults = UserDefaults.standard
        guard let until = defaults.object(forKey: key(untilKey, account)) as? Date else { return nil }
        return Cooldown(until: until, fromServer: defaults.bool(forKey: key(fromServerKey, account)),
                        needsReview: defaults.bool(forKey: key(reviewKey, account)))
    }

    static func record(account: String, retryAfter: TimeInterval?, refreshSeconds: Int, now: Date) -> Cooldown {
        let defaults = UserDefaults.standard
        let count = RateLimitStreak.next(previous: defaults.integer(forKey: key(countKey, account)),
                                         lastRateLimitAt: defaults.object(forKey: key(lastAtKey, account)) as? Date, now: now)
        defaults.set(now, forKey: key(lastAtKey, account))
        let cooldown = BackoffPolicy.cooldown(afterRateLimit: count, retryAfter: retryAfter, refreshSeconds: refreshSeconds,
                                              now: now, jitter: Double.random(in: 0...1))
        defaults.set(count, forKey: key(countKey, account))
        defaults.set(cooldown.until, forKey: key(untilKey, account))
        defaults.set(cooldown.fromServer, forKey: key(fromServerKey, account))
        defaults.set(cooldown.needsReview, forKey: key(reviewKey, account))
        return cooldown
    }

    static func clear(account: String) {
        let defaults = UserDefaults.standard
        [untilKey, fromServerKey, reviewKey, countKey, lastAtKey].forEach { defaults.removeObject(forKey: key($0, account)) }
    }
}

// MARK: - Choosing an account

/// The saved accounts, read from the app's keychain item. The widget only reads it.
enum WidgetAccounts {
    static func list() throws -> AccountList {
        KeychainCredentialStore.preventKeychainDialogs()
        return try KeychainAccountListStore(item: KeychainCredentialStore()).load()
    }

    static func summaries() -> [AccountSummary] {
        (try? list())?.summaries ?? []
    }
}

/// One saved account, as Edit Widget lists it. It carries the name and id only, never a key.
struct AccountEntity: AppEntity {
    let id: String
    let name: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Account" }
    static var defaultQuery: AccountQuery { AccountQuery() }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

extension AccountEntity {
    init(_ summary: AccountSummary) {
        self.init(id: summary.id, name: summary.name)
    }
}

struct AccountQuery: EntityQuery {
    func entities(for identifiers: [AccountEntity.ID]) async throws -> [AccountEntity] {
        WidgetAccounts.summaries().filter { identifiers.contains($0.id) }.map(AccountEntity.init)
    }

    func suggestedEntities() async throws -> [AccountEntity] {
        WidgetAccounts.summaries().map(AccountEntity.init)
    }

    /// A new widget shows the main account.
    func defaultResult() async -> AccountEntity? {
        WidgetAccounts.summaries().first.map(AccountEntity.init)
    }
}

/// Edit Widget's one choice: which account to show.
struct SelectAccountIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Account" }
    static var description: IntentDescription { "Choose which Claude account this widget shows." }

    @Parameter(title: "Account")
    var account: AccountEntity?
}

// MARK: - Fetching

struct ClaudeAPIFetcher {
    /// Shows the app's latest numbers when they're fresh and belong to the saved credentials. Otherwise it fetches,
    /// unless a rate limit says to wait, and keeps the last good numbers (marked stale) through unclear failures.
    /// The account chosen in Edit Widget, or the main account when none was chosen or it was removed.
    static func currentEntry(accountID: String?, now: Date = Date()) async -> ClaudeUsageEntry {
        // The widget runs in the background, so a keychain problem must become a message, never a dialog.
        let list: AccountList
        do {
            list = try WidgetAccounts.list()
        } catch {
            let usageError = error as? UsageError ?? .keychain(errSecInternalComponent)
            logger.error("Keychain read failed: \(usageError.message, privacy: .public)")
            let state = KeychainUsageStateStore().load()
            var entry = ClaudeUsageEntry.problem(usageError, refreshSeconds: RefreshSchedule.sanitized(state?.refreshSeconds),
                                                 now: now)
            entry.appearance = state?.appearance ?? .standard
            return entry
        }
        guard let account = accountID.flatMap(list.account) ?? list.main else {
            logger.notice("No credentials in the keychain")
            let state = KeychainUsageStateStore().load()
            var entry = ClaudeUsageEntry.problem(.noCredentials, refreshSeconds: RefreshSchedule.sanitized(state?.refreshSeconds),
                                                 now: now)
            entry.appearance = state?.appearance ?? .standard
            return entry
        }
        let state = KeychainUsageStateStore(account: AccountStorage.stateItemAccount(for: account.id)).load()
        var entry = await entry(account: account, now: now, state: state)
        entry.appearance = state?.appearance ?? .standard
        entry.accountID = account.id
        entry.accountName = list.accounts.count > 1 ? account.name : nil
        return entry
    }

    private static func entry(account: Account, now: Date, state: SharedUsageState?) async -> ClaudeUsageEntry {
        let refreshSeconds = RefreshSchedule.sanitized(state?.refreshSeconds)
        let config = account.config
        guard !config.isEmpty else {
            logger.notice("The chosen account has no credentials")
            return .problem(.noCredentials, refreshSeconds: refreshSeconds, now: now)
        }

        let cached: CachedReading?
        switch WidgetPlan.decide(state: state, generation: config.generation,
                                 widgetCooldown: WidgetCooldown.load(account: account.id), now: now) {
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
            WidgetCooldown.clear(account: account.id)
            logger.notice("Usage fetched via \(report.route.rawValue, privacy: .public)")
            return ClaudeUsageEntry(date: now, snapshot: report.snapshot, fetchedAt: now, refreshSeconds: refreshSeconds,
                                    notice: nil, nextAttempt: nil)
        case .failure(let error):
            logger.error("Usage fetch failed: \(error.message, privacy: .public)")
            var nextAttempt: Date?
            if error.isRateLimited {
                nextAttempt = WidgetCooldown.record(account: account.id, retryAfter: error.retryAfter,
                                                    refreshSeconds: refreshSeconds, now: now).until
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

/// Builds a timeline for one account. Both widgets use it.
enum ClaudeUsageTimeline {
    static func make(accountID: String?) async -> Timeline<ClaudeUsageEntry> {
        let now = Date()
        let entry = await ClaudeAPIFetcher.currentEntry(accountID: accountID, now: now)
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
        return Timeline(entries: entries, policy: .after(next))
    }
}

/// The original widget: always the main account. It stays a plain widget, because macOS can't draw widgets placed
/// before there was a choice once the same widget starts asking for one.
struct ClaudeUsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClaudeUsageEntry {
        .placeholder
    }

    func getSnapshot(in context: Context, completion: @escaping (ClaudeUsageEntry) -> Void) {
        if context.isPreview {
            completion(.placeholder)
            return
        }
        Task { completion(await ClaudeAPIFetcher.currentEntry(accountID: nil)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ClaudeUsageEntry>) -> Void) {
        Task { completion(await ClaudeUsageTimeline.make(accountID: nil)) }
    }
}

/// The widget for one account you choose with Edit Widget.
struct AccountUsageProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ClaudeUsageEntry {
        .placeholder
    }

    func snapshot(for configuration: SelectAccountIntent, in context: Context) async -> ClaudeUsageEntry {
        if context.isPreview { return .placeholder }
        return await ClaudeAPIFetcher.currentEntry(accountID: configuration.account?.id)
    }

    func timeline(for configuration: SelectAccountIntent, in context: Context) async -> Timeline<ClaudeUsageEntry> {
        await ClaudeUsageTimeline.make(accountID: configuration.account?.id)
    }
}

// MARK: - Subviews

// UsageProgressBar, UsageRingTrack, and LimitDisplay's text and color live in Shared/, so the menu bar matches.
// Numbers stay in the text color; the bar or ring carries the color, and a warning adds an icon and words.

extension LimitKind {
    /// A label short enough for the space under the medium widget's ring.
    var ringLabel: String {
        switch self {
        case .fiveHour: return "5-hour"
        case .weekly: return "Weekly"
        case .model(_, let name): return name
        }
    }
}

extension LimitDisplay {
    /// The reset, then the pace, for a line under a bar.
    var detail: String {
        [resetText, pace?.status.label].compactMap { $0 }.joined(separator: " · ")
    }

    var warningSymbol: String {
        usingCredits ? "creditcard.fill" : "exclamationmark.triangle.fill"
    }

    func accessibilityLabel(withDetail: Bool = true) -> String {
        "\(kind.title), \(accessibilityValue)" + (withDetail && !detail.isEmpty ? ", \(detail)" : "")
    }
}

/// A limit's number, in the text color, with a warning icon in front once it's past the warning level.
struct LimitNumber: View {
    let display: LimitDisplay
    var size: CGFloat = 11
    var weight: Font.Weight = .semibold

    var body: some View {
        HStack(spacing: 3) {
            if display.warningText != nil {
                Image(systemName: display.warningSymbol)
                    .font(.system(size: size * 0.8, weight: .bold))
                    .foregroundStyle(display.color)
            }
            Text(display.percentText)
                .font(.system(size: size, weight: weight, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(display.percent ?? 0)))
        }
        .lineLimit(1)
    }
}

/// The bottom line: a problem, a stale warning, or (when all is well) the given text.
/// The icon carries the color; the words stay in a readable text color.
struct StatusLine: View {
    let entry: ClaudeUsageEntry
    let normalText: String?
    var size: CGFloat = 11

    var body: some View {
        if let notice = entry.notice {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Image(systemName: entry.cause?.symbol ?? ProblemCause.fallbackSymbol)
                    .font(.system(size: size - 1))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(notice)
                    .font(.system(size: size))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
        } else if entry.isStale, let fetchedAt = entry.fetchedAt {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: size - 1))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Numbers from \(fetchedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: size))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        } else if let normalText, !normalText.isEmpty {
            Text(normalText)
                .font(.system(size: size))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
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
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .minimumScaleFactor(0.85)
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
                        .minimumScaleFactor(0.85)
                    if needsAction {
                        Text("Click to fix it in Settings.")
                            .font(.system(size: 11, weight: .medium))
                    }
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
                    Text("Click to fix it in Settings.")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .padding()
        }
    }
}

/// "+2 more" under a short list, so limits that don't fit aren't silently left out.
struct MoreLimitsNote: View {
    let hidden: Int

    var body: some View {
        if hidden > 0 {
            Text("+\(hidden) more in the app")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
            // The big number is the limit closest to full, labeled with which limit it is (for example "F 94%").
            let headline = entry.headline
            let headlineDisplay = headline.limit.map { entry.display($0) }
            let pick = LimitKind.pick(LimitKind.visible(in: entry.snapshot), count: 3, keeping: headline.limit)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(entry.accountName ?? "Claude")
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if let headlineDisplay {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(headlineDisplay.kind.shortLabel)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                            LimitNumber(display: headlineDisplay, size: 18, weight: .heavy)
                        }
                        .minimumScaleFactor(0.7)
                    } else {
                        Text(headline.text)
                            .font(.system(size: 18, weight: .heavy, design: .rounded))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headlineDisplay.map { "Closest to full: \($0.accessibilityLabel(withDetail: false))" }
                                    ?? headline.text)

                ForEach(pick.shown, id: \.self) { kind in
                    SmallBar(display: entry.display(kind))
                }
                MoreLimitsNote(hidden: pick.hidden)

                Spacer(minLength: 0)
                StatusLine(entry: entry, normalText: headlineDisplay?.resetText)
            }
            .padding(12)
        }
    }
}

struct SmallBar: View {
    let display: LimitDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(display.kind.title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                LimitNumber(display: display)
            }
            UsageProgressBar(display: display, height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.accessibilityLabel())
    }
}

// MARK: - Medium Widget View

struct ClaudeUsageMediumView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if entry.snapshot == nil {
            ProblemView(message: entry.notice ?? "No usage yet.", style: .medium, cause: entry.cause)
        } else {
            let kinds = LimitKind.visible(in: entry.snapshot)
            // The ring shows the same limit the menu bar and small widget lead with.
            let main = entry.display(entry.headline.limit ?? kinds[0])
            let pick = LimitKind.pick(kinds.filter { $0 != main.kind }, count: 3, keeping: nil)
            HStack(spacing: 16) {
                VStack(spacing: 6) {
                    UsageRing(display: main)
                        .frame(width: 74, height: 74)
                    HStack(spacing: 3) {
                        if main.warningText != nil {
                            Image(systemName: main.warningSymbol)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(main.color)
                        }
                        Text(main.kind.ringLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                .frame(width: 84)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(main.accessibilityLabel())

                VStack(alignment: .leading, spacing: 7) {
                    Text(entry.accountName.map { "Claude Usage · \($0)" } ?? "Claude Usage")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)

                    ForEach(pick.shown, id: \.self) { kind in
                        MiniMetric(display: entry.display(kind))
                    }
                    MoreLimitsNote(hidden: pick.hidden)

                    Spacer(minLength: 0)
                    StatusLine(entry: entry, normalText: "\(main.kind.ringLabel): "
                               + [main.warningText, main.resetText].compactMap { $0 }.joined(separator: " · "))
                }
            }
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
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText(value: Double(display.percent ?? 0)))
                Text(display.percent == nil ? " " : "% \(display.appearance.numberCaption)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
        }
    }
}

// MARK: - Large Widget View

struct ClaudeUsageLargeView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if entry.snapshot == nil {
            ProblemView(message: entry.notice ?? "No usage yet.", style: .large, cause: entry.cause)
        } else {
            let headline = entry.headline.limit
            let pick = LimitKind.pick(LimitKind.visible(in: entry.snapshot), count: 4, keeping: headline)
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.accountName.map { "Claude Usage · \($0)" } ?? "Claude Usage")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer()
                    if let fetchedAt = entry.fetchedAt, !entry.isStale {
                        Text("Updated \(fetchedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 12)

                VStack(spacing: 10) {
                    ForEach(pick.shown, id: \.self) { kind in
                        UsageCard(display: entry.display(kind), barHeight: kind == headline ? 10 : 7)
                    }
                }
                MoreLimitsNote(hidden: pick.hidden)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)

                Spacer(minLength: 0)
                if let credits = entry.snapshot?.credits {
                    CreditsLine(credits: credits)
                        .padding(.bottom, 6)
                }
                StatusLine(entry: entry, normalText: nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
    }
}

struct UsageCard: View {
    let display: LimitDisplay
    let barHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(display.kind.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                LimitNumber(display: display, size: 17, weight: .heavy)
            }
            UsageProgressBar(display: display, height: barHeight)
            let detail = [display.warningText, display.detail.isEmpty ? nil : display.detail]
                .compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.accessibilityLabel())
    }
}

/// Usage credits in one line: what they've cost, and whether they'll pay past a limit.
struct CreditsLine: View {
    let credits: UsageCredits

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "creditcard")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("Usage credits")
                .font(.system(size: 11, weight: .semibold))
            Text(credits.amountText())
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
            Text(credits.detailText())
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage credits, \(credits.amountText()), \(credits.detailText())")
    }
}

/// A compact labeled bar for the medium widget.
struct MiniMetric: View {
    let display: LimitDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(display.kind.title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                LimitNumber(display: display)
            }
            UsageProgressBar(display: display, height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.accessibilityLabel())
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
        .widgetURL(entry.link)
    }
}

// MARK: - Widget Definition

struct ClaudeUsageWidget: Widget {
    // Keep this string stable, and keep this a plain (not configurable) widget: changing either breaks or removes
    // widgets already placed on the desktop.
    let kind = "ClaudeUsageWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClaudeUsageProvider()) { entry in
            ClaudeUsageWidgetView(entry: entry)
        }
        .configurationDisplayName("Claude Usage")
        .description("Your Claude usage limits and when they reset, for your main account.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

/// The same widget for any one account, picked with Edit Widget.
struct ClaudeUsageAccountWidget: Widget {
    // Keep this string stable too.
    let kind = "ClaudeUsageAccountWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectAccountIntent.self, provider: AccountUsageProvider()) { entry in
            ClaudeUsageWidgetView(entry: entry)
        }
        .configurationDisplayName("Claude Usage for One Account")
        .description("Shows the account you choose. Right-click the widget and choose Edit Widget to pick it.")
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
