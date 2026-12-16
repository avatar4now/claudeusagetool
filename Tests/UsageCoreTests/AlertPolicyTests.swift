import XCTest
@testable import UsageCore

/// Notifications before a limit runs out, when credits start, and (if asked) when a busy limit resets.
final class AlertPolicyTests: XCTestCase {
    /// Monday 2026-09-14 20:00:00 UTC.
    let now = Date(timeIntervalSince1970: 1_789_416_000)
    /// Thursday 2026-09-17 12:00:00 UTC.
    let reset = Date(timeIntervalSince1970: 1_789_646_400)
    let locale = Locale(identifier: "en_US")
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func check(_ snapshot: UsageSnapshot, previous: UsageSnapshot? = nil, settings: AlertSettings = AlertSettings(),
               sent: [String: Date] = [:], account: String? = nil, at time: Date? = nil) -> AlertCheck {
        AlertPolicy.check(snapshot, previous: previous, settings: settings, sent: sent, accountName: account,
                          now: time ?? now, calendar: calendar, locale: locale)
    }

    func weekly(_ percent: Double, resets: Date? = nil, credits: UsageCredits? = nil) -> UsageSnapshot {
        UsageSnapshot(weeklyPercent: percent, weeklyResetsAt: resets ?? reset, credits: credits)
    }

    func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    // MARK: Thresholds

    func testAlertsOnceWhenALimitPassesAThreshold() {
        XCTAssertTrue(check(weekly(79.9)).alerts.isEmpty)
        let first = check(weekly(81))
        XCTAssertEqual(first.alerts.map(\.reason), [.threshold(80)])
        XCTAssertEqual(first.alerts.first?.title, "Weekly · all models: 81% used")
        XCTAssertEqual(first.alerts.first.map { plain($0.body) }, "Resets Thu 12:00 PM")
        XCTAssertNil(first.alerts.first?.subtitle)
        XCTAssertTrue(check(weekly(84), sent: first.sent).alerts.isEmpty, "the same window doesn't alert twice")
        XCTAssertEqual(check(weekly(96), sent: first.sent).alerts.map(\.reason), [.threshold(95)])
    }

    func testAJumpPastBothThresholdsSendsOnlyTheHigherOne() {
        let jump = check(weekly(97))
        XCTAssertEqual(jump.alerts.map(\.reason), [.threshold(95)])
        XCTAssertTrue(check(weekly(98), sent: jump.sent).alerts.isEmpty, "80 doesn't follow late")
    }

    func testANewWindowAlertsAgain() {
        let first = check(weekly(85))
        let nextWeek = reset.addingTimeInterval(7 * 86_400)
        XCTAssertEqual(check(weekly(82, resets: nextWeek), sent: first.sent).alerts.map(\.reason), [.threshold(80)])
        XCTAssertTrue(check(weekly(85, resets: reset.addingTimeInterval(0.4)), sent: first.sent).alerts.isEmpty,
                      "a reset time that wobbles by a fraction of a second is the same window")
    }

    func testEveryLimitIsWatched() {
        let snapshot = UsageSnapshot(fiveHourPercent: 90, fiveHourResetsAt: now.addingTimeInterval(3600), weeklyPercent: 10,
                                     weeklyResetsAt: reset,
                                     modelLimits: [ModelLimit(key: "opus", name: "Opus", percent: 96, resetsAt: reset)])
        let result = check(snapshot)
        XCTAssertEqual(result.alerts.map(\.limit), [.fiveHour, .model(key: "opus", name: "Opus")])
        XCTAssertEqual(result.alerts.map(\.title), ["5-hour session: 90% used", "Weekly · Opus: 96% used"])
        XCTAssertEqual(result.alerts.first.map { plain($0.body) }, "Resets at 9:00 PM")
    }

    func testStaleOrMissingNumbersNeverAlert() {
        XCTAssertTrue(check(weekly(90, resets: now.addingTimeInterval(-60))).alerts.isEmpty, "the reset has already passed")
        XCTAssertTrue(check(UsageSnapshot(weeklyResetsAt: reset)).alerts.isEmpty)
    }

    func testTurnedOffSendsNothing() {
        var settings = AlertSettings()
        settings.isEnabled = false
        let result = check(weekly(99), settings: settings)
        XCTAssertTrue(result.alerts.isEmpty)
        XCTAssertTrue(result.sent.isEmpty, "turning alerts back on later still warns about this window")
    }

    func testTheAccountNameShowsWhenThereIsMoreThanOneAccount() {
        XCTAssertEqual(check(weekly(81), account: "Work").alerts.first?.subtitle, "Work")
    }

    // MARK: Credits

    func testSaysWhenCreditsStartPayingInsteadOfWarningAboutTheLimit() {
        let credits = UsageCredits(isEnabled: true)
        let result = check(weekly(100, credits: credits))
        XCTAssertEqual(result.alerts.map(\.reason), [.creditsStarted])
        XCTAssertEqual(result.alerts.first?.title, "Usage credits are paying")
        XCTAssertEqual(result.alerts.first.map { plain($0.body) },
                       "Weekly · all models is used up. Credits cover you until it resets Thu 12:00 PM.")
        XCTAssertTrue(check(weekly(100, credits: credits), sent: result.sent).alerts.isEmpty)
        var settings = AlertSettings()
        settings.creditsStarted = false
        XCTAssertTrue(check(weekly(100, credits: credits), settings: settings, sent: result.sent).alerts.isEmpty)
    }

    func testAFullLimitWithoutCreditsIsAPlainWarning() {
        let result = check(weekly(100, credits: UsageCredits(isEnabled: false, disabledReason: "out_of_credits")))
        XCTAssertEqual(result.alerts.map(\.reason), [.threshold(95)])
        XCTAssertEqual(result.alerts.first?.title, "Weekly · all models: 100% used")
    }

    // MARK: Resets

    func testCanSayWhenABusyLimitResets() {
        var settings = AlertSettings()
        settings.limitReset = true
        let before = weekly(88)
        let after = weekly(0, resets: reset.addingTimeInterval(7 * 86_400))
        let result = check(after, previous: before, settings: settings, at: reset.addingTimeInterval(120))
        XCTAssertEqual(result.alerts.map(\.reason), [.reset])
        XCTAssertEqual(result.alerts.first?.title, "Weekly · all models has reset")
        XCTAssertEqual(result.alerts.first?.body, "Now at 0%.")
        XCTAssertTrue(check(after, previous: before, settings: settings, sent: result.sent,
                            at: reset.addingTimeInterval(180)).alerts.isEmpty)
        XCTAssertTrue(check(after, previous: before, at: reset.addingTimeInterval(120)).alerts.isEmpty, "off unless chosen")
        XCTAssertTrue(check(after, previous: weekly(30), settings: settings, at: reset.addingTimeInterval(120)).alerts.isEmpty,
                      "a quiet limit resetting isn't news")
    }

    // MARK: Bookkeeping

    func testForgetsAlertsOlderThanAnyWindow() {
        let old = ["weekly|80|1": now.addingTimeInterval(-9 * 86_400), "weekly|95|1": now.addingTimeInterval(-86_400)]
        XCTAssertEqual(Set(check(weekly(10), sent: old).sent.keys), ["weekly|95|1"])
    }

    func testSettingsReadBackAndRejectNonsense() throws {
        XCTAssertEqual(AlertSettings().thresholds, [80, 95])
        XCTAssertTrue(AlertSettings().isEnabled)
        XCTAssertTrue(AlertSettings().creditsStarted)
        XCTAssertFalse(AlertSettings().limitReset)
        let decoded = try JSONDecoder().decode(AlertSettings.self,
                                               from: Data(#"{"thresholds":[95,0,50,50,140],"limitReset":true}"#.utf8))
        XCTAssertEqual(decoded.thresholds, [50, 95], "sorted, without repeats or impossible values")
        XCTAssertTrue(decoded.limitReset)
        XCTAssertTrue(decoded.isEnabled, "a missing field keeps its default")
        XCTAssertEqual(try JSONDecoder().decode(AlertSettings.self, from: Data(#"{"thresholds":"x"}"#.utf8)).thresholds, [80, 95])
    }
}
