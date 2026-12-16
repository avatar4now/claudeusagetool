import XCTest
@testable import UsageCore

/// Every weekly limit the service lists for one model or product, not just Fable.
final class ModelLimitTests: XCTestCase {
    /// Monday 2026-09-14 20:00:00 UTC.
    let now = Date(timeIntervalSince1970: 1_789_416_000)
    /// Friday 2026-09-18 12:00:00 UTC.
    let reset = Date(timeIntervalSince1970: 1_789_732_800)
    let opus = LimitKind.model(key: "opus", name: "Opus")

    /// The shape of a real reply (2026-12-16), with a second model and a product limit added.
    let reply = Data("""
    {"five_hour":{"utilization":12,"resets_at":"2026-09-14T22:00:00Z"},
     "seven_day":{"utilization":75.4,"resets_at":"2026-09-18T12:00:00.779255+00:00"},
     "limits":[
      {"kind":"weekly_all","group":"weekly","percent":76,"percent_precise":75.4,
       "resets_at":"2026-09-18T12:00:00.779255+00:00","scope":null,"severity":"warning","is_active":true},
      {"kind":"weekly_scoped","group":"weekly","percent":56,"percent_precise":55.4,
       "resets_at":"2026-09-18T12:00:00.779409+00:00","scope":{"model":{"display_name":"Fable"},"surface":null},
       "scope_key":"fable","severity":"normal","is_active":false},
      {"kind":"weekly_scoped","group":"weekly","percent":31,"resets_at":"2026-09-17T09:00:00Z",
       "scope":{"model":{"display_name":"Opus"},"surface":null},"scope_key":"opus"},
      {"kind":"weekly_scoped","group":"weekly","percent":4,"resets_at":"2026-09-18T12:00:00Z",
       "scope":{"model":null,"surface":{"display_name":"Claude Design"}},"scope_key":"design"}]}
    """.utf8)

    // MARK: Reading the reply

    func testReadsEveryScopedLimitInTheServersOrder() throws {
        let snapshot = try UsageParser.parse(reply, now: now)
        XCTAssertEqual(snapshot.modelLimits.map(\.key), ["fable", "opus", "design"])
        XCTAssertEqual(snapshot.modelLimits.map(\.name), ["Fable", "Opus", "Claude Design"])
        XCTAssertEqual(snapshot.reportedLimits, [.fiveHour, .weekly, .fableWeekly, opus, .model(key: "design", name: "Claude Design")])
        XCTAssertEqual(snapshot.reportedLimits.map(\.title).last, "Weekly · Claude Design")
    }

    func testPrefersThePreciseScopedPercentage() throws {
        let snapshot = try UsageParser.parse(reply, now: now)
        XCTAssertEqual(snapshot.percent(for: .fableWeekly), 55.4, "percent is rounded; percent_precise is the real value")
        XCTAssertEqual(snapshot.percent(for: opus), 31)
        XCTAssertEqual(snapshot.resetsAt(for: opus), Date(timeIntervalSince1970: 1_789_635_600))
    }

    func testARowWithoutAKeyIsKnownByItsLabelAndARowWithNeitherIsSkipped() throws {
        let snapshot = try UsageParser.parse(Data("""
        {"limits":[{"kind":"weekly_scoped","percent":9,"scope":{"model":{"display_name":"Sonnet 5"}}},
                   {"kind":"weekly_scoped","percent":9,"scope":{}},
                   {"kind":"weekly_scoped","percent":2,"scope":{"model":{"display_name":"Sonnet 5"}}}]}
        """.utf8), now: now)
        XCTAssertEqual(snapshot.modelLimits.map(\.key), ["sonnet_5"], "a row with no key or label is skipped, a repeat is ignored")
        XCTAssertEqual(snapshot.modelLimits.first?.name, "Sonnet 5")
        XCTAssertEqual(snapshot.modelLimits.first?.percent, 9)
    }

    // MARK: Showing them

    func testTitlesAndShortLabelsComeFromTheName() {
        XCTAssertEqual(opus.title, "Weekly · Opus")
        XCTAssertEqual(opus.shortLabel, "O")
        XCTAssertEqual(LimitKind.fableWeekly.shortLabel, "F")
        XCTAssertEqual(opus.modelName, "Opus")
        XCTAssertNil(LimitKind.weekly.modelName)
    }

    func testALimitKeepsItsIdentityWhenItsNameChanges() {
        XCTAssertEqual(LimitKind.model(key: "fable", name: "Fable 5"), .fableWeekly)
        XCTAssertEqual(Set([LimitKind.model(key: "fable", name: "Fable 5"), .fableWeekly]).count, 1)
        XCTAssertNotEqual(opus, .fableWeekly)
    }

    func testTheMenuBarCanFollowAnyModelLimit() {
        let snapshot = UsageSnapshot(weeklyPercent: 40, modelLimits: [ModelLimit(key: "opus", name: "Opus", percent: 93)])
        XCTAssertEqual(Headline.make(for: snapshot, metric: .auto).text, "O 93%")
        let fixed = Headline.make(for: snapshot, metric: .weekly)
        XCTAssertEqual(fixed.hiddenWarningLimits, [opus])
        XCTAssertEqual(fixed.menuBarText, "W 40% \(Headline.warningSign)O")
        XCTAssertEqual(fixed.hiddenWarningSummary, "Weekly · Opus is above 90 percent")
    }

    func testSavedMenuBarChoicesReadBackIncludingTheOldFableSetting() {
        XCTAssertEqual(MenuBarMetric(rawValue: "fableWeekly"), .limit(.fableWeekly))
        XCTAssertEqual(MenuBarMetric(rawValue: "fiveHour"), .fiveHour)
        XCTAssertEqual(MenuBarMetric(rawValue: "weekly"), .weekly)
        XCTAssertEqual(MenuBarMetric(rawValue: "auto"), .auto)
        let choice = MenuBarMetric.limit(opus)
        XCTAssertEqual(choice.rawValue, "model:opus")
        XCTAssertEqual(MenuBarMetric(rawValue: choice.rawValue), choice)
        XCTAssertEqual(MenuBarMetric(rawValue: "model:claude_design")?.title, "Weekly · Claude design",
                       "until a reading names it, a saved limit is named from its key")
        XCTAssertNil(MenuBarMetric(rawValue: "model:"))
        XCTAssertNil(MenuBarMetric(rawValue: "bogus"))
    }

    func testMenuBarChoicesListTheAccountsLimitsAndKeepTheCurrentOne() {
        let snapshot = UsageSnapshot(weeklyPercent: 40, modelLimits: [ModelLimit(key: "opus", name: "Opus", percent: 3)])
        XCTAssertEqual(MenuBarMetric.choices(for: snapshot, keeping: .auto), [.auto, .weekly, .limit(opus)])
        XCTAssertEqual(MenuBarMetric.choices(for: snapshot, keeping: .fiveHour), [.auto, .weekly, .limit(opus), .fiveHour],
                       "a choice the account no longer has stays selectable")
        XCTAssertEqual(MenuBarMetric.choices(for: nil, keeping: .auto), [.auto, .fiveHour, .weekly])
        XCTAssertEqual(MenuBarMetric.choices(for: snapshot, keeping: .auto).last?.title, "Weekly · Opus")
    }

    func testResetsOfEveryModelRedrawTheWidget() {
        let opusReset = now.addingTimeInterval(3600)
        let snapshot = UsageSnapshot(weeklyPercent: 1,
                                     modelLimits: [ModelLimit(key: "opus", name: "Opus", percent: 3, resetsAt: opusReset)])
        XCTAssertEqual(ResetBoundary.entryDates(for: snapshot, now: now, before: now.addingTimeInterval(7200)), [opusReset])
    }

    func testTheConnectionSummaryNamesEveryModel() throws {
        XCTAssertEqual(ConnectionSummary.metricsLine(try UsageParser.parse(reply, now: now)),
                       "5-hour 12% · weekly 75% · Fable 55% · Opus 31% · Claude Design 4%")
    }

    // MARK: Saved readings

    func testSnapshotsSavedByEarlierVersionsKeepTheirFableLimit() throws {
        let old = Data(#"{"weeklyPercent":20,"fableWeeklyPercent":12,"fableWeeklyResetsAt":800000000}"#.utf8)
        let snapshot = try JSONDecoder().decode(UsageSnapshot.self, from: old)
        XCTAssertEqual(snapshot.weeklyPercent, 20)
        XCTAssertEqual(snapshot.modelLimits, [ModelLimit(key: "fable", name: "Fable", percent: 12,
                                                         resetsAt: Date(timeIntervalSinceReferenceDate: 800_000_000))])
    }

    func testSnapshotsRoundTripWithEveryModel() throws {
        let snapshot = UsageSnapshot(fiveHourPercent: 3, weeklyPercent: 20, weeklyResetsAt: reset,
                                     modelLimits: [ModelLimit(key: "fable", name: "Fable", percent: 12, resetsAt: reset),
                                                   ModelLimit(key: "opus", name: "Opus", percent: nil, resetsAt: reset)])
        XCTAssertEqual(try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }

    func testHistoryLinesFromEarlierVersionsKeepTheirFableReading() throws {
        let sample = try decoder.decode(UsageSample.self,
                                        from: Data(#"{"t":1789416000,"w":20,"wr":1789732800,"f":12,"fr":1789732800}"#.utf8))
        XCTAssertEqual(sample.models["fable"], ModelReading(name: "Fable", value: 12, reset: reset))
        XCTAssertEqual(sample.fable, 12)
        XCTAssertEqual(sample.fableReset, reset)
    }

    func testHistoryKeepsEveryModelAndStaysCompact() throws {
        let sample = UsageSample(snapshot: UsageSnapshot(weeklyPercent: 20, weeklyResetsAt: reset, modelLimits: [
            ModelLimit(key: "fable", name: "Fable", percent: 12, resetsAt: reset),
            ModelLimit(key: "opus", name: "Opus", percent: 7, resetsAt: reset)]), at: now)
        XCTAssertEqual(Set(sample.models.keys), ["fable", "opus"])
        XCTAssertEqual(try decoder.decode(UsageSample.self, from: encoder.encode(sample)), sample)
        let plain = UsageSample(at: now, fiveHour: 1, fiveHourReset: nil, weekly: 2, weeklyReset: nil, fable: nil, fableReset: nil)
        XCTAssertFalse(String(decoding: try encoder.encode(plain), as: UTF8.self).contains(#""m""#), "no empty model list on each line")
    }

    func testHistoryRecordsAMeaningfulChangeInAnyModel() {
        let first = sample(at: now, weekly: 20, opus: 10)
        var second = sample(at: now.addingTimeInterval(60), weekly: 20, opus: 10)
        XCTAssertFalse(HistoryPolicy.shouldRecord(second, after: first))
        second.models["opus"]?.value = 15
        XCTAssertTrue(HistoryPolicy.shouldRecord(second, after: first))
        var third = sample(at: now.addingTimeInterval(60), weekly: 20, opus: 10)
        third.models["sonnet"] = ModelReading(name: "Sonnet", value: 1, reset: reset)
        XCTAssertTrue(HistoryPolicy.shouldRecord(third, after: first), "a limit appearing counts")
        var fourth = sample(at: now.addingTimeInterval(60), weekly: 20, opus: 10)
        fourth.models["opus"]?.reset = reset.addingTimeInterval(7 * 86_400)
        XCTAssertTrue(HistoryPolicy.shouldRecord(fourth, after: first), "a new window counts")
    }

    func testDailyPointsAndThisWeekCoverEveryModel() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let later = now.addingTimeInterval(3600)
        let samples = [sample(at: now, weekly: 10, opus: 4), sample(at: later, weekly: 14, opus: 9)]
        let days = UsageHistoryAnalysis.daily(samples, days: 1, endingOn: later, calendar: calendar)
        XCTAssertEqual(days.last?.modelPoints["opus"], 5)
        XCTAssertEqual(days.last?.weeklyPoints, 4)
        XCTAssertEqual(UsageHistoryAnalysis.currentWeek(samples, now: later)?.points.map { $0.models["opus"] }, [4, 9])
        XCTAssertEqual(UsageHistoryAnalysis.modelLimits(in: samples), [opus])
        XCTAssertEqual(UsageHistoryAnalysis.modelLimits(in: samples).map(\.title), ["Weekly · Opus"])
    }

    func testForecastsAnyModelFromItsOwnReadings() throws {
        let snapshot = UsageSnapshot(weeklyPercent: 30, weeklyResetsAt: reset,
                                     modelLimits: [ModelLimit(key: "opus", name: "Opus", percent: 50, resetsAt: reset)])
        let dayAgo = sample(at: now.addingTimeInterval(-24 * 3600), weekly: 20, opus: 26)
        guard case .forecast(let forecast) = UsageForecast.make(opus, snapshot: snapshot, samples: [dayAgo], now: now,
                                                                isStale: false) else {
            return XCTFail("expected a forecast")
        }
        XCTAssertEqual(forecast.basis, .lastDay)
        XCTAssertEqual(forecast.pointsPerHour, 1, accuracy: 1e-9)
    }

    // MARK: Colors

    func testWellKnownModelsKeepTheirColorWhateverTheOrder() {
        for theme in ColorTheme.allCases {
            let palette = theme.palette
            let sonnet = LimitKind.model(key: "sonnet", name: "Sonnet")
            let colors = palette.seriesColors(for: [.weekly, sonnet, opus, .fableWeekly, .fiveHour])
            XCTAssertEqual(colors[.weekly], palette.allModels)
            XCTAssertEqual(colors[.fableWeekly], palette.fable)
            XCTAssertEqual(colors[.fiveHour], palette.fiveHour)
            XCTAssertEqual(colors[opus], palette.models.first, "\(theme)")
            XCTAssertEqual(colors[sonnet], palette.models.count > 1 ? palette.models[1] : nil, "\(theme)")
            XCTAssertEqual(palette.seriesColors(for: [opus])[opus], palette.models.first, "\(theme): the color follows the key")
        }
    }

    func testOtherModelsTakeAFreeColorAndNeverShareOne() {
        let palette = ColorTheme.classic.palette
        let design = LimitKind.model(key: "claude_design", name: "Claude design")
        let code = LimitKind.model(key: "claude_code", name: "Claude Code")
        let extra = LimitKind.model(key: "extra", name: "Extra")
        let colors = palette.seriesColors(for: [.weekly, design, opus, code, extra])
        XCTAssertEqual(colors[opus], palette.models[0])
        XCTAssertEqual(colors[design], palette.models[1])
        XCTAssertEqual(colors[code], palette.models[2])
        XCTAssertNil(colors[extra], "out of colors: drawn in gray with its name beside it, never a repeat")
    }

    func testAThemeWithFewerColorsGivesWhatItHasAndNeverRepeatsOne() {
        let palette = ColorTheme.clay.palette
        XCTAssertEqual(palette.models.count, 1)
        let haiku = LimitKind.model(key: "haiku", name: "Haiku")
        let colors = palette.seriesColors(for: [.weekly, haiku, opus])
        XCTAssertEqual(colors[opus], palette.models[0])
        XCTAssertNil(colors[haiku])
    }

    func testASecondFableLimitDoesNotBorrowFablesColor() {
        let palette = ColorTheme.ocean.palette
        let other = LimitKind.model(key: "fable_5_1", name: "Fable 5.1")
        let colors = palette.seriesColors(for: [.fableWeekly, other])
        XCTAssertEqual(colors[.fableWeekly], palette.fable)
        XCTAssertNotEqual(colors[other], palette.fable)
    }

    // MARK: Helpers

    var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    func sample(at date: Date, weekly: Double, opus: Double) -> UsageSample {
        UsageSample(at: date, fiveHour: nil, fiveHourReset: nil, weekly: weekly, weeklyReset: reset, fable: nil, fableReset: nil,
                    models: ["opus": ModelReading(name: "Opus", value: opus, reset: reset)])
    }
}
