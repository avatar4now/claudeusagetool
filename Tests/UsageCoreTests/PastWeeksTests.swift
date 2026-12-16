import XCTest
@testable import UsageCore

final class PastWeeksTests: XCTestCase {
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    let week: TimeInterval = 7 * 86_400

    /// A local time in New York in September 2026 (11 is a Friday).
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
    }

    func firstOf(month: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: 1))!
    }

    func reading(_ date: Date, weekly: Double?, _ reset: Date?, fable: Double? = nil, fableReset: Date? = nil) -> UsageSample {
        UsageSample(at: date, fiveHour: nil, fiveHourReset: nil, weekly: weekly, weeklyReset: reset,
                    fable: fable, fableReset: fableReset)
    }

    func used(_ percent: Double, lowerBound: Bool = false) -> PastWeekUsage {
        PastWeekUsage(percent: percent, isLowerBound: lowerBound)
    }

    // MARK: Finding the weeks

    func testEachWeekKeepsItsHighestReadingAndTheCurrentWeekIsSoFar() {
        let first = at(11, 12), second = at(18, 12), third = at(25, 12)
        let samples = [
            reading(at(5, 9), weekly: 10, first),
            reading(at(9, 9), weekly: 40, first),
            reading(at(11, 11), weekly: 60, first),
            reading(at(12, 9), weekly: 5, second),
            reading(at(16, 20), weekly: 30, second),
            reading(at(19, 10), weekly: 12, third),
            reading(at(21, 8), weekly: 20, third),
        ]
        let weeks = UsageHistoryAnalysis.pastWeeks(samples, kinds: [.weekly], now: at(21, 9))

        XCTAssertEqual(weeks.map(\.end), [first, second, third])
        XCTAssertEqual(weeks.map(\.start), [first, second, third].map { $0.addingTimeInterval(-week) })
        XCTAssertEqual(weeks.map { $0.used[.weekly]?.percent }, [60, 30, 20])
        XCTAssertEqual(weeks.map(\.isCurrent), [false, false, true])
        XCTAssertEqual(weeks.map { $0.used[.weekly]?.isLowerBound }, [false, true, false],
                       "the second week's last reading came almost two days before it reset, so it may have ended higher")
    }

    func testResetTimesThatWobbleAreTheSameWeek() {
        let reset = at(11, 12)
        let samples = [reading(at(9, 9), weekly: 40, reset), reading(at(10, 9), weekly: 55, reset.addingTimeInterval(90))]
        let weeks = UsageHistoryAnalysis.pastWeeks(samples, kinds: [.weekly], now: at(10, 10))

        XCTAssertEqual(weeks.count, 1)
        XCTAssertEqual(weeks.first?.used[.weekly]?.percent, 55)
        XCTAssertEqual(weeks.first?.isCurrent, true)
    }

    func testModelLimitsCountTowardTheWeekTheirOwnResetFallsIn() {
        let first = at(11, 12), second = at(18, 12)
        let later = 2 * 3600.0
        let samples = [
            reading(at(9, 9), weekly: 40, first, fable: 70, fableReset: first.addingTimeInterval(later)),
            reading(at(11, 10), weekly: 50, first, fable: 90, fableReset: first.addingTimeInterval(later)),
            reading(at(15, 9), weekly: 20, second, fable: 35, fableReset: second.addingTimeInterval(later)),
        ]
        let weeks = UsageHistoryAnalysis.pastWeeks(samples, kinds: [.weekly, .fableWeekly], now: at(15, 10))

        XCTAssertEqual(weeks.map(\.end), [first, second], "the weeks follow the all-models limit's resets")
        XCTAssertEqual(weeks.map { $0.used[.fableWeekly]?.percent }, [90, 35])
        XCTAssertEqual(weeks.first?.used[.fableWeekly]?.isLowerBound, false,
                       "Fable's last reading came four hours before its own reset")
    }

    func testWeeksWithoutReadingsStillTakeTheirPlace() {
        let first = at(11, 12)
        let last = first.addingTimeInterval(3 * week)
        let samples = [reading(at(10, 9), weekly: 40, first), reading(last.addingTimeInterval(-86_400), weekly: 25, last)]
        let weeks = UsageHistoryAnalysis.pastWeeks(samples, kinds: [.weekly], now: last.addingTimeInterval(-3600))

        XCTAssertEqual(weeks.map(\.end), [first, first.addingTimeInterval(week), first.addingTimeInterval(2 * week), last])
        XCTAssertEqual(weeks.map(\.hasReadings), [true, false, false, true])
    }

    func testReadingsWithoutAResetTimeCantBePlaced() {
        XCTAssertEqual(UsageHistoryAnalysis.pastWeeks([reading(at(9, 9), weekly: 40, nil)], kinds: [.weekly], now: at(9, 10)), [])
        XCTAssertEqual(UsageHistoryAnalysis.pastWeeks([], kinds: [.weekly], now: at(9, 10)), [])
    }

    // MARK: Months

    func testWeeksGoUnderTheMonthMostOfTheirDaysFallIn() {
        // Sep 25 – Oct 2 is mostly September; Sep 29 – Oct 6 is mostly October.
        let mostlySeptember = PastWeek(start: at(25, 12), end: at(25, 12).addingTimeInterval(week), isCurrent: false)
        let mostlyOctober = PastWeek(start: at(29, 12), end: at(29, 12).addingTimeInterval(week), isCurrent: true)
        let earlier = PastWeek(start: at(18, 12), end: at(25, 12), isCurrent: false)
        let months = UsageHistoryAnalysis.months([earlier, mostlySeptember, mostlyOctober], calendar: calendar)

        XCTAssertEqual(months.map(\.month), [firstOf(month: 10), firstOf(month: 9)], "the newest month comes first")
        XCTAssertEqual(months.last?.weeks.map(\.start), [at(18, 12), at(25, 12)], "and its weeks run oldest first")
    }

    func testMonthAveragesCountOnlyFinishedWeeksWithReadings() {
        let weeks = [
            PastWeek(start: at(1, 12), end: at(8, 12), isCurrent: false, used: [.weekly: used(80)]),
            PastWeek(start: at(8, 12), end: at(15, 12), isCurrent: false, used: [.weekly: used(60, lowerBound: true)]),
            PastWeek(start: at(15, 12), end: at(22, 12), isCurrent: false),
            PastWeek(start: at(22, 12), end: at(29, 12), isCurrent: true, used: [.weekly: used(20)]),
        ]
        let month = UsageHistoryAnalysis.months(weeks, calendar: calendar).first

        XCTAssertEqual(month?.weeks.count, 4)
        XCTAssertEqual(month?.average(.weekly), 70, "the week in progress and the week with no readings don't count")
        XCTAssertEqual(month?.finishedWeeks(.weekly), 2)
        XCTAssertNil(month?.average(.fableWeekly))
    }

    // MARK: Labels

    func testRangeTextNamesTheMonthOnceWhenItDoesNotChange() {
        let english = Locale(identifier: "en_US")
        let inside = PastWeek(start: at(4, 12), end: at(11, 12), isCurrent: false)
        let across = PastWeek(start: at(25, 12), end: at(25, 12).addingTimeInterval(week), isCurrent: false)

        XCTAssertEqual(inside.rangeText(calendar: calendar, locale: english), "Sep 4 – 11")
        XCTAssertEqual(across.rangeText(calendar: calendar, locale: english), "Sep 25 – Oct 2")
        XCTAssertEqual(across.startText(calendar: calendar, locale: english), "Sep 25")
    }

    func testUsageTextRoundsDownAndMarksWeeksThatMayHaveEndedHigher() {
        XCTAssertEqual(used(99.6).text, "99%", "rounding up could pass for a week that hit the limit")
        XCTAssertEqual(used(60, lowerBound: true).text, "≥ 60%")
    }
}
