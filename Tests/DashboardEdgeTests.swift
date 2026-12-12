import SwiftUI
import XCTest
@testable import Codenotch

final class DashboardEdgeTests: XCTestCase {
    func testMissingHoverMetricIsOmittedButZeroSurvives() {
        let wallet = WikiVibeWallet(regular: 12, bonus: nil, frozen: nil, currencyName: "USD", currencySymbol: "$")
        let spending = AccountSpending(today: 0, total: 8, todayRequests: 0, todayTokens: 23)
        for metric in HoverStatistic.allCases {
            XCTAssertNil(metric.row(wallet: wallet, spending: nil, rangeCost: nil))
        }
        func value(_ metric: HoverStatistic) -> String? {
            metric.row(wallet: wallet, spending: spending, rangeCost: 7)?.usedText
        }
        XCTAssertEqual(value(.spent), "$0.00")
        XCTAssertEqual(value(.month), "$7.00")
        XCTAssertEqual(value(.requests), "0")
        XCTAssertEqual(value(.tokens), "23")
        XCTAssertEqual(value(.forecast), "≈ 12")
        XCTAssertNil(value(.hidden))
        XCTAssertNil(HoverStatistic.days(balance: 12, weeklyCost: 0))
        XCTAssertNil(UsageReport(totals: UsageTotals(actualCost: 2, requests: 0)).costPerRequest)
        XCTAssertEqual(UsageReport(totals: UsageTotals(actualCost: 2, requests: 5)).costPerRequest, 0.4)
    }

    func testCalendarRangesSpanLeapDayAndIgnorePartialDayForForecast() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 1, hour: 1)))
        let week = UsagePeriod.previousWeek(now: now, calendar: calendar)
        XCTAssertEqual(week.from, "2024-02-23")
        XCTAssertEqual(week.to, "2024-02-29")
        XCTAssertEqual(UsagePeriod.currentMonth(now: now, calendar: calendar).from, "2024-03-01")
        XCTAssertEqual(UsagePeriod.recent(7, ending: now, calendar: calendar).from, "2024-02-24")
        XCTAssertEqual(UsagePeriod.recent(30, ending: now, calendar: calendar).from, "2024-02-01")
    }

    @MainActor
    func testChartFitsNarrowAndWideCards() throws {
        let points = (1...30).map { UsageDay(date: String(format: "2026-09-%02d", $0), actualCost: Double($0 % 7)) }
        for width in [280, 400, 750] {
            let chart = DailyChart(days: points, wallet: nil).frame(width: CGFloat(width))
            let image = try XCTUnwrap(ImageRenderer(content: chart).cgImage)
            XCTAssertEqual(image.width, width)
            XCTAssertGreaterThan(image.height, 150)
        }
    }
}
