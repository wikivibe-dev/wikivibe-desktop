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
    func testMenuSelectionKeepsPanelVisibleWithoutAccountWindow() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let policy = NSApp.activationPolicy()
        defer {
            defaults.removePersistentDomain(forName: suite)
            NSApp.setActivationPolicy(policy)
        }
        let original = L10n.defaults
        let originalTheme = Palette.currentTheme
        L10n.defaults = defaults
        defer {
            L10n.defaults = original
            Palette.currentTheme = originalTheme
        }
        let prefs = Preferences(defaults: defaults)
        prefs.informer.openAtLaunch = false
        prefs.notchVisibility = .hidden
        let delegate = AppDelegate(auth: WikiVibeAuthCoordinator(store: StubSessionStore(session: nil), defaults: defaults))
        delegate.startInterface(preferences: prefs)
        defer { delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let button = try XCTUnwrap(delegate.statusItem?.button)
        try await openPanel(button, delegate)
        let bounds = try XCTUnwrap(button.window?.screen?.visibleFrame)
        let panel = try XCTUnwrap(delegate.informerPopover.contentViewController?.view.window)
        let initial = panel.frame.origin
        for x in [bounds.maxX - panel.frame.width + 84, bounds.minX - 84, initial.x] {
            panel.setFrameOrigin(NSPoint(x: x, y: initial.y))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertGreaterThanOrEqual(panel.frame.minX, bounds.minX)
            XCTAssertLessThanOrEqual(panel.frame.maxX, bounds.maxX)
        }
        prefs.appTheme = .gray
        for language in [AppLanguage.russian, .english, .simplifiedChinese] {
            prefs.language = language
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(Preferences(defaults: defaults).language, language)
            for (index, tab) in InformerTab.allCases.enumerated() {
                try await click(delegate.informerPopover, x: 70 + CGFloat(index % 4) * 121,
                                y: 120 + CGFloat(index / 4) * 48)
                XCTAssertEqual(delegate.menuReadings.selection, tab)
                if tab == .appearance {
                    for (column, theme) in AppTheme.allCases.enumerated() {
                        try await click(delegate.informerPopover, x: 92 + CGFloat(column) * 158, y: 262)
                        XCTAssertEqual(Preferences(defaults: defaults).appTheme, theme)
                        XCTAssertEqual(delegate.informerPopover.appearance?.name, theme.windowAppearance?.name)
                    }
                }
                XCTAssertTrue(delegate.informerPopover.isShown)
                XCTAssertEqual(NSApp.activationPolicy(), .accessory)
            }
        }
        try await click(delegate.informerPopover, x: 191, y: 120)
        for index in [5, 1, 0] {
            try await click(delegate.informerPopover, x: 60, y: 224 + CGFloat(index) * 23)
        }
        XCTAssertEqual(prefs.informer.metrics, [.tokens, .rewards, .balance])
        delegate.informerPopover.close()
        try await openPanel(button, delegate)
        try await click(delegate.informerPopover, x: 60, y: 247)
        XCTAssertEqual(prefs.informer.metrics, [.tokens, .balance])
        XCTAssertTrue(delegate.informerPopover.isShown)

        for language in [AppLanguage.russian, .english, .simplifiedChinese] {
            prefs.language = language
            for tab in InformerTab.allCases where language == .russian || tab == .widget || tab == .appearance {
                delegate.menuReadings.selection = tab
                for appearance in [AppTheme.white, .gray] {
                    prefs.appTheme = appearance
                    try await Task.sleep(for: .milliseconds(100))
                    let view = try XCTUnwrap(delegate.informerPopover.contentViewController?.view)
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let snapshot = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: view.bounds.size))
                    snapshot.name = tab.rawValue + "-" + language.rawValue + "-" + appearance.rawValue
                    snapshot.lifetime = .keepAlways
                    add(snapshot)
                }
            }
        }
    }

    @MainActor
    private func openPanel(_ button: NSStatusBarButton, _ delegate: AppDelegate) async throws {
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if button.window?.screen != nil && !button.visibleRect.isEmpty && button.window?.isVisible == true { break }
        }
        XCTAssertFalse(button.visibleRect.isEmpty)
        button.performClick(nil)
        try await waitForPanel(button, delegate)
    }

    @MainActor
    private func waitForPanel(_ button: NSStatusBarButton, _ delegate: AppDelegate) async throws {
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if let window = delegate.informerPopover.contentViewController?.view.window, window.isVisible {
                let bounds = try XCTUnwrap(button.window?.screen?.visibleFrame)
                XCTAssertGreaterThanOrEqual(window.frame.minX, bounds.minX)
                XCTAssertLessThanOrEqual(window.frame.maxX, bounds.maxX)
                return
            }
        }
        XCTFail("Panel not visible: \(button.bounds), \(String(describing: button.window?.frame)), \(delegate.informerPopover.contentSize)")
    }

    @MainActor
    private func click(_ popover: NSPopover, x: CGFloat, y: CGFloat) async throws {
        let view = try XCTUnwrap(popover.contentViewController?.view)
        let window = try XCTUnwrap(view.window)
        let point = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(80))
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
        let view = NSHostingView(rootView: InformerMenu(preferences: restored, readings: InformerValues(),
                                                       performance: WikiVibePerformanceStore(defaults: defaults), showBonus: true))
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
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertFalse(delegate.informerPopover.isShown)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
        let item = try XCTUnwrap(delegate.statusItem)
        XCTAssertTrue(item.isVisible)
        XCTAssertNotNil(item.button?.action)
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
        try await waitForPanel(try XCTUnwrap(item.button), delegate)
        let window = try XCTUnwrap(delegate.informerPopover.contentViewController?.view.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(delegate.menuReadings.selection, .account)
        await click(id)
        XCTAssertTrue(window.isVisible)
        NotificationCenter.default.post(name: .wikiVibeShowStatistics, object: nil)
        XCTAssertEqual(delegate.menuReadings.selection, .statistics)
        XCTAssertTrue(delegate.informerPopover.contentViewController?.view.window === window)
        delegate.openSettings()
        XCTAssertEqual(delegate.menuReadings.selection, .widget)
        XCTAssertTrue(delegate.statusItem === item && item.isVisible)
        prefs.setWidgetShown(false)
        fleet.apply(prefs.notchVisibility)
        delegate.informerPopover.close()
        XCTAssertFalse(delegate.informerPopover.isShown)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
        XCTAssertTrue(delegate.statusItem === item && item.isVisible)
        XCTAssertTrue(item.button?.window?.isVisible == true)
        NotificationCenter.default.post(name: .wikiVibeShowStatistics, object: nil)
        try await waitForPanel(try XCTUnwrap(item.button), delegate)
        XCTAssertTrue(delegate.informerPopover.isShown)
        XCTAssertEqual(delegate.menuReadings.selection, .statistics)
        let content = try XCTUnwrap(delegate.informerPopover.contentViewController?.view)
        try await self.click(delegate.informerPopover, x: 36, y: content.bounds.height - 20)
        XCTAssertTrue(delegate.informerPopover.isShown)
        XCTAssertEqual(delegate.menuReadings.selection, .account)
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
        XCTAssertTrue(fleet.controllersForTesting.isEmpty)
    }

    @MainActor
    func testLaunchAndReopenUseOnlyThePanel() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = Preferences(defaults: defaults)
        prefs.informer.openAtLaunch = true
        prefs.notchVisibility = .hidden
        let policy = NSApp.activationPolicy()
        let delegate = AppDelegate(auth: WikiVibeAuthCoordinator(store: StubSessionStore(session: nil), defaults: defaults))
        defer {
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            NSApp.setActivationPolicy(policy)
            defaults.removePersistentDomain(forName: suite)
        }
        delegate.startInterface(preferences: prefs)
        try await waitForPanel(try XCTUnwrap(delegate.statusItem?.button), delegate)
        XCTAssertTrue(delegate.informerPopover.isShown)
        XCTAssertEqual(delegate.menuReadings.selection, .account)
        delegate.informerPopover.close()
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        try await waitForPanel(try XCTUnwrap(delegate.statusItem?.button), delegate)
        XCTAssertTrue(delegate.informerPopover.isShown)
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    }

    func testRewardsAreIndependentOfBonus() {
        let empty = WikiVibeWallet(regular: 20, bonus: 0, frozen: nil, currencyName: "USD", currencySymbol: "$")
        let info = MenuBarInformer(metrics: [.rewards, .balance])
        XCTAssertNil(empty.visibleBonus)
        let wallet = WikiVibeWallet(regular: 20, bonus: 3, frozen: nil, currencyName: "USD", currencySymbol: "$")
        XCTAssertEqual(wallet.visibleBonus, "$3.00")
        for (total, text) in [(nil as Double?, "—"), (0, "$0.00"), (0.001, "< $0.01"), (8.35, "$8.35")] {
            let rows = info.readings(wallet: wallet, spending: nil, month: nil, week: nil, speed: nil,
                                     checkIn: CheckIn(state: .completed, total: total))
            XCTAssertEqual(rows.map(\.value), [text, "$20.00"])
        }
        XCTAssertEqual(CheckIn.page.absoluteString, "https://api.wikivibe.dev/checkin")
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
