import SwiftUI
import XCTest
@testable import Codenotch

final class DashboardEdgeTests: XCTestCase {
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

    @MainActor
    func testHiddenLaunchAndWidgetClicksKeepStatusMenuAvailable() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let policy = NSApp.activationPolicy()
        defer {
            defaults.removePersistentDomain(forName: suite)
            NSApp.setActivationPolicy(policy)
        }
        let saved = Preferences(defaults: defaults)
        saved.notchVisibility = .alwaysShow
        saved.setWidgetShown(false)
        saved.informer.openAtLaunch = false
        saved.informer.metrics = [.balance]
        let prefs = Preferences(defaults: defaults)
        let auth = WikiVibeAuthCoordinator(store: StubSessionStore(session: nil), defaults: defaults)
        let delegate = AppDelegate(auth: auth)
        let fleet = delegate.startInterface(preferences: prefs)
        defer {
            delegate.accountWindow?.close()
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertNil(delegate.accountWindow)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
        let item = try XCTUnwrap(delegate.statusItem)
        XCTAssertTrue(item.isVisible)
        XCTAssertNotNil(item.menu)
        fleet.apply(scope: .allDisplays)
        fleet.reconcileForTesting()
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
        prefs.setWidgetShown(true)
        fleet.apply(prefs.notchVisibility)
        let controller = try XCTUnwrap(fleet.controllersForTesting.first)
        XCTAssertTrue(controller.model.isAlwaysOn)
        let click = try XCTUnwrap(controller.onRefreshProvider)
        let id = try XCTUnwrap(controller.model.snapshots.first).providerID
        await click(id)
        let window = try XCTUnwrap(delegate.accountWindow)
        XCTAssertTrue(window.isVisible)
        await click(id)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(delegate.statusItem === item && item.isVisible)
        prefs.setWidgetShown(false)
        fleet.apply(prefs.notchVisibility)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
        XCTAssertTrue(delegate.statusItem === item && item.isVisible)
        XCTAssertTrue(item.button?.window?.isVisible == true)
        let menu = try XCTUnwrap(item.menu)
        let account = try XCTUnwrap(menu.items.firstIndex { $0.action == NSSelectorFromString("showAccount") })
        menu.performActionForItem(at: account)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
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
