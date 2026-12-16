import XCTest
@testable import UsageCore

final class UsageTrendTests: XCTestCase {
    let week: TimeInterval = 7 * 86_400
    let firstEnd = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// Finished weeks with these all-models percentages, oldest first, then the week in progress if there is one.
    func weeks(_ finished: [Double], current: Double? = nil) -> [PastWeek] {
        var result = finished.enumerated().map { index, percent in
            let end = firstEnd.addingTimeInterval(Double(index) * week)
            return PastWeek(start: end.addingTimeInterval(-week), end: end, isCurrent: false,
                            used: [.weekly: PastWeekUsage(percent: percent, isLowerBound: false)])
        }
        if let current {
            let end = firstEnd.addingTimeInterval(Double(finished.count) * week)
            result.append(PastWeek(start: end.addingTimeInterval(-week), end: end, isCurrent: true,
                                   used: [.weekly: PastWeekUsage(percent: current, isLowerBound: false)]))
        }
        return result
    }

    func heading(_ projected: Double, runsOut: Bool = false) -> ForecastOutcome {
        .forecast(LimitForecast(kind: .weekly, percent: 40, resetsAt: firstEnd.addingTimeInterval(20 * week), basis: .lastDay,
                                pointsPerHour: 1, projectedAtReset: projected,
                                runsOutAt: runsOut ? firstEnd.addingTimeInterval(19 * week) : nil, pointsLeft: 60,
                                dailyBudget: nil, recentPointsPerDay: nil))
    }

    // MARK: This week against a usual week

    func testThisWeekIsComparedWithTheRecentAverage() {
        let trend = UsageTrend.make(weeks: weeks([70, 72, 74, 72], current: 40), outcome: heading(85.4))
        XCTAssertEqual(trend?.headline,
                       "This week is heading for about 85% of your weekly limit, 13 points above your recent average of 72%.")
        XCTAssertEqual(trend?.direction, .up)
    }

    func testOnlyTheLastFourFinishedWeeksMakeTheAverageAndSmallGapsCountAsTheSame() {
        // The 10 is five weeks back, so it doesn't count.
        let trend = UsageTrend.make(weeks: weeks([10, 70, 72, 74, 72]), outcome: heading(70))
        XCTAssertEqual(trend?.headline,
                       "This week is heading for about 70% of your weekly limit, about the same as your recent average of 72%.")
        XCTAssertEqual(trend?.direction, .steady)
    }

    func testBelowTheRecentAverage() {
        let trend = UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: heading(50))
        XCTAssertEqual(trend?.headline,
                       "This week is heading for about 50% of your weekly limit, 22 points below your recent average of 72%.")
        XCTAssertEqual(trend?.direction, .down)
    }

    func testRunningOutAndUsedUpCountAsAllOfIt() {
        XCTAssertEqual(UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: heading(140, runsOut: true))?.headline,
                       "This week is on pace to use all of your weekly limit, 28 points above your recent average of 72%.")
        XCTAssertEqual(UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: .limitReached(resetsAt: nil))?.headline,
                       "This week has already used all of your weekly limit, 28 points above your recent average of 72%.")
    }

    func testOneFinishedWeekIsLastWeek() {
        XCTAssertEqual(UsageTrend.make(weeks: weeks([60]), outcome: heading(85))?.headline,
                       "This week is heading for about 85% of your weekly limit, 25 points above last week's 60%.")
        XCTAssertEqual(UsageTrend.make(weeks: weeks([60]), outcome: .unavailable)?.headline,
                       "Last week used about 60% of your weekly limit.")
    }

    func testWithoutAForecastItGivesTheRecentAverage() {
        let tooEarly = UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: .tooEarly(resetsAt: firstEnd))
        XCTAssertEqual(tooEarly?.headline,
                       "Your recent weeks used about 72% of your weekly limit. This week is too new to compare yet.")
        XCTAssertNil(tooEarly?.direction)
        XCTAssertEqual(UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: .noUsageYet(resetsAt: nil))?.headline,
                       tooEarly?.headline, "a week with no usage yet is too new to say where it's heading")
        XCTAssertEqual(UsageTrend.make(weeks: weeks([70, 72, 74, 72]), outcome: .unavailable)?.headline,
                       "Your recent weeks used about 72% of your weekly limit.")
    }

    func testBeforeTheFirstFullWeekThereIsNothingToCompare() {
        let trend = UsageTrend.make(weeks: weeks([], current: 30), outcome: heading(60))
        XCTAssertEqual(trend?.headline, "Trends start once your first full week of readings is done.")
        XCTAssertNil(trend?.direction)
        XCTAssertNil(trend?.detail)
        XCTAssertNil(UsageTrend.make(weeks: [], outcome: heading(60)), "with no readings at all, the empty history says so")
    }

    // MARK: The last few weeks against the ones before

    func testDetailComparesTheLastFourWeeksWithTheWeeksBefore() {
        XCTAssertEqual(UsageTrend.make(weeks: weeks([60, 62, 64, 66, 80, 78, 80, 78]), outcome: heading(80))?.detail,
                       "The last 4 weeks averaged 79%, up from 63% the 4 weeks before.")
        XCTAssertEqual(UsageTrend.make(weeks: weeks([90, 88, 70, 72, 74, 72]), outcome: heading(80))?.detail,
                       "The last 4 weeks averaged 72%, down from 89% the 2 weeks before.")
        XCTAssertEqual(UsageTrend.make(weeks: weeks([70, 74, 72, 70, 74, 72]), outcome: heading(80))?.detail,
                       "The last 4 weeks averaged 72%, about the same as the 2 weeks before.")
        XCTAssertNil(UsageTrend.make(weeks: weeks([70, 72, 74, 72, 70]), outcome: heading(80))?.detail,
                     "one week before the last four is too few to compare")
    }
}
