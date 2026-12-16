import SwiftUI

// Pure views with no live state, so they can be rendered and checked in isolation.

/// The picture and text shown in the menu bar, such as a gauge and "F 94%", or a colored ring and "5h 22% ⚠︎F".
struct MenuBarLabel: View {
    let headline: Headline
    let isStale: Bool
    /// Why there are no numbers to show, or nil when there are numbers (or nothing is wrong).
    let problem: ProblemCause?
    var appearance: Appearance = .standard
    /// The shown limit, drawn with the chosen look. The ring uses its fill and color.
    var display: LimitDisplay? = nil
    var now: Date = Date()

    enum Icon: Equatable {
        case symbol(String)
        case ring
        case none
    }

    /// Problems, old data, and a passed reset always show their own symbol, whatever style is chosen, so they're
    /// never hidden. The menu bar draws only the first image in a label, so a nearly full limit that isn't shown is
    /// flagged in the text instead.
    var icon: Icon {
        if let problem { return .symbol(problem.symbol) }
        if isStale { return .symbol("clock.badge.exclamationmark") }
        if headline.awaitingReset { return .symbol("arrow.clockwise") }
        let used = headline.percent ?? 0
        switch appearance.menuBarIcon {
        case .status, .gauge: return .symbol(MenuBarSymbols.gauge(percentUsed: used))
        case .battery: return .symbol(MenuBarSymbols.battery(percentUsed: used))
        case .ring: return display?.percent == nil ? .symbol("gauge.with.dots.needle.33percent") : .ring
        case .none: return .none
        }
    }

    var text: String { headline.menuBarText(appearance.forMenuBar, now: now) }

    var accessibilityText: String {
        var parts = ["Claude usage"]
        let shown = appearance.forMenuBar
        if let limit = headline.limit {
            parts.append("\(limit.title), \(shown.percentText(UsageFormatting.wholePercent(headline.percent)))"
                         + (shown.numbers == .used ? " used" : ""))
        }
        if let warning = headline.hiddenWarningSummary { parts.append(warning) }
        if headline.awaitingReset { parts.append("waiting to confirm the reset") }
        if isStale { parts.append("data is out of date") }
        if let problem { parts.append(problem.title) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 4) {
            switch icon {
            case .symbol(let name):
                Image(systemName: name)
            case .ring:
                Image(nsImage: MenuBarRing.image(fraction: display?.barFraction ?? 0, tint: display?.tint))
            case .none:
                EmptyView()
            }
            if !text.isEmpty {
                Text(text)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }
}

/// One account's part of the panel.
struct MenuAccountState: Identifiable {
    let id: String
    /// Shown as a heading only when there's more than one account.
    let name: String?
    let snapshot: UsageSnapshot?
    let lastSuccessAt: Date?
    let error: UsageError?
    let cooldown: Cooldown?
    /// True when this account isn't connected yet.
    let needsSetup: Bool
    /// Where each limit is heading, so the line under it can warn before it runs out.
    var forecast: (LimitKind) -> ForecastOutcome? = { _ in nil }
}

/// The panel that opens when you click the menu bar item.
struct UsageMenuContent: View {
    let accounts: [MenuAccountState]
    let isRefreshing: Bool
    let refreshSeconds: Int
    let version: String
    let now: Date
    var appearance: Appearance = .standard
    /// Opens the setup assistant: for the given account, or for the first one when nil.
    var onSetUp: (String?) -> Void = { _ in }
    /// A newer version published on GitHub, if there is one.
    var updateVersion: String? = nil
    var onShowUpdate: () -> Void = {}
    var onChangeRefreshInterval: (Int) -> Void = { _ in }
    var onRefresh: () -> Void = {}
    var onOpenDashboard: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onQuit: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Claude Usage")
                    .font(.headline)
                Spacer()
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else if accounts.count == 1, let only = accounts.first {
                    UpdatedLabel(lastSuccessAt: only.lastSuccessAt, hasNumbers: only.snapshot != nil,
                                 refreshSeconds: refreshSeconds, now: now)
                }
            }

            if accounts.isEmpty {
                SetUpPrompt(onSetUp: { onSetUp(nil) })
            }
            ForEach(accounts) { account in
                MenuAccountSection(account: account, showsName: accounts.count > 1, refreshSeconds: refreshSeconds,
                                   now: now, appearance: appearance, onSetUp: { onSetUp(account.id) })
            }

            Picker("Refresh every", selection: Binding(get: { refreshSeconds }, set: onChangeRefreshInterval)) {
                ForEach(RefreshSchedule.choices, id: \.self) { seconds in
                    Text(RefreshSchedule.label(for: seconds)).tag(seconds)
                }
            }
            .pickerStyle(.menu)
            .font(.callout)

            Divider()

            HStack(spacing: 6) {
                Button("Refresh", action: onRefresh)
                    .disabled(isRefreshing)
                    .keyboardShortcut("r")
                Button("Dashboard", action: onOpenDashboard)
                    .keyboardShortcut("d")
                Button("Settings…", action: onOpenSettings)
                    .keyboardShortcut(",")
                Spacer()
                Button("Quit", action: onQuit)
                    .keyboardShortcut("q")
            }
            .controlSize(.small)

            HStack(spacing: 6) {
                Text(version)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let updateVersion {
                    Spacer()
                    Button(action: onShowUpdate) {
                        Label("Version \(updateVersion) is available", systemImage: "arrow.down.circle.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// "Updated 3:19 PM", or a clock and "Data from 2:55 PM" once the numbers are old. Words and an icon, not a fade.
struct UpdatedLabel: View {
    let lastSuccessAt: Date?
    let hasNumbers: Bool
    let refreshSeconds: Int
    let now: Date

    var body: some View {
        if let lastSuccessAt {
            let isStale = hasNumbers && Freshness.isStale(fetchedAt: lastSuccessAt, refreshSeconds: refreshSeconds, now: now)
            let time = lastSuccessAt.formatted(date: .omitted, time: .shortened)
            if isStale {
                Label {
                    Text("Data from \(time)")
                } icon: {
                    Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange)
                }
                .font(.caption)
            } else {
                Text("Updated \(time)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A problem line: the icon carries the color, the words stay readable.
struct ProblemLine: View {
    let text: String
    let symbol: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.orange)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SetUpPrompt: View {
    let onSetUp: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect your Claude account to see your limits here.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Set Up…", action: onSetUp)
                .buttonStyle(.borderedProminent)
        }
    }
}

/// One account: its problems, its limits, and its usage credits.
struct MenuAccountSection: View {
    let account: MenuAccountState
    let showsName: Bool
    let refreshSeconds: Int
    let now: Date
    let appearance: Appearance
    let onSetUp: () -> Void

    private var isStale: Bool {
        account.snapshot != nil && Freshness.isStale(fetchedAt: account.lastSuccessAt, refreshSeconds: refreshSeconds, now: now)
    }

    private var activeCooldown: Cooldown? {
        guard let cooldown = account.cooldown, cooldown.until > now else { return nil }
        return cooldown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsName, let name = account.name {
                HStack(alignment: .firstTextBaseline) {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    UpdatedLabel(lastSuccessAt: account.lastSuccessAt, hasNumbers: account.snapshot != nil,
                                 refreshSeconds: refreshSeconds, now: now)
                }
            }
            if let activeCooldown {
                ProblemLine(text: "Rate limited. Next try at \(activeCooldown.until.formatted(date: .omitted, time: .shortened)).",
                            symbol: "hourglass")
            }
            // A newer problem (for example after a manual retry during a long wait) is shown alongside the cooldown.
            if let error = account.error, !account.needsSetup, !(activeCooldown != nil && error.isRateLimited) {
                let cause = ProblemCause(error)
                ProblemLine(text: error.message, symbol: cause.symbol)
                if cause == .signIn || cause == .setup {
                    Button(cause == .signIn ? "Paste a New Key…" : "Finish Setup…", action: onSetUp)
                        .controlSize(.small)
                }
            }

            if account.needsSetup {
                SetUpPrompt(onSetUp: onSetUp)
            } else if let snapshot = account.snapshot {
                ForEach(LimitKind.visible(in: snapshot), id: \.self) { kind in
                    let display = LimitDisplay.make(kind, snapshot: snapshot, now: now, isStale: isStale, appearance: appearance)
                    MenuUsageRow(display: display,
                                 detail: GlanceNote.detail(display, forecast: account.forecast(kind),
                                                           credits: snapshot.credits, now: now))
                }
                if let credits = snapshot.credits {
                    MenuCreditsRow(credits: credits, appearance: appearance)
                }
            } else if account.error == nil {
                Text("Loading usage…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct MenuUsageRow: View {
    let display: LimitDisplay
    var detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(display.kind.title)
                    .font(.callout)
                Spacer()
                if display.warningText != nil {
                    Image(systemName: display.usingCredits ? "creditcard.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(display.color)
                }
                // The bar carries the color; the number stays in the text color so it's always readable.
                Text(display.percentText)
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(display.percent ?? 0)))
                    .animation(.snappy, value: display.percent)
            }
            UsageProgressBar(display: display, height: 6)
            if display.warningText != nil || !detail.isEmpty {
                (Text(display.warningText.map { "\($0) · " } ?? "").fontWeight(.semibold) + Text(detail))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(display.kind.title), \(display.accessibilityValue)" + (detail.isEmpty ? "" : ", \(detail)"))
    }
}

/// What usage credits have cost this billing period, and whether they'll pay once a limit runs out.
struct MenuCreditsRow: View {
    let credits: UsageCredits
    let appearance: Appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Usage credits")
                    .font(.callout)
                Spacer()
                Text(credits.amountText())
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .monospacedDigit()
            }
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage credits, \(credits.amountText()), \(credits.detailText())")
    }
}
