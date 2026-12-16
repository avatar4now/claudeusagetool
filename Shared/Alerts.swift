import Foundation

/// What the app sends notifications about.
struct AlertSettings: Codable, Equatable, Sendable {
    var isEnabled = true
    /// Percentages that trigger a warning, lowest first. Empty means no warnings.
    var thresholds: [Int] = [80, 95]
    /// Say when usage credits start paying because a limit ran out.
    var creditsStarted = true
    /// Say when a limit that was past the first warning resets.
    var limitReset = false

    init() {}

    /// Sorted, without repeats or values outside 1–100.
    func sanitized() -> AlertSettings {
        var copy = self
        copy.thresholds = Array(Set(thresholds.filter { (1...100).contains($0) })).sorted()
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, thresholds, creditsStarted, limitReset
    }

    /// Each field falls back to its default on its own, so one bad value can't reset the rest.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ defaultValue: T) -> T {
            ((try? container.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? defaultValue
        }
        let fallback = AlertSettings()
        isEnabled = value(.isEnabled, fallback.isEnabled)
        thresholds = value(.thresholds, fallback.thresholds)
        creditsStarted = value(.creditsStarted, fallback.creditsStarted)
        limitReset = value(.limitReset, fallback.limitReset)
        self = sanitized()
    }
}

/// Why an alert was sent.
enum AlertReason: Equatable, Sendable {
    case threshold(Int)
    case creditsStarted
    case reset
}

/// One notification to send.
struct UsageAlert: Equatable, Sendable {
    /// Stable for one limit, reason, and window, so the same alert never shows twice.
    let id: String
    let reason: AlertReason
    let limit: LimitKind
    let title: String
    /// The account's name, when there's more than one account.
    let subtitle: String?
    let body: String
}

/// The alerts to send now, and the updated record of what has been sent.
struct AlertCheck: Equatable, Sendable {
    let alerts: [UsageAlert]
    let sent: [String: Date]
}

enum AlertPolicy {
    /// How long a sent alert is remembered: longer than any window, so each alert fires once per window.
    static let memory: TimeInterval = 8 * 86_400

    /// Compares a new reading with the alerts already sent. Pure: the app stores `sent` and posts the alerts.
    static func check(_ snapshot: UsageSnapshot, previous: UsageSnapshot?, settings: AlertSettings, sent: [String: Date],
                      accountName: String? = nil, now: Date, calendar: Calendar = .current,
                      locale: Locale = .current) -> AlertCheck {
        var ledger = sent.filter { now.timeIntervalSince($0.value) < memory }
        guard settings.isEnabled else { return AlertCheck(alerts: [], sent: ledger) }
        var alerts: [UsageAlert] = []

        func send(_ id: String, _ reason: AlertReason, _ limit: LimitKind, title: String, body: String) {
            ledger[id] = now
            alerts.append(UsageAlert(id: id, reason: reason, limit: limit, title: title, subtitle: accountName, body: body))
        }

        for limit in snapshot.allLimits {
            guard let percent = snapshot.percent(for: limit) else { continue }
            let resetsAt = snapshot.resetsAt(for: limit)
            // Numbers from a window that has already ended say nothing about now.
            guard !ResetBoundary.isAwaitingReset(resetsAt, now: now) else { continue }
            let window = windowKey(resetsAt)
            let whole = UsageFormatting.wholePercent(percent) ?? 0
            let resetText = resetsAt.map { UsageFormatting.resetMoment($0, now: now, calendar: calendar, locale: locale) }

            let crossed = settings.thresholds.filter { whole >= $0 }
            let fresh = crossed.filter { ledger[key(limit, "\($0)", window)] == nil }
            let creditsID = key(limit, "credits", window)
            if percent >= 100, snapshot.credits?.isEnabled == true, settings.creditsStarted, ledger[creditsID] == nil {
                // Credits keep work going, so that's the news, not the warning.
                crossed.forEach { ledger[key(limit, "\($0)", window)] = now }
                send(creditsID, .creditsStarted, limit, title: "Usage credits are paying",
                     body: "\(limit.title) is used up. Credits cover you until it resets"
                        + (resetText.map { " \($0)." } ?? "."))
            } else if let highest = fresh.last {
                // Only the highest new threshold is worth a notification; the lower ones are marked so they don't follow.
                fresh.dropLast().forEach { ledger[key(limit, "\($0)", window)] = now }
                send(key(limit, "\(highest)", window), .threshold(highest), limit, title: "\(limit.title): \(whole)% used",
                     body: resetText.map { "Resets \($0)" } ?? "")
            }

            if settings.limitReset, let previous, let lowest = settings.thresholds.first,
               let before = previous.percent(for: limit), before >= Double(lowest), before > percent,
               let oldReset = previous.resetsAt(for: limit), HistoryPolicy.windowChanged(oldReset, resetsAt) {
                let resetID = key(limit, "reset", windowKey(oldReset))
                if ledger[resetID] == nil {
                    send(resetID, .reset, limit, title: "\(limit.title) has reset", body: "Now at \(whole)%.")
                }
            }
        }
        return AlertCheck(alerts: alerts, sent: ledger)
    }

    private static func key(_ limit: LimitKind, _ reason: String, _ window: String) -> String {
        "\(limit.rawValue)|\(reason)|\(window)"
    }

    /// The reset time to the nearest minute, which holds steady while the service's fractions of a second wobble.
    private static func windowKey(_ resetsAt: Date?) -> String {
        resetsAt.map { String(Int(($0.timeIntervalSince1970 / 60).rounded())) } ?? "none"
    }
}
