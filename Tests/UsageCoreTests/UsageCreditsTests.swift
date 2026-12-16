import XCTest
@testable import UsageCore

/// Usage credits: what Claude charges once a plan limit runs out.
final class UsageCreditsTests: XCTestCase {
    /// Monday 2026-09-14 20:00:00 UTC.
    let now = Date(timeIntervalSince1970: 1_789_416_000)
    let locale = Locale(identifier: "en_US")
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func parse(_ fields: String) throws -> UsageSnapshot {
        try UsageParser.parse(Data(#"{"seven_day":{"utilization":20}"# .appending(fields.isEmpty ? "}" : ",\(fields)}").utf8), now: now)
    }

    /// The real reply on 2026-12-16 for an account whose credits ran out.
    let creditsOff = """
    "spend":{"auto_reload":null,"balance":null,"can_purchase_credits":true,"can_toggle":true,"cap":null,
     "disabled_reason":"out_of_credits","disclaimer":"Usage credits cover you when you hit your plan limits.",
     "enabled":false,"limit":null,"newest_in_app_pack":null,"percent":0,"severity":"normal",
     "spent":{"credits":{"amount_minor":0,"exponent":2},"money":null},
     "used":{"amount_minor":0,"currency":"USD","exponent":2}},
    "extra_usage":{"credits_can_pay":"no","credits_ever_enabled":true,"currency":"USD","daily":null,"decimal_places":2,
     "disabled_reason":"out_of_credits","is_enabled":false,"monthly_limit":null,"spend_limit_reached":false,
     "used_credits":0,"user_disabled":false,"utilization":null,"weekly":null}
    """

    let creditsOn = """
    "spend":{"enabled":true,"percent":24.68,"severity":"normal",
     "used":{"amount_minor":1234,"currency":"USD","exponent":2},
     "cap":{"amount_minor":5000,"currency":"USD","exponent":2},
     "balance":{"amount_minor":3766,"currency":"USD","exponent":2}}
    """

    // MARK: Reading the reply

    func testReadsTheRealReplyForCreditsThatRanOut() throws {
        let credits = try XCTUnwrap(try parse(creditsOff).credits)
        XCTAssertFalse(credits.isEnabled)
        XCTAssertEqual(credits.disabledReason, "out_of_credits")
        XCTAssertEqual(credits.used, Money(minorUnits: 0, exponent: 2, currency: "USD"))
        XCTAssertNil(credits.balance)
        XCTAssertNil(credits.cap)
        XCTAssertNil(credits.capPercent)
    }

    func testReadsCreditsInUseWithACapAndABalance() throws {
        let credits = try XCTUnwrap(try parse(creditsOn).credits)
        XCTAssertTrue(credits.isEnabled)
        XCTAssertNil(credits.disabledReason)
        XCTAssertEqual(credits.used?.amount, Decimal(string: "12.34"))
        XCTAssertEqual(credits.cap?.amount, 50)
        XCTAssertEqual(credits.balance?.amount, Decimal(string: "37.66"))
        XCTAssertEqual(credits.capPercent, 24.68)
    }

    func testFallsBackToTheOlderExtraUsageFieldsInMinorUnits() throws {
        let credits = try XCTUnwrap(try parse("""
        "extra_usage":{"is_enabled":true,"used_credits":2500,"monthly_limit":10000,"utilization":25,
         "currency":"EUR","decimal_places":2}
        """).credits)
        XCTAssertTrue(credits.isEnabled)
        XCTAssertEqual(credits.used, Money(minorUnits: 2500, exponent: 2, currency: "EUR"))
        XCTAssertEqual(credits.cap?.amount, 100)
        XCTAssertEqual(credits.capPercent, 25)
    }

    func testSaysNothingForAnAccountThatNeverUsedCreditsOrHasNone() throws {
        XCTAssertNil(try parse("").credits)
        XCTAssertNil(try parse(#""spend":null,"extra_usage":null"#).credits)
        XCTAssertNil(try parse("""
        "spend":{"enabled":false,"used":{"amount_minor":0,"currency":"USD","exponent":2}},
        "extra_usage":{"credits_ever_enabled":false,"is_enabled":false,"used_credits":0}
        """).credits)
    }

    func testIgnoresAmountsItCantTrust() throws {
        let credits = try XCTUnwrap(try parse("""
        "spend":{"enabled":true,"used":{"amount_minor":"12","currency":"USD","exponent":2},
         "cap":{"amount_minor":1e300,"exponent":2},"percent":250}
        """).credits)
        XCTAssertNil(credits.used, "text isn't a number")
        XCTAssertNil(credits.cap, "an absurd amount is unknown")
        XCTAssertNil(credits.capPercent)
    }

    func testCreditsSurviveTheTripToTheWidget() throws {
        let snapshot = try parse(creditsOn)
        XCTAssertEqual(try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }

    // MARK: Text

    func testMoneyIsWrittenInItsOwnCurrency() {
        XCTAssertEqual(Money(minorUnits: 1234, exponent: 2, currency: "USD").formatted(locale: locale), "$12.34")
        XCTAssertEqual(Money(minorUnits: 0, exponent: 2, currency: "USD").formatted(locale: locale), "$0.00")
        XCTAssertEqual(Money(minorUnits: 5000, exponent: 2, currency: "EUR").formatted(locale: locale), "€50.00")
        XCTAssertEqual(Money(minorUnits: 233_79, exponent: 2, currency: "USD").formatted(locale: locale), "$233.79")
    }

    func testThePanelSaysWhetherCreditsArePayingAndHowMuch() throws {
        let on = try XCTUnwrap(try parse(creditsOn).credits)
        XCTAssertEqual(on.amountText(locale: locale), "$12.34")
        XCTAssertEqual(on.detailText(locale: locale), "Spent this billing period · $50.00 cap · $37.66 left")
        let off = try XCTUnwrap(try parse(creditsOff).credits)
        XCTAssertEqual(off.amountText(locale: locale), "Off")
        XCTAssertEqual(off.detailText(locale: locale), "Out of credits, so usage stops at your plan's limits")
        var stopped = off
        stopped.used = Money(minorUnits: 23379, exponent: 2, currency: "USD")
        stopped.disabledReason = "spend_limit_reached"
        XCTAssertEqual(stopped.amountText(locale: locale), "$233.79")
        XCTAssertEqual(stopped.detailText(locale: locale), "Spending cap reached · spent this billing period")
        var turnedOff = off
        turnedOff.disabledReason = nil
        XCTAssertEqual(turnedOff.detailText(locale: locale), "Off, so usage stops at your plan's limits")
    }

    // MARK: Using credits instead of hitting the limit

    func testAFullLimitSaysCreditsArePayingWhenTheyAreOn() throws {
        var snapshot = try parse(creditsOn)
        snapshot.weeklyPercent = 100
        snapshot.weeklyResetsAt = now.addingTimeInterval(86_400)
        let display = LimitDisplay.make(.weekly, snapshot: snapshot, now: now, isStale: false)
        XCTAssertTrue(display.usingCredits)
        let off = LimitDisplay.make(.weekly, snapshot: { var copy = snapshot; copy.credits?.isEnabled = false; return copy }(),
                                    now: now, isStale: false)
        XCTAssertFalse(off.usingCredits)
        let row = ForecastRow.make(.limitReached(resetsAt: now.addingTimeInterval(86_400)), kind: .weekly, now: now,
                                   credits: snapshot.credits, calendar: calendar, locale: locale)
        XCTAssertEqual(row.status, .usingCredits)
        XCTAssertEqual(row.status.title, "Using credits")
        XCTAssertEqual(row.headline, "Usage credits are paying until this limit resets")
    }

    func testTheForecastSaysWhenCreditsWouldStart() throws {
        let credits = try XCTUnwrap(try parse(creditsOn).credits)
        let reset = now.addingTimeInterval(3 * 86_400)
        let forecast = LimitForecast(kind: .weekly, percent: 80, resetsAt: reset, basis: .lastDay, pointsPerHour: 1,
                                     projectedAtReset: 152, runsOutAt: now.addingTimeInterval(20 * 3600), pointsLeft: 20,
                                     dailyBudget: 20 / 3, recentPointsPerDay: 24)
        let row = ForecastRow.make(.forecast(forecast), kind: .weekly, now: now, credits: credits, calendar: calendar, locale: locale)
        XCTAssertEqual(row.status, .creditsAhead)
        XCTAssertEqual(row.status.title, "Credits will start")
        XCTAssertEqual(row.headline.replacingOccurrences(of: "\u{202F}", with: " "),
                       "Usage credits start around Tue 4:00 PM, 2d 4h before it resets")
        let without = ForecastRow.make(.forecast(forecast), kind: .weekly, now: now, credits: nil, calendar: calendar, locale: locale)
        XCTAssertEqual(without.status, .runsOut)
    }
}

final class CreditsCapTintTests: XCTestCase {
    private func credits(spent: Int, cap: Int) -> UsageCredits {
        var credits = UsageCredits(isEnabled: true)
        credits.used = Money(minorUnits: spent, exponent: 2, currency: "USD")
        credits.cap = Money(minorUnits: cap, exponent: 2, currency: "USD")
        credits.capPercent = Double(spent) / Double(cap) * 100
        return credits
    }

    /// Money isn't a limit: its bar stays neutral until spending passes the warning levels.
    func testTheCapBarIsNeutralUntilTheWarningLevels() {
        let appearance = Appearance.standard
        let palette = appearance.palette
        XCTAssertNil(credits(spent: 1_000, cap: 5_000).capTint(appearance: appearance))
        XCTAssertEqual(credits(spent: 3_000, cap: 5_000).capTint(appearance: appearance), palette.caution)
        XCTAssertEqual(credits(spent: 4_600, cap: 5_000).capTint(appearance: appearance), palette.alert)
        XCTAssertNil(UsageCredits(isEnabled: true).capTint(appearance: appearance), "no cap, no bar")
    }
}
