import AppKit
import SwiftUI

private enum AccountDashboardStyle {
    static let cardRadius: CGFloat = 14
    static let darkPage = Color(red: 0.018, green: 0.025, blue: 0.040)
    static let darkCard = Color(red: 0.035, green: 0.052, blue: 0.078)
    /// The neutral theme's own surfaces, a step apart so a card reads as one.
    static let grayPage = Color(hex: 0x2C2C2E)
    static let grayCard = Color(hex: 0x3A3A3C)
    static let whitePage = Color(hex: 0xF2F2F7)
    static let whiteCard = Color(hex: 0xFFFFFF)
    static let cardFill = Color.white.opacity(0.055)
    static let pageGlow = Color(red: 0.02, green: 0.32, blue: 0.95).opacity(0.16)

    /// The default theme follows the Mac. Use the actual appearance here so a
    /// light account window never draws a white outline on a white card.
    static func cardEdge(for scheme: ColorScheme) -> Color {
        (scheme == .light ? Color.black : Color.white).opacity(0.10)
    }

    static func cardHighlight(for scheme: ColorScheme) -> Color {
        scheme == .light ? Color.black.opacity(0.04) : Color.white.opacity(0.06)
    }

    /// The blue page glow belongs to the dark dashboard; on the neutral and
    /// light themes it would tint a surface that is meant to be plain.
    static var pageGlowVisible: Color {
        Palette.currentTheme == .black ? pageGlow : .clear
    }

    static func pageBackground(for scheme: ColorScheme) -> Color {
        switch Palette.currentTheme {
        case .black: return scheme == .dark ? darkPage : Color(nsColor: .windowBackgroundColor)
        case .gray: return grayPage
        case .white: return whitePage
        }
    }

    static func cardFill(for scheme: ColorScheme) -> Color {
        switch Palette.currentTheme {
        case .black: return scheme == .dark ? darkCard : cardFill
        case .gray: return grayCard
        case .white: return whiteCard
        }
    }

    static func accent(for section: AccountWindowLayout.Card) -> Color {
        switch section {
        case .account, .forecast: return .green
        case .balance, .summary: return .blue
        case .apiKeys, .keyCosts: return .purple
        case .models, .trend: return .cyan
        case .speed, .modelCosts: return .orange
        case .updates, .tokenCounts: return .indigo
        }
    }
}

struct WikiVibeAccountView: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var preferences: Preferences
    @ObservedObject var performance: WikiVibePerformanceStore
    @ObservedObject private var updater: Updater
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var keys: WikiVibeKeysController
    @State private var browserOpenFailed = false
    @State private var isCustomizing = false
    @State private var editingInformer = false
    private let panel: InformerPanelContext?

    @MainActor
    init(auth: WikiVibeAuthCoordinator, preferences: Preferences, performance: WikiVibePerformanceStore,
         keys: WikiVibeKeysController? = nil, updater: Updater? = nil, panel: InformerPanelContext? = nil) {
        self.panel = panel
        self.auth = auth
        self.preferences = preferences
        self.performance = performance
        _keys = StateObject(wrappedValue: keys ?? WikiVibeKeysController())
        self.updater = updater ?? Updater()
    }

    private var layout: AccountWindowLayout { preferences.accountWindowLayout }
    private var tab: DashboardTab { preferences.dashboardTab }
    private var needsKeys: Bool {
        layout.isVisible(.apiKeys) || (tab == .statistics && layout.isVisible(.keyCosts))
    }
    private var sections: [AccountWindowLayout.Card] {
        layout.visibleCards.filter { card in
            card.tab == tab && (card != .account || auth.account == nil) && (card != .models || (layout.isVisible(.apiKeys) && !keys.models.isEmpty))
        }
    }

    var body: some View {
        if let panel {
            InformerPanel(context: panel, auth: auth, readings: panel.readings) { selection in
                panelContent(selection, panel: panel)
            }
            .id(preferences.language)
            .onChange(of: auth.account?.id) { keys.clear() }
            .onDisappear { keys.clear() }
        } else {
            dashboard
        }
    }

    @ViewBuilder
    private func panelContent(_ selection: InformerTab, panel: InformerPanelContext) -> some View {
        switch selection {
        case .widget:
            WidgetPreview(preferences: preferences, readings: panel.readings)
            widgetControls
            Toggle(L10n.t("Open account window at launch"), isOn: $preferences.informer.openAtLaunch)
                .toggleStyle(.switch)
            HStack {
                Button(preferences.notchVisibility == .hidden ? L10n.t("Show widget") : L10n.t("Hide widget")) {
                    preferences.setWidgetShown(preferences.notchVisibility == .hidden)
                }
                Spacer()
                Button(L10n.t("Menu bar only")) {
                    preferences.setWidgetShown(false)
                    preferences.informer.openAtLaunch = false
                    panel.readings.selection = .informer
                }
            }
        case .informer:
            InformerMenu(preferences: preferences, readings: panel.readings, performance: performance,
                         showBonus: auth.wallet?.visibleBonus != nil)
        case .speed:
            performanceControls
        case .statistics:
            Button(L10n.t("Open statistics window")) { panel.openWindow(.statistics) }
            if let account = auth.account {
                let cards = layout.visibleCards.filter { $0.tab == .statistics }
                if cards.isEmpty {
                    Button(L10n.t("Customize window")) { panel.readings.selection = .appearance }
                } else {
                    UsageDashboard(auth: auth, keys: keys, cards: cards, columns: 1, spacing: layout.density.spacing) { card, content in
                        cardView(card) { content }
                    }
                    .id(account.id)
                    .task(id: account.id) {
                        if cards.contains(.keyCosts), !keys.hasLoaded { await keys.load(auth: auth) }
                    }
                }
            } else {
                accountSection
            }
        case .agents:
            if let account = auth.account {
                WikiVibeAPIKeysView(auth: auth, model: keys)
                    .task(id: account.id) { if !keys.hasLoaded { await keys.load(auth: auth) } }
                if !keys.models.isEmpty { WikiVibeModelContextsView(model: keys) }
            } else {
                accountSection
            }
        case .account:
            accountSection
            Divider()
            walletSection
        case .appearance:
            appearanceControls
            Picker(L10n.t("Customize window"), selection: $preferences.dashboardTab) {
                ForEach(DashboardTab.allCases, id: \.self) { tab in Text(tab.title).tag(tab) }
            }.pickerStyle(.segmented)
            cardLayoutControls
            Button(L10n.t("Reset window layout")) { preferences.accountWindowLayout = AccountWindowLayout() }
        case .updates:
            WikiVibeUpdatesView(updater: updater)
        }
    }

    private var dashboard: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - layout.density.padding * 2)
            let sections = self.sections
            let columns = layout.columnCount(availableWidth: width, sectionCount: sections.count)
            ScrollView {
                VStack(alignment: .leading, spacing: layout.density.spacing) {
                    header(compact: width < 610)
                    if sections.isEmpty {
                        Text(L10n.t("All cards are hidden. Use Customize to show them again."))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else if tab == .statistics {
                        if let account = auth.account {
                            UsageDashboard(auth: auth, keys: keys, cards: sections, columns: columns,
                                           spacing: layout.density.spacing) { card, content in
                                cardView(card) { content }
                            }
                            .id(account.id)
                            .frame(width: width)
                        } else {
                            Text(L10n.t("Sign in to WikiVibe to show your account")).foregroundStyle(.secondary)
                            sessionButton
                        }
                    } else {
                        AccountCardLayout(columns: columns, spacing: layout.density.spacing) {
                            ForEach(sections) { card in cardView(card) { accountContent(card) } }
                        }
                        .frame(width: width)
                    }
                }
                .id(preferences.language)
                .padding(layout.density.padding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .background {
                ZStack {
                    AccountDashboardStyle.pageBackground(for: colorScheme)
                    RadialGradient(colors: [AccountDashboardStyle.pageGlowVisible, .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 520)
                        .opacity(0.9)
                }
                .ignoresSafeArea()
            }
        }
        .frame(minWidth: 420, minHeight: 240)
        .sheet(isPresented: $editingInformer) {
            InformerSettings(preferences: preferences, performance: performance, showBonus: auth.wallet?.visibleBonus != nil)
        }
        .buttonStyle(SettingsButtonStyle(dashboard: true))
        .tint(AccountControlPalette.accent)
        .task {
            await auth.restore()
            auth.setWalletVisible(true)
            await auth.loadWallet()
            auth.startWalletPolling()
        }
        .task(id: needsKeys ? auth.account?.id : nil) {
            keys.clear()
            if needsKeys, auth.account != nil { await keys.load(auth: auth) }
        }
        .onDisappear {
            auth.setWalletVisible(false)
            keys.clear()
        }
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: 14) {
            WikiVibeLogo(size: 30)
            Picker("WikiVibe", selection: $preferences.dashboardTab) {
                ForEach(DashboardTab.allCases, id: \.self) { tab in Text(tab.title).tag(tab) }
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(maxWidth: 380)
            .accessibilityIdentifier("dashboard.tabs")
            Spacer(minLength: 0)
            Button {
                isCustomizing.toggle()
            } label: {
                if compact {
                    Image(systemName: "slider.horizontal.3")
                } else {
                    Label(L10n.t("Customize window"), systemImage: "slider.horizontal.3")
                }
            }
            .buttonStyle(SettingsButtonStyle(kind: auth.account == nil ? .standard : .prominent, dashboard: true))
            .controlSize(.regular)
            .accessibilityLabel(L10n.t("Customize window"))
            .help(L10n.t("Customize window"))
            .accessibilityIdentifier("layout.customize")
            .popover(isPresented: $isCustomizing, arrowEdge: .bottom) {
                layoutEditor
            }
        }
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func accountContent(_ card: AccountWindowLayout.Card) -> some View {
        switch card {
        case .account: accountSection
        case .balance: walletSection
        case .apiKeys: WikiVibeAPIKeysView(auth: auth, model: keys)
        case .models: WikiVibeModelContextsView(model: keys)
        case .updates: WikiVibeUpdatesView(updater: updater)
        case .speed: performanceControls
        default: EmptyView()
        }
    }

    private func cardView<Content: View>(_ section: AccountWindowLayout.Card,
                                        @ViewBuilder content: () -> Content) -> some View {
        let accent = AccountDashboardStyle.accent(for: section)
        return VStack(alignment: .leading, spacing: layout.density.spacing) {
            HStack(alignment: .firstTextBaseline) {
                Label(section.title, systemImage: section.symbol)
                    .font(.headline).symbolRenderingMode(.hierarchical).tint(accent)
                Spacer(minLength: 4)
                Button {
                    preferences.accountWindowLayout.setVisible(false, for: section)
                } label: { Image(systemName: "eye.slash") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(L10n.t("Hide card"))
                .accessibilityLabel(L10n.t("Hide card") + ": " + section.title)
                .accessibilityIdentifier("layout.hide." + section.rawValue)
            }
            Divider()
                .overlay(accent.opacity(0.20))
            content()
        }
        .padding(layout.density.padding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: AccountDashboardStyle.cardRadius, style: .continuous)
                .fill(AccountDashboardStyle.cardFill(for: colorScheme))
                .overlay {
                    RoundedRectangle(cornerRadius: AccountDashboardStyle.cardRadius, style: .continuous)
                        .fill(LinearGradient(colors: [AccountDashboardStyle.cardHighlight(for: colorScheme), .clear],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
        }
        .overlay(alignment: .topLeading) {
            Capsule(style: .continuous)
                .fill(accent.gradient)
                .frame(width: 46, height: 3)
                .padding(.leading, layout.density.padding)
        }
        .overlay {
            RoundedRectangle(cornerRadius: AccountDashboardStyle.cardRadius, style: .continuous)
                .strokeBorder(AccountDashboardStyle.cardEdge(for: colorScheme), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account.card." + section.rawValue)
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            statusRow
            if let notice = auth.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
            if browserOpenFailed {
                Text(L10n.t("Could not open the system browser."))
                    .font(.callout).foregroundStyle(AccountControlPalette.ink(.failure, colorScheme))
            }
            DisclosureGroup(L10n.t("About signing in")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Signing in happens in your browser. This app never sees your password."))
                    Text(L10n.t("The website keeps its own sign-in. If it asks for a password, you have not signed in there in this browser yet."))
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch auth.state {
        case .signedIn(let account):
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(AccountControlPalette.ink(.success, colorScheme))
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.displayName).font(.headline)
                    if !account.email.isEmpty, account.email != account.displayName {
                        Text(account.email).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
        case .signingIn:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.t("Waiting for the browser to finish sign-in…"))
            }
        case .signedOut:
            Label(L10n.t("Not signed in"), systemImage: "person.crop.circle.badge.questionmark")
        case .failed(let message):
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
            }
        }
    }

    @ViewBuilder
    private var walletSection: some View {
        if case .signedIn = auth.state {
            VStack(alignment: .leading, spacing: 12) {
                if let wallet = auth.wallet {
                    Grid(horizontalSpacing: 16, verticalSpacing: 10) {
                        amountRow(L10n.t("Regular"), wallet.regularText, emphasized: true)
                        amountRow(L10n.t("Check-in rewards"), wallet.spendingText(auth.checkIn.total))
                        GridRow {
                            Text(L10n.t("Daily check-in"))
                            Link(destination: CheckIn.page) {
                                Label { Text(auth.checkIn.statusText) } icon: { Image(nsImage: CheckInIcon.calendar) }
                            }
                        }
                        if let bonus = wallet.visibleBonus { amountRow(L10n.t("Bonus"), bonus) }
                        if let frozen = wallet.frozenText { amountRow(L10n.t("On hold"), frozen) }
                        Divider()
                        amountRow(L10n.t("Spent today"), wallet.spendingText(auth.spending?.today))
                        amountRow(L10n.t("Total spent"), wallet.spendingText(auth.spending?.total))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let error = auth.walletError {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L10n.t("Reading the balance…")).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button(L10n.t("Refresh")) {
                        auth.refreshCheckIn(force: true)
                        Task { await auth.loadWallet() }
                    }
                        .buttonStyle(SettingsButtonStyle(dashboard: true))
                        .controlSize(.small)
                        .disabled(auth.isLoadingWallet)
                    if auth.isLoadingWallet {
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    if let wallet = auth.wallet {
                        Text(wallet.currencyName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            Text(L10n.t("Sign in to WikiVibe to show your account"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func amountRow(_ title: String, _ value: String, emphasized: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.leading)
            Text(value)
                .font(emphasized ? .title2.bold() : .body)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .gridColumnAlignment(.trailing)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { sessionButton; websiteButton }
            VStack(alignment: .leading, spacing: 8) { sessionButton; websiteButton }
        }
        .controlSize(.regular)
        .buttonStyle(SettingsButtonStyle(dashboard: true))
    }

    @ViewBuilder
    private var sessionButton: some View {
        switch auth.state {
        case .signedIn:
            Button(L10n.t("Sign out")) { Task { await auth.signOut() } }.disabled(auth.isBusy)
        case .signingIn:
            Button(L10n.t("Cancel")) { Task { await auth.cancelSignIn() } }
        default:
            Button(L10n.t("Sign in")) { Task { await auth.signIn() } }
                .buttonStyle(SettingsButtonStyle(kind: .prominent, dashboard: true))
                .disabled(auth.isBusy)
        }
    }

    private var websiteButton: some View {
        Button(L10n.t("Open the website")) {
            browserOpenFailed = !NSWorkspace.shared.open(WikiVibeAuthContract.panel)
        }
        .accessibilityLabel(L10n.t("Open the website"))
    }

    private var appearanceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                formRow(L10n.t("Theme")) {
                    AetherSelectionMenu(L10n.t("Theme"), selection: $preferences.appTheme,
                                        options: AppTheme.allCases,
                                        identifier: "account.theme", title: \.title)
                }
                formRow(L10n.t("Language")) {
                    AetherSelectionMenu(L10n.t("Language"), selection: $preferences.language,
                                        options: [.system, .english, .russian, .simplifiedChinese],
                                        identifier: "account.language", title: \.title)
                }
            }
            Text(preferences.appTheme.explanation)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var widgetControls: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                formRow(L10n.t("Screen edge")) {
                    AetherSelectionMenu(L10n.t("Screen edge"), selection: $preferences.notchEdge,
                                        options: NotchEdge.allCases, title: \.title)
                }
                formRow(L10n.t("Size")) {
                    AetherSelectionMenu(L10n.t("Size"), selection: $preferences.notchSize,
                                        options: NotchSize.allCases, title: \.title)
                }
                formRow(L10n.t("Hover metric")) {
                    AetherSelectionMenu(L10n.t("Hover metric"), selection: $preferences.hoverStatistic,
                                        options: HoverStatistic.allCases,
                                        identifier: "widget.metric", title: \.title)
                }
                formRow(L10n.t("Visibility")) {
                    AetherSelectionMenu(L10n.t("Visibility"), selection: $preferences.notchVisibility,
                                        options: NotchVisibility.allCases, title: \.title)
                }
        }
    }

    private var performanceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer()
                Button(L10n.t("Refresh")) { Task { await performance.refresh(forceCatalog: true) } }
                    .buttonStyle(SettingsButtonStyle(dashboard: true))
                    .controlSize(.small)
                    .disabled(performance.isRefreshing)
            }
            if performance.catalogFailed {
                Text(L10n.t("Could not load server performance.")).foregroundStyle(.secondary)
            } else if performance.models.isEmpty {
                Text(L10n.t("Loading server performance…")).foregroundStyle(.secondary)
            }
            ForEach(performance.models) { model in
                HStack {
                    Toggle(model.displayName, isOn: Binding(
                        get: { performance.selectedIDs.contains(model.id) },
                        set: {
                            performance.setSelected(model.id, enabled: $0)
                            Task { await performance.refresh() }
                        }
                    ))
                    .toggleStyle(AetherCheckboxStyle())
                    .accessibilityIdentifier("performance.model." + model.id)
                    Spacer(minLength: 8)
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        HStack(spacing: 4) {
                            Text(performance.isStale(model.id) ? "— tok/s" : performance.speedText(for: model.id))
                                .monospacedDigit().foregroundStyle(.secondary)
                            if performance.isStale(model.id) {
                                Image(systemName: "exclamationmark.triangle")
                                    .help(L10n.t("Reading is stale; check its date."))
                            }
                        }
                    }
                }
            }
            ForEach(performance.missingSelectedIDs, id: \.self) { id in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(id).font(.caption.monospaced())
                        Text(L10n.t("No longer in the public model catalog")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.t("Remove from widget")) { performance.setSelected(id, enabled: false) }
                        .buttonStyle(SettingsButtonStyle(dashboard: true))
                }
            }
        }
    }

    private func formRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
                .gridColumnAlignment(.leading)
            control().labelsHidden()
                .frame(maxWidth: .infinity)
                .gridColumnAlignment(.trailing)
        }
    }

    private var layoutEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.t("Customize window")).font(.headline)
                Spacer()
                Button(L10n.t("Done")) { isCustomizing = false }
                    .buttonStyle(SettingsButtonStyle(kind: .prominent, dashboard: true))
                    .controlSize(.small)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if auth.account != nil {
                        accountSection
                        Divider()
                    }
                    Button {
                        preferences.accountWindowLayout = AccountWindowLayout()
                    } label: {
                        Label(L10n.t("Reset window layout"), systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(SettingsButtonStyle(dashboard: true))
                    .controlSize(.regular)
                    .accessibilityLabel(L10n.t("Reset window layout"))
                    .help(L10n.t("Reset window layout"))
                    .accessibilityIdentifier("layout.reset")
                    Label(L10n.t("Widget and language"), systemImage: "slider.horizontal.3")
                        .font(.subheadline.bold())
                    Button {
                        isCustomizing = false
                        editingInformer = true
                    } label: {
                        Label(L10n.t("Menu bar"), systemImage: "menubar.rectangle")
                    }
                    appearanceControls
                    widgetControls
                    if !layout.isVisible(.speed) {
                        DisclosureGroup(L10n.t("Model speed in hover card")) {
                            performanceControls.padding(.top, 8)
                        }
                    }
                    Divider()
                    cardLayoutControls
                }
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.top)
            .frame(maxHeight: 460)
        }
        .padding(20)
        .frame(width: 400)
        .foregroundStyle(.primary)
        .background(AccountControlPalette.panel(colorScheme))
        .presentationBackground(AccountControlPalette.panel(colorScheme))
        .buttonStyle(SettingsButtonStyle(compact: true, dashboard: true))
        .id(preferences.language)
    }

    private var cardLayoutControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                formRow(L10n.t("Card layout")) {
                    AetherSelectionMenu(L10n.t("Card layout"), selection: $preferences.accountWindowLayout.arrangement,
                                        options: AccountWindowLayout.Arrangement.allCases,
                                        identifier: "layout.arrangement", title: \.title)
                }
                formRow(L10n.t("Card spacing")) {
                    AetherSelectionMenu(L10n.t("Card spacing"), selection: $preferences.accountWindowLayout.density,
                                        options: AccountWindowLayout.Density.allCases,
                                        identifier: "layout.density", title: \.title)
                }
            }
            Text(L10n.t("Widen the window for more columns. Narrow windows stack cards automatically."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text(L10n.t("Card order and visibility")).font(.subheadline.bold())
            let cards = layout.cards(on: tab).filter { $0 != .account || auth.account == nil }
            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                HStack(spacing: 8) {
                    Toggle(card.title, isOn: Binding(
                        get: { layout.isVisible(card) },
                        set: { preferences.accountWindowLayout.setVisible($0, for: card) }
                    ))
                    .toggleStyle(AetherCheckboxStyle())
                    .accessibilityIdentifier("layout.visible.\(card.rawValue)")
                    Spacer(minLength: 8)
                    Button {
                        preferences.accountWindowLayout.move(card, by: -1)
                    } label: { Image(systemName: "arrow.up") }
                    .disabled(index == 0)
                    .accessibilityLabel(L10n.t("Move \(card.title) up"))
                    .accessibilityIdentifier("layout.move.\(card.rawValue).up")
                    Button {
                        preferences.accountWindowLayout.move(card, by: 1)
                    } label: { Image(systemName: "arrow.down") }
                    .disabled(index == cards.count - 1)
                    .accessibilityLabel(L10n.t("Move \(card.title) down"))
                    .accessibilityIdentifier("layout.move.\(card.rawValue).down")
                }
            }
        }
    }
}
