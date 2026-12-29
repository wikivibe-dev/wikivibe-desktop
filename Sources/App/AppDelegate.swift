import AppKit
import Combine
import SwiftUI

/// Account and public gateway statistics only; no agent or credential discovery.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let menuReadings = InformerValues()
    private var menuOpen = false
    private var pendingPresentation: Task<Void, Never>?
    let informerPopover = NSPopover()
    private var fleet: NotchFleet?
    private var preferences: Preferences?
    private(set) var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    /// Owns the account session. Created on launch so the stored session is
    /// restored before the window first draws.
    private let auth: WikiVibeAuthCoordinator

    override convenience init() {
        self.init(auth: WikiVibeAuthCoordinator())
    }

    init(auth: WikiVibeAuthCoordinator) {
        self.auth = auth
        super.init()
    }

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

        startInterface(preferences: Preferences())
        performance.start()
        updater.start()
        Task { await auth.restore() }
    }

    @discardableResult
    func startInterface(preferences: Preferences) -> NotchFleet {
        self.preferences = preferences
        auth.$wallet.compactMap { $0 }.sink { [weak self] _ in
            self?.auth.refreshCheckIn()
        }.store(in: &cancellables)
        NSApp.setActivationPolicy(.accessory)
        let fleet = NotchFleet(scope: preferences.notchScope, edge: preferences.notchEdge)
        self.fleet = fleet
        let showAccount: () -> Void = { [weak self] in self?.showInformer(.account) }
        fleet.onOpenSettings = { [weak self] in self?.openSettings() }
        fleet.onUpdateChoice = { [weak self] choice in self?.updater.respond(choice) }
        fleet.onTopUp = { [weak self] in self?.openTopUp() }
        fleet.onRefresh = showAccount
        fleet.onRefreshProvider = { _ in showAccount() }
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
                self?.showInformer(.statistics)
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
        fleet.show()
        if preferences.informer.openAtLaunch { showInformer(.account) }
        return fleet
    }

    private func updateLocalizedSurface() {
        fleet?.signInItems = [(
            title: auth.account == nil ? L10n.t("Sign in to WikiVibe…") : L10n.t("WikiVibe account…"),
            action: { [weak self] in self?.showInformer(.account) }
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
                    detail: wallet.visibleBonus.map { L10n.t("Bonus") + " " + $0 }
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
        informerPopover.appearance = preferences.appTheme.windowAppearance
        fleet.apply(accentColor: preferences.accentColor)
        fleet.apply(foldsForFullScreen: preferences.foldsForFullScreen)
    }

    @objc private func toggleInformer(_ button: NSStatusBarButton) {
        if informerPopover.isShown {
            informerPopover.performClose(nil)
            return
        }
        showInformer(menuReadings.selection)
    }

    private func showInformer(_ tab: InformerTab) {
        pendingPresentation?.cancel()
        menuReadings.selection = tab
        if informerPopover.isShown {
            informerPopover.contentViewController?.view.window?.makeKey()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        // Control Center can move an already visible status item during launch.
        // Wait for the anchor to settle before attaching the transient popover.
        pendingPresentation = Task { [weak self] in
            var previousFrame: NSRect?
            for _ in 0..<40 {
                guard let self, !Task.isCancelled, let preferences = self.preferences else { return }
                if let button = self.statusItem?.button, let window = button.window,
                   window.isVisible, !button.visibleRect.isEmpty, let screen = window.screen {
                    let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
                    if frame == previousFrame && screen.frame.contains(frame) {
                        self.presentInformer(preferences, button: button, screen: screen)
                        if self.informerPopover.isShown { return }
                    }
                    previousFrame = frame
                } else {
                    previousFrame = nil
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func presentInformer(_ preferences: Preferences, button: NSStatusBarButton, screen: NSScreen) {
        let available = screen.visibleFrame
        let size = CGSize(width: min(504, available.width - 24), height: min(652, available.height - 38))
        let panel = InformerPanelContext(
            readings: menuReadings, size: size,
            close: { [weak self] in self?.informerPopover.performClose(nil) },
            refresh: { [weak self] in self?.refreshReadings() },
            topUp: { [weak self] in self?.openTopUp() }
        )
        informerPopover.delegate = self
        informerPopover.behavior = .transient
        informerPopover.animates = false
        let host = NSHostingController(rootView: WikiVibeAccountView(
            auth: auth, preferences: preferences, performance: performance, updater: updater, panel: panel))
        // AppKit positions the arrow using the initial size, before SwiftUI finishes layout.
        host.sizingOptions = []
        host.preferredContentSize = size
        informerPopover.contentViewController = host
        informerPopover.contentSize = size
        menuOpen = true
        auth.refreshCheckIn()
        updateLocalizedSurface()
        informerPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        guard informerPopover.isShown else {
            menuOpen = false
            informerPopover.contentViewController = nil
            updateLocalizedSurface()
            return
        }
        guard let window = host.view.window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keepInformerOnScreen), name: name, object: window)
        }
        keepInformerOnScreen(nil)
        auth.setWalletVisible(true)
        window.makeKey()
    }

    @objc private func keepInformerOnScreen(_ notification: Notification?) {
        guard let window = informerPopover.contentViewController?.view.window,
              let bounds = statusItem?.button?.window?.screen?.visibleFrame else { return }
        let frame = window.frame
        let x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
        if x != frame.minX {
            window.setFrameOrigin(NSPoint(x: x, y: frame.minY))
        }
    }

    func popoverDidClose(_ notification: Notification) {
        auth.setWalletVisible(false)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: informerPopover.contentViewController?.view.window)
        }
        informerPopover.contentViewController = nil
        menuOpen = false
        updateLocalizedSurface()
    }

    private func installMenu() {
        guard let preferences else { return }
        let bonus = auth.wallet?.visibleBonus != nil
        var info = preferences.informer
        if !bonus { info.metrics.removeAll { $0 == .bonus } }
        let model = info.model(in: performance.selectedIDs)
        let speed = model.flatMap { performance.isStale($0) ? nil : performance.speedText(for: $0) }
        let rows = info.readings(wallet: auth.wallet, spending: auth.spending, month: monthRange.cost,
                                 week: weekRange.cost, speed: speed, checkIn: auth.checkIn)
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        var summary = rows.map { "\($0.label): \($0.value)" }
        if info.metrics.contains(.rewards) { summary.append(L10n.t("Daily check-in") + ": " + auth.checkIn.statusText) }
        if let button = item.button {
            let size = CGFloat(info.points)
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
            button.image = NSImage(named: "MenuBarIcon")
            button.imagePosition = rows.isEmpty ? .imageOnly : .imageLeading
            button.font = font
            // Centre the digit band, not the full line including descenders.
            let offset = (font.ascender + font.descender - font.capHeight) / 2
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .baselineOffset: offset]
            let title = NSMutableAttributedString()
            for (metric, row) in zip(info.metrics, rows) {
                if title.length > 0 { title.append(NSAttributedString(string: " · ", attributes: attributes)) }
                if metric == .rewards, auth.checkIn.state == .available {
                    let mark = NSTextAttachment()
                    mark.image = CheckInIcon.calendar
                    mark.bounds = NSRect(x: 0, y: offset + (font.capHeight - size) / 2, width: size, height: size)
                    title.append(NSAttributedString(attachment: mark))
                    title.append(NSAttributedString(string: " ", attributes: attributes))
                }
                title.append(NSAttributedString(string: row.value, attributes: attributes))
            }
            button.attributedTitle = title
            button.toolTip = (["WikiVibe"] + summary).joined(separator: "\n")
            button.setAccessibilityLabel(button.toolTip)
        }
        if menuOpen {
            var all = info
            all.metrics = InformerMetric.allCases
            all.showLabels = true
            let values = all.readings(wallet: auth.wallet, spending: auth.spending, month: monthRange.cost,
                                      week: weekRange.cost, speed: speed, checkIn: auth.checkIn)
            menuReadings.values = Dictionary(uniqueKeysWithValues: zip(all.metrics, values.map(\.value)))
            return
        }
        if !menuReadings.values.isEmpty {
            menuReadings.values = [:]
        }
        if statusItem == nil {
            item.button?.target = self
            item.button?.action = #selector(toggleInformer(_:))
            statusItem = item
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func openSettings() {
        showInformer(.widget)
    }

    private func refreshReadings() {
        auth.refreshCheckIn(force: true)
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
        showInformer(menuReadings.selection)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingPresentation?.cancel()
        cancellables.removeAll()
        informerPopover.close()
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

}
