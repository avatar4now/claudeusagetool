import Foundation

/// Whether an account is using more or less of its weekly limit than usual, in plain words, for the top of the dashboard.
struct UsageTrend: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case up
        case down
        case steady
    }

    /// This week against a usual week, or the usual week alone while this week can't be projected.
    let headline: String
    /// Nil when there's nothing to compare yet.
    let direction: Direction?
    /// The last four weeks against the ones before, once there are enough finished weeks.
    let detail: String?

    /// Gaps of fewer points than this read as "about the same".
    static let steadyBand = 5
    /// How many of the latest finished weeks make "your recent average".
    static let recentWeeks = 4

    /// Compares the all-models weekly limit, using `outcome`, its forecast. Nil when there are no weeks at all,
    /// because the dashboard's empty history already says why.
    static func make(weeks: [PastWeek], outcome: ForecastOutcome) -> UsageTrend? {
        guard !weeks.isEmpty else { return nil }
        let finished = weeks.filter { !$0.isCurrent }.compactMap { $0.used[.weekly]?.percent }
        guard !finished.isEmpty else {
            return UsageTrend(headline: "Trends start once your first full week of readings is done.", direction: nil, detail: nil)
        }
        let recent = Array(finished.suffix(recentWeeks))
        let usual = rounded(average(recent))
        let usualText = recent.count == 1 ? "last week's \(usual)%" : "your recent average of \(usual)%"

        // Where this week is heading. A limit that runs out, or already has, counts as all of it.
        let thisWeek: (phrase: String, percent: Int)?
        switch outcome {
        case .forecast(let forecast) where forecast.runsOutAt != nil || forecast.projectedAtReset >= 100:
            thisWeek = ("is on pace to use all of your weekly limit", 100)
        case .forecast(let forecast):
            let percent = rounded(forecast.projectedAtReset)
            thisWeek = ("is heading for about \(percent)% of your weekly limit", percent)
        case .limitReached:
            thisWeek = ("has already used all of your weekly limit", 100)
        case .noUsageYet, .tooEarly, .unavailable:
            thisWeek = nil
        }

        guard let thisWeek else {
            var headline = "\(recent.count == 1 ? "Last week" : "Your recent weeks") used about \(usual)% of your weekly limit."
            if outcome != .unavailable { headline += " This week is too new to compare yet." }
            return UsageTrend(headline: headline, direction: nil, detail: detail(finished))
        }
        let gap = thisWeek.percent - usual
        let direction: Direction = abs(gap) < steadyBand ? .steady : (gap > 0 ? .up : .down)
        let comparison: String
        switch direction {
        case .up: comparison = "\(gap) points above \(usualText)"
        case .down: comparison = "\(-gap) points below \(usualText)"
        case .steady: comparison = "about the same as \(usualText)"
        }
        return UsageTrend(headline: "This week \(thisWeek.phrase), \(comparison).", direction: direction, detail: detail(finished))
    }

    /// "The last 4 weeks averaged 79%, up from 63% the 4 weeks before." Needs at least two weeks before the last four.
    private static func detail(_ finished: [Double]) -> String? {
        guard finished.count >= recentWeeks + 2 else { return nil }
        let latest = rounded(average(Array(finished.suffix(recentWeeks))))
        let before = Array(finished.dropLast(recentWeeks).suffix(recentWeeks))
        let earlier = rounded(average(before))
        let span = "the \(before.count) weeks before"
        let gap = latest - earlier
        let comparison = abs(gap) < steadyBand ? "about the same as \(span)" : "\(gap > 0 ? "up" : "down") from \(earlier)% \(span)"
        return "The last \(recentWeeks) weeks averaged \(latest)%, \(comparison)."
    }

    private static func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private static func rounded(_ value: Double) -> Int { Int(value.rounded()) }
}
