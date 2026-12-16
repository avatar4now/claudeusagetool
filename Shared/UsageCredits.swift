import Foundation

// MARK: - Money

/// An amount as Claude sends it: whole minor units (cents for US dollars) and how many decimal places they stand for.
struct Money: Codable, Equatable, Sendable {
    var minorUnits: Int
    var exponent: Int
    /// The ISO currency code, such as "USD". Nil when Claude leaves it out.
    var currency: String?

    var amount: Decimal { Decimal(minorUnits) / pow(Decimal(10), exponent) }

    /// "$12.34", in the amount's own currency.
    func formatted(locale: Locale = .current) -> String {
        amount.formatted(.currency(code: currency ?? "USD").locale(locale))
    }

    /// Reads `{"amount_minor":1234,"currency":"USD","exponent":2}`. Text, fractions, and absurd amounts are unknown.
    init?(json: Any?, currency fallbackCurrency: String? = nil) {
        guard let object = json as? [String: Any],
              let minor = Self.wholeNumber(object["amount_minor"]), abs(minor) <= Self.largestMinorUnits else { return nil }
        let exponent = Self.wholeNumber(object["exponent"]) ?? 2
        guard (0...6).contains(exponent) else { return nil }
        self.init(minorUnits: minor, exponent: exponent,
                  currency: (object["currency"] as? String)?.trimmedNonEmpty ?? fallbackCurrency)
    }

    init(minorUnits: Int, exponent: Int, currency: String?) {
        self.minorUnits = minorUnits
        self.exponent = exponent
        self.currency = currency
    }

    /// A trillion minor units: far past any real bill, small enough to rule out garbage.
    static let largestMinorUnits = 1_000_000_000_000

    /// A JSON number with no fraction. Booleans and text don't count.
    static func wholeNumber(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, abs(double) <= Double(largestMinorUnits) else { return nil }
        return Int(double)
    }
}

// MARK: - Usage credits

/// Usage credits (once called extra usage): money Claude spends to keep you going after a plan limit runs out.
struct UsageCredits: Codable, Equatable, Sendable {
    /// Whether credits pay once a plan limit runs out.
    var isEnabled: Bool
    /// Why credits can't pay right now, in Claude's words, such as "out_of_credits" or "spend_limit_reached".
    var disabledReason: String?
    /// Spent this billing period.
    var used: Money?
    /// The monthly spending cap, if one is set.
    var cap: Money?
    /// What's left to spend, if Claude reports a balance.
    var balance: Money?
    /// How much of the cap is spent, from 0 to 100. Nil without a cap.
    var capPercent: Double?

    init(isEnabled: Bool, disabledReason: String? = nil, used: Money? = nil, cap: Money? = nil, balance: Money? = nil,
         capPercent: Double? = nil) {
        self.isEnabled = isEnabled
        self.disabledReason = disabledReason
        self.used = used
        self.cap = cap
        self.balance = balance
        self.capPercent = capPercent
    }

    /// Credits ran out or hit the cap, as opposed to being turned off or never set up.
    var isBlocked: Bool {
        ["out_of_credits", "spend_limit_reached"].contains(disabledReason ?? "")
    }

    var hasSpent: Bool { (used?.minorUnits ?? 0) > 0 }

    // MARK: Text

    /// The big number in the panel: what's been spent, or "Off".
    func amountText(locale: Locale = .current) -> String {
        if let used, isEnabled || hasSpent { return used.formatted(locale: locale) }
        return isEnabled ? "On" : "Off"
    }

    /// The line under it, such as "Spent this billing period · $50.00 cap · $37.66 left".
    func detailText(locale: Locale = .current) -> String {
        guard !isEnabled else {
            var parts = [used == nil ? "Pays once a plan limit runs out" : "Spent this billing period"]
            if let cap { parts.append("\(cap.formatted(locale: locale)) cap") }
            if let balance { parts.append("\(balance.formatted(locale: locale)) left") }
            return parts.joined(separator: " · ")
        }
        let state: String
        switch disabledReason {
        case "out_of_credits": state = "Out of credits"
        case "spend_limit_reached": state = "Spending cap reached"
        default: state = "Off"
        }
        return hasSpent ? "\(state) · spent this billing period" : "\(state), so usage stops at your plan's limits"
    }

    /// The cap bar's color: none (neutral ink) until spending reaches the chosen warning levels, so money never
    /// reads as another limit's status.
    func capTint(appearance: Appearance) -> RGB? {
        guard let capPercent else { return nil }
        if capPercent >= Double(appearance.redAt) { return appearance.palette.alert }
        if capPercent >= Double(appearance.yellowAt) { return appearance.palette.caution }
        return nil
    }

    // MARK: Reading the reply

    /// Reads the `spend` object, filling any gaps from the older `extra_usage` one. Nil for an account that has never
    /// had credits, so the app doesn't show an empty row to everyone.
    static func parse(spend: Any?, extraUsage: Any?) -> UsageCredits? {
        let spendCredits = (spend as? [String: Any]).map { fromSpend($0) }
        let extra = extraUsage as? [String: Any]
        let extraCredits = extra.map { fromExtraUsage($0) }
        guard var credits = spendCredits ?? extraCredits else { return nil }
        if spendCredits != nil, let older = extraCredits {
            credits.disabledReason = credits.disabledReason ?? older.disabledReason
            credits.used = credits.used ?? older.used
            credits.cap = credits.cap ?? older.cap
            credits.balance = credits.balance ?? older.balance
            credits.capPercent = credits.capPercent ?? older.capPercent
        }
        if credits.cap == nil { credits.capPercent = nil }
        let everEnabled = extra?["credits_ever_enabled"] as? Bool ?? false
        let worthShowing = credits.isEnabled || credits.hasSpent || credits.isBlocked || everEnabled
            || credits.cap != nil || (credits.balance?.minorUnits ?? 0) > 0
        return worthShowing ? credits : nil
    }

    /// `{"enabled":true,"disabled_reason":null,"used":{…},"cap":{…},"balance":{…},"percent":24.68}`.
    private static func fromSpend(_ spend: [String: Any]) -> UsageCredits {
        let used = Money(json: spend["used"]) ?? Money(json: (spend["spent"] as? [String: Any])?["money"])
        return UsageCredits(isEnabled: spend["enabled"] as? Bool ?? false,
                            disabledReason: (spend["disabled_reason"] as? String)?.trimmedNonEmpty,
                            used: used,
                            cap: Money(json: spend["cap"]) ?? Money(json: spend["limit"]),
                            balance: Money(json: spend["balance"]),
                            capPercent: percent(spend["percent"]))
    }

    /// `{"is_enabled":true,"used_credits":2500,"monthly_limit":10000,"currency":"USD","decimal_places":2}`, in minor units.
    private static func fromExtraUsage(_ extra: [String: Any]) -> UsageCredits {
        let currency = (extra["currency"] as? String)?.trimmedNonEmpty
        let exponent = Money.wholeNumber(extra["decimal_places"]).flatMap { (0...6).contains($0) ? $0 : nil } ?? 2
        func money(_ key: String) -> Money? {
            guard let minor = Money.wholeNumber(extra[key]) else { return nil }
            return Money(minorUnits: minor, exponent: exponent, currency: currency)
        }
        var reason = (extra["disabled_reason"] as? String)?.trimmedNonEmpty
        if reason == nil, extra["spend_limit_reached"] as? Bool == true { reason = "spend_limit_reached" }
        return UsageCredits(isEnabled: extra["is_enabled"] as? Bool ?? false, disabledReason: reason,
                            used: money("used_credits"), cap: money("monthly_limit"),
                            capPercent: percent(extra["utilization"]))
    }

    /// A share from 0 to 100; anything else is unknown.
    private static func percent(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite && (0...100).contains(double) ? double : nil
    }
}
