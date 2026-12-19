import AppKit
import Combine
import SwiftUI

/// Account and public gateway statistics only; no agent or credential discovery.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let menuReadings = InformerValues()
    private var menuOpen = false
    private var menuConfiguration: (language: AppLanguage, hidden: Bool)?
    private var fleet: NotchFleet?
    private var preferences: Preferences?
    private var accountWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    /// Owns the account session. Created on launch so the stored session is
    /// restored before the window first draws.
    private let auth = WikiVibeAuthCoordinator()
    private let performance = WikiVibePerformanceStore()
    private let updater = Updater()
    private let monthRange = HoverRange()
    private let weekRange = HoverRange()

    static func drawn(_ snapshots: [ProviderSnapshot], weekly: Bool, paced: Bool)
    -> [ProviderSnapshot] {
        DailyPace.apply(to: WeeklyHeadline.apply(to: snapshots, enabled: weekly), enabled: paced)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Runtime.isUnderTest else { return }

        let preferences = Preferences()
        self.preferences = preferences
        NSApp.setActivationPolicy(preferences.informer.openAtLaunch ? .regular : .accessory)
        let fleet = NotchFleet(scope: preferences.notchScope, edge: preferences.notchEdge)
        self.fleet = fleet
        fleet.onOpenSettings = { [weak self] in self?.toggleAccountWindow() }
        fleet.onUpdateChoice = { [weak self] choice in self?.updater.respond(choice) }
        fleet.onTopUp = { [weak self] in self?.openTopUp() }
        // The notch has nothing to poll: this app reads the account, not usage.
        // Widget clicks toggle the account window instead of polling usage.
        fleet.onRefresh = { [weak self] in self?.toggleAccountWindow() }
        fleet.onRefreshProvider = { [weak self] _ in self?.toggleAccountWindow() }
        fleet.onReposition = { [weak preferences] offset in
            guard let preferences else { return }
            preferences.setOffset(offset, for: preferences.notchEdge)
        }
        fleet.onMoveToEdge = { [weak preferences] edge, offset in
            guard let preferences else { return }
            if let offset { preferences.setOffset(offset, for: edge) }
            preferences.notchEdge = edge
        }
        NotificationCenter.default.publisher(for: .wikiVibeShowStatistics)
            .sink { [weak self] _ in
                self?.preferences?.dashboardTab = .statistics
                self?.openSettings()
            }
            .store(in: &cancellables)
        preferences.$hoverStatistic.combineLatest(preferences.$informer, preferences.$notchVisibility)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateLocalizedSurface() }
            .store(in: &cancellables)
        updateLocalizedSurface()
        applyAppearance()
        preferences.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // @Published emits before mutation; apply the settled values.
                DispatchQueue.main.async { self?.applyAppearance() }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: L10n.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateLocalizedSurface() }
            .store(in: &cancellables)
        updater.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, let fleet = self.fleet else { return }
                    fleet.apply(updatePending: self.updater.pending != nil)
                    fleet.apply(updatePrompt: self.updater.prompt)
                }
            }
            .store(in: &cancellables)
        // The notch row is the account's own state, so it is repainted when
        // sign-in, sign-out or a restore changes what the app knows.
        auth.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateLocalizedSurface() }
            }
            .store(in: &cancellables)
        performance.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateLocalizedSurface() }
            }
            .store(in: &cancellables)
        performance.start()
        fleet.show()
        updater.start()
        // A stored session is picked up before the window can ask, so the
        // account row never briefly claims the user is signed out.
        Task { await auth.restore() }
        if preferences.informer.openAtLaunch { openSettings() }
    }

    private func updateLocalizedSurface() {
        fleet?.signInItems = [(
            title: auth.account == nil ? L10n.t("Sign in to WikiVibe…") : L10n.t("WikiVibe account…"),
            action: { [weak self] in self?.openSettings() }
        )]
        if let preferences {
            let hover: HoverStatistic = preferences.notchVisibility == .hidden ? .hidden : preferences.hoverStatistic
            let info = preferences.informer
            auth.setHoverSpendingEnabled(menuOpen || hover.usesDashboard || info.needsSummary)
            let redraw: () -> Void = { [weak self] in
                guard let self else { return }
                self.fleet?.setSnapshots([self.accountSnapshot])
                self.installMenu()
            }
            monthRange.update(menuOpen || hover == .month || info.metrics.contains(.month) ? .month : .hidden,
                              auth: auth, onUpdate: redraw)
            weekRange.update(menuOpen || hover == .forecast || info.metrics.contains(.forecast) ? .forecast : .hidden,
                             auth: auth, onUpdate: redraw)
        }
        fleet?.setSnapshots([accountSnapshot])
        installMenu()
    }

    /// The account cell owns the only WikiVibe widget; public TPS enriches its hover card.
    private var accountSnapshot: ProviderSnapshot {
        let status: ProviderStatus
        let plan: String?
        var windows: [LimitWindow] = []
        switch auth.state {
        case .signedIn(let account):
            status = .ok
            plan = account.displayName
            if let wallet = auth.wallet {
                // A count row: the balance is an amount, not a fraction of a
                // limit, so it renders without a bar that would imply a ceiling
                // the server never stated.
                windows = [LimitWindow(
                    id: "balance",
                    label: L10n.t("Balance"),
                    usedText: wallet.regularText,
                    detail: wallet.bonusText.map { L10n.t("Bonus") + " " + $0 }
                )]
            }
        case .signingIn:
            status = .stale(since: Date())
            plan = L10n.t("Waiting for the browser…")
        case .signedOut:
            status = .needsAuth
            plan = nil
        case .failed(let message):
            status = .error(message)
            plan = nil
        }
        var snapshot = ProviderSnapshot(
            id: "wikivibe", displayName: "WikiVibe", glyph: .wikivibe,
            fidelity: .official,
            status: status,
            windows: windows,
            serverPerformanceRows: performance.accountRows,
            headlineID: "balance",
            plan: plan
        )
        if let wallet = auth.wallet, let metric = preferences?.hoverStatistic {
            snapshot.hoverMetric = metric.row(wallet: wallet, spending: auth.spending,
                                              rangeCost: metric == .month ? monthRange.cost : weekRange.cost)
        }
        return snapshot
    }

    private func applyAppearance() {
        guard let fleet, let preferences else { return }
        fleet.apply(scope: preferences.notchScope)
        fleet.apply(edge: preferences.notchEdge)
        fleet.apply(preferences.notchVisibility)
        fleet.apply(scale: preferences.notchScale)
        fleet.apply(alongOffset: preferences.offset(for: preferences.notchEdge))
        fleet.apply(displayPreference: preferences.displayPreference)
        fleet.apply(surfaceStyle: preferences.notchSurfaceStyle)
        fleet.apply(appTheme: preferences.appTheme)
        accountWindow?.appearance = preferences.appTheme.windowAppearance
        fleet.apply(accentColor: preferences.accentColor)
        fleet.apply(foldsForFullScreen: preferences.foldsForFullScreen)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        updateLocalizedSurface()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        DispatchQueue.main.async { [weak self] in self?.updateLocalizedSurface() }
    }

    private func installMenu() {
        guard let preferences else { return }
        let info = preferences.informer
        let model = info.model(in: performance.selectedIDs)
        let speed = model.flatMap { performance.isStale($0) ? nil : performance.speedText(for: $0) }
        let rows = info.readings(wallet: auth.wallet, spending: auth.spending, month: monthRange.cost,
                                 week: weekRange.cost, speed: speed)
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let title = rows.map(\.value).joined(separator: " · ")
        let summary = rows.map { "\($0.label): \($0.value)" }
        if let button = item.button {
            let size = CGFloat(info.points)
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
            let icon = NSImage(systemSymbolName: "w.circle", accessibilityDescription: "WikiVibe")?
                .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
            button.image = icon
            button.imagePosition = rows.isEmpty ? .imageOnly : .imageLeading
            button.font = font
            // Centre the digit band, not the full line including descenders.
            let offset = (font.ascender + font.descender - font.capHeight) / 2
            button.attributedTitle = NSAttributedString(string: title, attributes: [.font: font, .baselineOffset: offset])
            button.toolTip = (["WikiVibe"] + summary).joined(separator: "\n")
            button.setAccessibilityLabel(button.toolTip)
        }
        if menuOpen {
            var all = info
            all.metrics = InformerMetric.allCases
            all.showLabels = true
            let values = all.readings(wallet: auth.wallet, spending: auth.spending, month: monthRange.cost,
                                      week: weekRange.cost, speed: speed)
            menuReadings.values = Dictionary(uniqueKeysWithValues: zip(all.metrics, values.map(\.value)))
            return
        }
        if !menuReadings.values.isEmpty { menuReadings.values = [:] }
        let hidden = preferences.notchVisibility == .hidden
        guard menuConfiguration?.language != preferences.language || menuConfiguration?.hidden != hidden else { return }
        menuConfiguration = (preferences.language, hidden)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector? = nil, key: String = "") {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            menu.addItem(entry)
        }
        menu.delegate = self
        let panel = NSHostingView(rootView: InformerMenu(preferences: preferences, readings: menuReadings))
        panel.setFrameSize(panel.fittingSize)
        let controls = NSMenuItem()
        controls.view = panel
        menu.addItem(controls)
        menu.addItem(.separator())
        add(L10n.t("Open account"), #selector(showAccount), key: ",")
        add(L10n.t("Statistics"), #selector(showStatistics))
        add(hidden ? L10n.t("Show widget") : L10n.t("Hide widget"), #selector(toggleWidget))
        add(L10n.t("Refresh"), #selector(refreshReadings))
        add(L10n.t("Top up"), #selector(openTopUp))
        menu.addItem(.separator())
        add(L10n.t("Check for updates…"), #selector(checkForUpdates))
        menu.addItem(.separator())
        add(L10n.t("Quit WikiVibe"), #selector(quit), key: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func checkForUpdates() {
        preferences?.dashboardTab = .account
        preferences?.accountWindowLayout.setVisible(true, for: .updates)
        openSettings()
        updater.checkNow()
    }

    private func toggleAccountWindow() {
        if let window = accountWindow, window.isVisible || window.isMiniaturized {
            window.performClose(nil)
        } else {
            openSettings()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === accountWindow else { return }
        // Only the account window closes; the widget, session and polling stay alive.
        auth.setWalletVisible(false)
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func openSettings() {
        guard let preferences else { return }
        if accountWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
            )
            window.title = "WikiVibe"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.appearance = preferences.appTheme.windowAppearance
            window.contentView = NSHostingView(rootView: WikiVibeAccountView(auth: auth, preferences: preferences, performance: performance, updater: updater))
            window.contentMinSize = NSSize(width: 420, height: 240)
            if !window.setFrameUsingName("WikiVibeAccountWindow") { window.center() }
            window.setFrameAutosaveName("WikiVibeAccountWindow")
            accountWindow = window
        }
        auth.setWalletVisible(true)
        NSApp.setActivationPolicy(.regular)
        if accountWindow?.isMiniaturized == true { accountWindow?.deminiaturize(nil) }
        accountWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleWidget() {
        guard let preferences else { return }
        preferences.setWidgetShown(preferences.notchVisibility == .hidden)
    }

    @objc private func showStatistics() {
        preferences?.dashboardTab = .statistics
        openSettings()
    }

    @objc private func refreshReadings() {
        Task { await auth.loadWallet() }
        Task { await performance.refresh(forceCatalog: true) }
    }

    @objc private func openTopUp() {
        guard !NSWorkspace.shared.open(WikiVibeAuthContract.topUp) else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("Could not open the system browser.")
        alert.informativeText = L10n.t("Open https://api.wikivibe.dev/purchase in your browser to top up your balance.")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancellables.removeAll()
        // Best effort: a sign-in still waiting owns a listening socket, and the
        // OS reclaims it when the process exits either way. Closing it here is
        // what lets the wait end cleanly if termination is not immediate.
        let listener = auth
        Task { await listener.cancelSignIn() }
        auth.stopWalletPolling()
        performance.stop()
        fleet?.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    @objc private func showAccount() {
        preferences?.dashboardTab = .account
        openSettings()
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
