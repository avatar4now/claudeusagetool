import Foundation

/// The usage limits the app shows, in display order: the 5-hour session, the weekly limit for all models, then weekly
/// limits for single models or products (such as Fable), in the order Claude lists them.
enum LimitKind: Hashable, Codable, Sendable {
    case fiveHour
    case weekly
    /// A weekly limit for one model or product. The key is Claude's stable name for it, such as "fable"; the name is
    /// its label, such as "Fable". Two limits with the same key are the same limit, even if the label changes.
    case model(key: String, name: String)

    /// Fable's weekly limit.
    static let fableWeekly = LimitKind.model(key: "fable", name: "Fable")

    /// How long one window lasts. Model-specific weekly limits are assumed to last a week as well.
    var windowLength: TimeInterval {
        self == .fiveHour ? 5 * 3600 : 7 * 86_400
    }

    /// One or two characters for the menu bar, so every number names its limit.
    var shortLabel: String {
        switch self {
        case .fiveHour: return "5h"
        case .weekly: return "W"
        case .model(_, let name): return name.first.map { String($0).uppercased() } ?? "M"
        }
    }

    var title: String {
        switch self {
        case .fiveHour: return "5-hour session"
        case .weekly: return "Weekly · all models"
        case .model(_, let name): return "Weekly · \(name)"
        }
    }

    /// The model or product's label, or nil for the two limits every plan has.
    var modelName: String? {
        if case .model(_, let name) = self { return name }
        return nil
    }

    /// The limits to draw. Before there's a reading to go on, that's the two every plan has shown so far.
    static func visible(in snapshot: UsageSnapshot?) -> [LimitKind] {
        let reported = snapshot?.reportedLimits ?? []
        return reported.isEmpty ? [.fiveHour, .weekly] : reported
    }

    /// Up to `count` limits in their usual order, always including `keeping` (the one a headline shows),
    /// and how many were left out, so a small space can say so instead of dropping them silently.
    static func pick(_ kinds: [LimitKind], count: Int, keeping: LimitKind?) -> (shown: [LimitKind], hidden: Int) {
        guard count > 0 else { return ([], kinds.count) }
        var shown = Array(kinds.prefix(count))
        if let keeping, kinds.contains(keeping), !shown.contains(keeping) {
            shown[shown.count - 1] = keeping
        }
        return (shown, kinds.count - shown.count)
    }

    // MARK: Identity and saving

    /// A stable text form for settings: "fiveHour", "weekly", or "model:" and the key.
    var rawValue: String {
        switch self {
        case .fiveHour: return "fiveHour"
        case .weekly: return "weekly"
        case .model(let key, _): return "model:\(key)"
        }
    }

    /// Reads the text form back. A model's label isn't saved, so it's made from the key until a reading names it.
    /// "fableWeekly" is how versions before 1.8 saved Fable.
    init?(rawValue: String) {
        switch rawValue {
        case "fiveHour": self = .fiveHour
        case "weekly": self = .weekly
        case "fableWeekly": self = .fableWeekly
        default:
            guard rawValue.hasPrefix("model:") else { return nil }
            let key = String(rawValue.dropFirst("model:".count))
            guard !key.isEmpty else { return nil }
            self = .model(key: key, name: Self.name(fromKey: key))
        }
    }

    /// "claude_design" becomes "Claude design".
    static func name(fromKey key: String) -> String {
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// A key made from a label, for a limit that arrives without one: "Sonnet 5" becomes "sonnet_5".
    static func key(fromName name: String) -> String {
        let parts = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return parts.joined(separator: "_")
    }

    static func == (lhs: LimitKind, rhs: LimitKind) -> Bool { lhs.rawValue == rhs.rawValue }

    func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let kind = LimitKind(rawValue: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown limit \(text)"))
        }
        self = kind
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension UsageSnapshot {
    /// The limits this account has right now, in display order. The service sends null for one that doesn't apply,
    /// such as the 5-hour limit on a verified Ultra plan. A limit with a reset time but an unreadable percent stays,
    /// so it can't vanish at the moment it matters most.
    var reportedLimits: [LimitKind] {
        allLimits.filter { percent(for: $0) != nil || resetsAt(for: $0) != nil }
    }

    /// Every limit the reading mentions, reported or not, in display order.
    var allLimits: [LimitKind] {
        [.fiveHour, .weekly] + modelLimits.map { .model(key: $0.key, name: $0.name) }
    }

    /// Says why the 5-hour limit is gone, so it doesn't look like the app lost it.
    var missingLimitNote: String? {
        let limits = reportedLimits
        guard !limits.isEmpty, !limits.contains(.fiveHour) else { return nil }
        return "No 5-hour limit on this plan."
    }

    func percent(for limit: LimitKind) -> Double? {
        switch limit {
        case .fiveHour: return fiveHourPercent
        case .weekly: return weeklyPercent
        case .model(let key, _): return modelLimit(key)?.percent
        }
    }

    func resetsAt(for limit: LimitKind) -> Date? {
        switch limit {
        case .fiveHour: return fiveHourResetsAt
        case .weekly: return weeklyResetsAt
        case .model(let key, _): return modelLimit(key)?.resetsAt
        }
    }

    func modelLimit(_ key: String) -> ModelLimit? {
        modelLimits.first { $0.key == key }
    }
}

// MARK: - Pace

enum PaceStatus: Equatable, Sendable {
    case onPace
    case ahead(points: Int)
    case under(points: Int)

    var label: String {
        switch self {
        case .onPace: return "Even pace so far"
        case .ahead(let points): return "\(points) pts ahead of pace"
        case .under(let points): return "\(points) pts under pace"
        }
    }
}

struct PaceReading: Equatable, Sendable {
    /// How much of the window has passed, from 0 to 1. The bar's tick sits here.
    let elapsedFraction: Double
    let status: PaceStatus
}

/// Compares usage with how much of the window has passed. It describes, it doesn't predict:
/// "12 pts ahead" means more is used than an even spread would have used by now.
enum Pace {
    /// Hidden for the first 3% of a window, when a few messages would swing it wildly.
    static let minimumElapsedFraction = 0.03
    /// Within this many percentage points counts as on pace.
    static let tolerance = 5.0

    static func reading(percent: Double?, resetsAt: Date?, window: TimeInterval, now: Date) -> PaceReading? {
        guard let percent, let resetsAt, window > 0 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0, remaining <= window + 60 else { return nil }
        let elapsed = min(max(1 - remaining / window, 0), 1)
        guard elapsed >= minimumElapsedFraction else { return nil }
        let delta = percent - elapsed * 100
        let status: PaceStatus
        if abs(delta) < tolerance {
            status = .onPace
        } else if delta > 0 {
            status = .ahead(points: Int(delta.rounded()))
        } else {
            status = .under(points: Int((-delta).rounded()))
        }
        return PaceReading(elapsedFraction: elapsed, status: status)
    }
}

// MARK: - Menu bar headline

/// Which limit the menu bar shows: the one closest to full, or one picked in Settings.
enum MenuBarMetric: Hashable, Sendable {
    case auto
    case limit(LimitKind)

    static let fiveHour = MenuBarMetric.limit(.fiveHour)
    static let weekly = MenuBarMetric.limit(.weekly)
    static let fableWeekly = MenuBarMetric.limit(.fableWeekly)

    var title: String {
        switch self {
        case .auto: return "Closest to full"
        case .limit(let kind): return kind.title
        }
    }

    var limit: LimitKind? {
        if case .limit(let kind) = self { return kind }
        return nil
    }

    /// How the choice is saved: "auto", or the limit's text form. Versions before 1.8 saved Fable as "fableWeekly".
    var rawValue: String {
        switch self {
        case .auto: return "auto"
        case .limit(let kind): return kind.rawValue
        }
    }

    init?(rawValue: String) {
        if rawValue == "auto" {
            self = .auto
        } else if let kind = LimitKind(rawValue: rawValue) {
            self = .limit(kind)
        } else {
            return nil
        }
    }

    /// The menu's choices: closest to full, each limit the account has, and the current choice even when the account
    /// no longer reports it, so the picker never loses its selection.
    static func choices(for snapshot: UsageSnapshot?, keeping current: MenuBarMetric) -> [MenuBarMetric] {
        var choices: [MenuBarMetric] = [.auto] + LimitKind.visible(in: snapshot).map { .limit($0) }
        if !choices.contains(current) { choices.append(current) }
        return choices
    }
}

/// What the menu bar shows.
struct Headline: Equatable, Sendable {
    let limit: LimitKind?
    let text: String
    /// Limits the menu bar isn't showing that are at or above 90% and haven't passed their reset, in display order.
    let hiddenWarningLimits: [LimitKind]
    /// True when the shown limit's reset time has passed but no new reading has confirmed it.
    let awaitingReset: Bool
    /// The shown limit's percentage and reset time, for menu bar styles that show more than the headline text.
    var percent: Double? = nil
    var resetsAt: Date? = nil
    /// Hidden limits at or above this percentage are flagged.
    var warningAt: Double = Headline.hiddenWarningThreshold

    static let hiddenWarningThreshold = 90.0
    /// The warning sign drawn as a plain text glyph (not a color emoji), so it matches the menu bar's text.
    static let warningSign = "\u{26A0}\u{FE0E}"

    /// True when a limit the menu bar isn't showing is at or above 90%.
    var hiddenLimitWarning: Bool { !hiddenWarningLimits.isEmpty }

    /// The menu bar's text in the standard style, such as "5h 22% ⚠︎F".
    var menuBarText: String { menuBarText(.standard) }

    /// The menu bar's text in the chosen style, such as "5h 22% ⚠︎F", "22%", "5h 22% · 2h 10m", or "78% left".
    /// The menu bar draws only one symbol, so a warning about a hidden limit is part of the text, and it stays even
    /// when the style asks for no text.
    func menuBarText(_ appearance: Appearance, now: Date = Date(), calendar: Calendar = .current,
                     locale: Locale = .current) -> String {
        guard let limit else { return text }
        let number = appearance.percentText(UsageFormatting.wholePercent(percent))
        var base: String
        switch appearance.menuBarText {
        case .labelAndPercent:
            base = "\(limit.shortLabel) \(number)"
        case .percentOnly:
            base = number
        case .percentAndReset:
            base = "\(limit.shortLabel) \(number)"
            if !awaitingReset, let resetsAt, resetsAt > now {
                let piece = appearance.resetStyle == .clockTime
                    ? UsageFormatting.moment(resetsAt, now: now, calendar: calendar, locale: locale)
                    : UsageFormatting.resetText(until: resetsAt, now: now)
                if let piece { base += " · \(piece)" }
            }
        case .none:
            base = ""
        }
        guard hiddenLimitWarning else { return base }
        let flag = Self.warningSign + hiddenWarningLimits.map(\.shortLabel).joined(separator: " ")
        return base.isEmpty ? flag : "\(base) \(flag)"
    }

    /// Names the hidden limits for VoiceOver, such as "Weekly · Fable is above 90 percent". Nil when there are none.
    var hiddenWarningSummary: String? {
        guard hiddenLimitWarning else { return nil }
        let names = hiddenWarningLimits.map(\.title).joined(separator: " and ")
        return "\(names) \(hiddenWarningLimits.count == 1 ? "is" : "are") above \(Int(warningAt)) percent"
    }

    /// "Closest to full" picks the highest reported percentage among windows that haven't reset yet; ties go to
    /// the earlier limit in display order. That is not a forecast of which limit you'll hit first. A chosen limit
    /// the account doesn't have falls back to the same choice, so the menu bar never sits on a dash.
    static func make(for snapshot: UsageSnapshot?, metric: MenuBarMetric, now: Date = Date(),
                     warningAt: Double = hiddenWarningThreshold) -> Headline {
        let empty = Headline(limit: nil, text: "—", hiddenWarningLimits: [], awaitingReset: false, warningAt: warningAt)
        guard let snapshot else { return empty }
        let reported = snapshot.allLimits.compactMap { kind in snapshot.percent(for: kind).map { (kind, $0) } }
        let current = reported.filter { !ResetBoundary.isAwaitingReset(snapshot.resetsAt(for: $0.0), now: now) }
        let shown: LimitKind?
        // The reading's own copy of a chosen limit carries the name Claude uses for it now.
        if let fixed = metric.limit, let match = snapshot.reportedLimits.first(where: { $0 == fixed }) {
            shown = match
        } else {
            shown = highest(current.isEmpty ? reported : current)
        }
        guard let shown else { return empty }
        let text = "\(shown.shortLabel) \(UsageFormatting.percentText(snapshot.percent(for: shown)))"
        let warnings = current.filter { $0.0 != shown && $0.1 >= warningAt }.map(\.0)
        return Headline(limit: shown, text: text, hiddenWarningLimits: warnings,
                        awaitingReset: ResetBoundary.isAwaitingReset(snapshot.resetsAt(for: shown), now: now),
                        percent: snapshot.percent(for: shown), resetsAt: snapshot.resetsAt(for: shown), warningAt: warningAt)
    }

    private static func highest(_ readings: [(LimitKind, Double)]) -> LimitKind? {
        readings.reduce(nil as (LimitKind, Double)?) { best, next in
            guard let best else { return next }
            return next.1 > best.1 ? next : best
        }?.0
    }
}

// MARK: - Freshness

enum Freshness {
    /// A reading is stale after three refresh intervals pass without a successful fetch.
    static let missedIntervals = 3

    static func staleAt(fetchedAt: Date, refreshSeconds: Int) -> Date {
        fetchedAt.addingTimeInterval(TimeInterval(refreshSeconds * missedIntervals))
    }

    static func isStale(fetchedAt: Date?, refreshSeconds: Int, now: Date) -> Bool {
        guard let fetchedAt else { return true }
        let age = now.timeIntervalSince(fetchedAt)
        return age < -60 || now > staleAt(fetchedAt: fetchedAt, refreshSeconds: refreshSeconds)
    }
}

// MARK: - One limit, ready to draw

/// Everything a bar needs, shared by the widget and the menu bar panel so both tell the same story.
struct LimitDisplay: Equatable, Sendable {
    let kind: LimitKind
    /// Whole percent rounded down, or nil when the service didn't report it.
    let percent: Int?
    let resetsAt: Date?
    let awaitingReset: Bool
    /// Nil when pace can't be trusted: stale data, a passed reset, or too early in the window.
    let pace: PaceReading?
    let resetText: String?
    /// The chosen look: colors, used or left, and pace marks.
    var appearance: Appearance = .standard
    /// The limit is used up and usage credits are paying for more.
    var usingCredits = false

    /// "94%" or "6% left".
    var percentText: String { appearance.percentText(percent) }
    /// The bare number for a big display with a caption, such as "94" or "6".
    var numberText: String { appearance.numberText(percent) }
    /// The color for this limit, or nil when its percentage is unknown.
    var tint: RGB? { appearance.color(percent: percent.map(Double.init), pace: pace) }
    /// How much of a bar or ring to fill.
    var barFraction: Double { percent.map(appearance.barFraction) ?? 0 }
    /// At or past the red level, which every view marks with words and an icon as well as color.
    var isPastWarning: Bool { (percent ?? 0) >= appearance.redAt }

    /// Words for a warning, so it never rests on color alone.
    var warningText: String? {
        guard let percent, isPastWarning else { return nil }
        if usingCredits { return "Using credits" }
        return percent >= 100 ? "Limit reached" : "Near the limit"
    }

    /// The number as VoiceOver reads it, with any warning: "93 percent used, near the limit".
    var accessibilityValue: String {
        guard let percent else { return "not reported" }
        let number = "\(appearance.shownPercent(percent)) percent \(appearance.numberCaption)"
        return warningText.map { "\(number), \($0.prefix(1).lowercased() + $0.dropFirst())" } ?? number
    }

    /// Where to draw the even-pace tick, or nil when pace is unknown or pace marks are turned off.
    var paceMarkFraction: Double? {
        guard appearance.showPaceGuides, let pace else { return nil }
        return appearance.paceMarkFraction(pace.elapsedFraction)
    }

    static func make(_ kind: LimitKind, snapshot: UsageSnapshot?, now: Date, isStale: Bool,
                     appearance: Appearance = .standard, calendar: Calendar = .current,
                     locale: Locale = .current) -> LimitDisplay {
        let percent = snapshot?.percent(for: kind)
        let resetsAt = snapshot?.resetsAt(for: kind)
        let awaiting = ResetBoundary.isAwaitingReset(resetsAt, now: now)
        let pace = (isStale || awaiting) ? nil
            : Pace.reading(percent: percent, resetsAt: resetsAt, window: kind.windowLength, now: now)
        let resetText = awaiting
            ? "Awaiting reset"
            : UsageFormatting.resetPhrase(until: resetsAt, now: now, style: appearance.resetStyle, calendar: calendar, locale: locale)
        let usingCredits = !awaiting && (percent ?? 0) >= 100 && snapshot?.credits?.isEnabled == true
        return LimitDisplay(kind: kind, percent: UsageFormatting.wholePercent(percent), resetsAt: resetsAt,
                            awaitingReset: awaiting, pace: pace, resetText: resetText, appearance: appearance,
                            usingCredits: usingCredits)
    }
}

// MARK: - The line under a limit

/// The short line under a limit in the panel and on dashboard cards: the reset, then either the forecast's warning or
/// how usage compares with an even pace. A warning from the forecast wins, so the two never disagree.
enum GlanceNote {
    static func detail(_ display: LimitDisplay, forecast: ForecastOutcome?, credits: UsageCredits?, now: Date,
                       calendar: Calendar = .current, locale: Locale = .current) -> String {
        var parts = [display.resetText].compactMap { $0 }
        if case .forecast(let projection) = forecast, let runsOutAt = projection.runsOutAt {
            let when = UsageFormatting.moment(runsOutAt, now: now, calendar: calendar, locale: locale)
            parts.append(credits?.isEnabled == true ? "Credits start around \(when)" : "Runs out around \(when)")
        } else if let pace = display.pace?.status.label {
            parts.append(pace)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Reset boundaries

enum ResetBoundary {
    /// How long after a reset to ask for fresh numbers, so the service has had time to roll over.
    static let confirmationDelay: TimeInterval = 30

    /// True once the expected reset time has passed but no new reading has confirmed it.
    /// Passing time alone never turns a limit into 0%.
    static func isAwaitingReset(_ resetsAt: Date?, now: Date) -> Bool {
        guard let resetsAt else { return false }
        return resetsAt <= now
    }

    /// Distinct reset times between now and the next reload, where the widget should redraw.
    static func entryDates(for snapshot: UsageSnapshot?, now: Date, before end: Date) -> [Date] {
        guard let snapshot else { return [] }
        let dates = snapshot.allLimits.compactMap { snapshot.resetsAt(for: $0) }.filter { $0 > now && $0 < end }
        return Array(Set(dates)).sorted()
    }
}
