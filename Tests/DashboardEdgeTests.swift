import SwiftUI
import XCTest
@testable import Codenotch

final class DashboardEdgeTests: XCTestCase {
    func testPreview34SelectionOrderLabelsAndFontLimits() throws {
        let saved = Data(#"{"metrics":["speed","balance"],"openAtLaunch":false,"compact":false,"lastVisible":"onHover"}"#.utf8)
        var info = try JSONDecoder().decode(MenuBarInformer.self, from: saved)
        XCTAssertEqual(info.metrics, [.speed, .balance])
        XCTAssertEqual(info.points, 13)
        info.toggle(.speed)
        info.toggle(.requests)
        info.toggle(.speed)
        XCTAssertEqual(info.metrics, [.balance, .requests, .speed])
        let spending = AccountSpending(today: 0, total: 0, todayRequests: 7, todayTokens: 123)
        func values() -> [String] {
            info.readings(wallet: nil, spending: spending, month: nil, week: nil, speed: "42 tok/s").map(\.value)
        }
        XCTAssertEqual(values().last, "42 tok/s")
        info.showLabels = false
        XCTAssertEqual(values(), ["—", "7", "42"])
        info.metrics = []
        for metric in InformerMetric.allCases.reversed() { info.toggle(metric) }
        XCTAssertEqual(info.metrics, Array(InformerMetric.allCases.reversed()))
        for (size, expected) in [(9, 10), (10, 10), (14, 14), (16, 16), (17, 16)] {
            info.fontSize = size
            let restored = try JSONDecoder().decode(MenuBarInformer.self, from: JSONEncoder().encode(info))
            XCTAssertEqual(restored.points, expected)
            XCTAssertEqual(restored.showLabels, false)
        }
    }

    @MainActor
    func testMenuSelectionKeepsPanelVisibleWithoutAccountWindow() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        let readings = InformerValues()
        readings.values = [.balance: "$12.34", .tokens: "123"]
        let panel = NSHostingView(rootView: InformerMenu(preferences: prefs, readings: readings))
        panel.setFrameSize(panel.fittingSize)
        let menu = NSMenu()
        let item = NSMenuItem()
        item.view = panel
        menu.addItem(item)
        let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let window = panel.window else { return XCTFail("Missing menu window") }
                XCTAssertTrue(window.isVisible)
                XCTAssertGreaterThanOrEqual(panel.frame.height, panel.fittingSize.height)
                for metric in [InformerMetric.tokens, .balance] {
                    let index = InformerMetric.allCases.firstIndex(of: metric)!
                    let top = CGFloat(8 + 11 + index * 28)
                    let point = panel.convert(NSPoint(x: 65, y: panel.isFlipped ? top : panel.bounds.height - top), to: nil)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: 1)!
                        window.sendEvent(event)
                    }
                }
            }
        }
        let close = Timer(timeInterval: 0.65, repeats: false) { _ in
            MainActor.assumeIsolated { menu.cancelTracking() }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 0.15)
        close.fireDate = Date(timeIntervalSinceNow: 0.65)
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(close, forMode: .common)
        defer { timer.invalidate(); close.invalidate() }
        menu.popUp(positioning: nil, at: NSPoint(x: 100, y: 500), in: nil)
        XCTAssertEqual(prefs.informer.metrics, [.tokens, .balance])
    }

    @MainActor
    func testInformerOnlySurvivesRestartAndRestoresPinnedWidget() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        XCTAssertTrue(prefs.informer.metrics.isEmpty)
        prefs.notchVisibility = .alwaysShow
        prefs.setWidgetShown(false)
        prefs.informer.openAtLaunch = false
        prefs.informer.metrics = [.tokens, .balance, .speed]
        prefs.informer.modelID = "second"
        let restored = Preferences(defaults: defaults)
        XCTAssertFalse(restored.informer.openAtLaunch)
        XCTAssertEqual(restored.notchVisibility, .hidden)
        XCTAssertEqual(restored.informer.metrics, [.tokens, .balance, .speed])
        XCTAssertEqual(restored.informer.model(in: ["first", "second"]), "second")
        restored.setWidgetShown(true)
        XCTAssertEqual(restored.notchVisibility, .alwaysShow)
        let view = NSHostingView(rootView: InformerSettings(preferences: restored,
                                                           performance: WikiVibePerformanceStore(defaults: defaults)))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 390, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(view.fittingSize.width, window.frame.width)
        XCTAssertTrue(window.isVisible)
    }

    func testInformerSeparatesMonthFromForecastAndPreservesZero() {
        let wallet = WikiVibeWallet(regular: 12, bonus: nil, frozen: nil, currencyName: "USD", currencySymbol: "$")
        let spending = AccountSpending(today: 0, total: 8, todayRequests: 0, todayTokens: 12345678)
        var info = MenuBarInformer(metrics: [.bonus, .spent, .month, .forecast, .tokens, .speed, .balance, .requests])
        func values() -> [String] {
            info.readings(wallet: wallet, spending: spending, month: 1, week: 6, speed: "42 tok/s").map(\.value)
        }
        let compact = values()
        XCTAssertEqual(compact[0], "—")
        XCTAssertEqual(compact[1], "−$0.00")
        XCTAssertTrue(compact[2].contains("$1.00"))
        XCTAssertTrue(compact[3].contains("14"))
        XCTAssertEqual(compact[5], "42 tok/s")
        XCTAssertEqual(compact[6], "$12.00")
        XCTAssertTrue(compact[7].hasPrefix("0"))
        info.compact = false
        XCTAssertLessThan(compact[4].count, values()[4].count)
        info.metrics = []
        XCTAssertTrue(values().isEmpty)
        XCTAssertFalse(info.needsSummary)
    }

    @MainActor
    func testReportStopsPollingWhenWindowIsOrderedOut() async {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 180, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let view = ReportVisibilityView()
        let shown = expectation(description: "Report visible")
        let hidden = expectation(description: "Report hidden without closing window")
        var wasVisible = false
        view.visibilityChanged = { visible in
            if visible && !wasVisible { shown.fulfill() }
            if !visible && wasVisible { hidden.fulfill() }
            wasVisible = visible
        }
        window.contentView = view
        window.orderFrontRegardless()
        await fulfillment(of: [shown], timeout: 2)
        window.orderOut(nil)
        await fulfillment(of: [hidden], timeout: 2)
    }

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
