import XCTest
@testable import UsageCore

/// Warnings that never rest on color alone, and glance lines that agree with the forecast.
final class GlanceWarningTests: XCTestCase {
    /// Monday 2026-09-14 20:00:00 UTC.
    let now = Date(timeIntervalSince1970: 1_789_416_000)
    let reset = Date(timeIntervalSince1970: 1_789_416_000 + 3 * 86_400)
    let locale = Locale(identifier: "en_US")
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func display(_ percent: Double, credits: UsageCredits? = nil, appearance: Appearance = .standard) -> LimitDisplay {
        LimitDisplay.make(.weekly, snapshot: UsageSnapshot(weeklyPercent: percent, weeklyResetsAt: reset, credits: credits),
                          now: now, isStale: false, appearance: appearance, calendar: calendar, locale: locale)
    }

    func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }

    func testAWarningHasWordsAsWellAsAColor() {
        XCTAssertNil(display(89).warningText)
        XCTAssertFalse(display(89).isPastWarning)
        XCTAssertEqual(display(90).warningText, "Near the limit")
        XCTAssertTrue(display(90).isPastWarning)
        XCTAssertEqual(display(100).warningText, "Limit reached")
        XCTAssertEqual(display(100, credits: UsageCredits(isEnabled: true)).warningText, "Using credits")
        var early = Appearance.standard
        early.redAt = 75
        XCTAssertEqual(display(76, appearance: early).warningText, "Near the limit", "it follows the chosen red level")
    }

    func testVoiceOverHearsTheWarning() {
        XCTAssertEqual(display(93).accessibilityValue, "93 percent used, near the limit")
        var left = Appearance.standard
        left.numbers = .left
        XCTAssertEqual(display(40, appearance: left).accessibilityValue, "60 percent left")
        XCTAssertEqual(LimitDisplay.make(.fiveHour, snapshot: UsageSnapshot(weeklyPercent: 1), now: now, isStale: false)
                        .accessibilityValue, "not reported")
    }

    func testTheGlanceLineDefersToTheForecastWhenItWarns() {
        let forecast = LimitForecast(kind: .weekly, percent: 80, resetsAt: reset, basis: .lastDay, pointsPerHour: 1,
                                     projectedAtReset: 152, runsOutAt: now.addingTimeInterval(20 * 3600), pointsLeft: 20,
                                     dailyBudget: 20 / 3, recentPointsPerDay: 24)
        let shown = display(80)
        XCTAssertEqual(plain(GlanceNote.detail(shown, forecast: .forecast(forecast), credits: nil, now: now,
                                               calendar: calendar, locale: locale)),
                       "\(shown.resetText!) · Runs out around Tue 4:00 PM")
        XCTAssertEqual(plain(GlanceNote.detail(shown, forecast: .forecast(forecast), credits: UsageCredits(isEnabled: true),
                                               now: now, calendar: calendar, locale: locale)),
                       "\(shown.resetText!) · Credits start around Tue 4:00 PM")
        let pace = [shown.resetText, shown.pace?.status.label].compactMap { $0 }.joined(separator: " · ")
        XCTAssertEqual(GlanceNote.detail(shown, forecast: nil, credits: nil, now: now, calendar: calendar, locale: locale), pace)
        XCTAssertEqual(GlanceNote.detail(shown, forecast: .unavailable, credits: nil, now: now, calendar: calendar, locale: locale),
                       pace)
    }

    func testTheBatteryIconAndItsNumberAgree() {
        var appearance = Appearance.standard
        appearance.menuBarIcon = .battery
        XCTAssertEqual(appearance.forMenuBar.numbers, .left, "an emptying battery shows what's left")
        XCTAssertEqual(Appearance.standard.forMenuBar, .standard)
    }
}

final class LimitPickTests: XCTestCase {
    private let five = LimitKind.fiveHour, week = LimitKind.weekly
    private let fable = LimitKind.model(key: "fable", name: "Fable"), opus = LimitKind.model(key: "opus", name: "Opus")

    func testEverythingFitsWhenThereIsRoom() {
        let pick = LimitKind.pick([five, week], count: 3, keeping: week)
        XCTAssertEqual(pick.shown, [five, week])
        XCTAssertEqual(pick.hidden, 0)
    }

    func testTheFirstOnesShowInTheirUsualOrder() {
        let pick = LimitKind.pick([five, week, fable, opus], count: 3, keeping: week)
        XCTAssertEqual(pick.shown, [five, week, fable])
        XCTAssertEqual(pick.hidden, 1)
    }

    func testTheHeadlineLimitAlwaysGetsASpot() {
        let pick = LimitKind.pick([five, week, fable, opus], count: 3, keeping: opus)
        XCTAssertEqual(pick.shown, [five, week, opus])
        XCTAssertEqual(pick.hidden, 1)
    }

    func testNoRoomShowsNothing() {
        let pick = LimitKind.pick([five, week], count: 0, keeping: week)
        XCTAssertEqual(pick.shown, [])
        XCTAssertEqual(pick.hidden, 2)
    }
}
