import AppKit
import SwiftUI

struct WikiVibeAccountView: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var preferences: Preferences
    @ObservedObject var performance: WikiVibePerformanceStore
    @ObservedObject private var updater: Updater
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var keys: WikiVibeKeysController
    @State private var browserOpenFailed = false
    private let panel: InformerPanelContext

    @MainActor
    init(auth: WikiVibeAuthCoordinator, preferences: Preferences, performance: WikiVibePerformanceStore,
         keys: WikiVibeKeysController? = nil, updater: Updater, panel: InformerPanelContext) {
        self.panel = panel
        self.auth = auth
        self.preferences = preferences
        self.performance = performance
        _keys = StateObject(wrappedValue: keys ?? WikiVibeKeysController())
        self.updater = updater
    }

    private var layout: AccountWindowLayout { preferences.accountWindowLayout }
    private var tab: DashboardTab { preferences.dashboardTab }
    var body: some View {
        InformerPanel(context: panel, auth: auth, readings: panel.readings) { selection in
            panelContent(selection)
        }
        .id(preferences.language)
        .onChange(of: auth.account?.id) { keys.clear() }
        .onDisappear { keys.clear() }
    }

    @ViewBuilder
    private func panelContent(_ selection: InformerTab) -> some View {
        switch selection {
        case .widget:
            WidgetPreview(preferences: preferences, readings: panel.readings)
            widgetControls.padding(12).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
            Toggle(L10n.t("Open account tab at launch"), isOn: $preferences.informer.openAtLaunch)
                .toggleStyle(WikiVibeSwitch())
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
            performanceControls.padding(12).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
        case .statistics:
            if let account = auth.account {
                let cards = layout.visibleCards.filter { $0.tab == .statistics }
                if cards.isEmpty {
                    Button(L10n.t("Customize cards")) {
                        preferences.dashboardTab = .statistics
                        panel.readings.selection = .appearance
                    }
                } else {
                    UsageDashboard(auth: auth, keys: keys, cards: cards, spacing: layout.density.spacing) { card, content in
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
            if let account = auth.account {
                let cards = layout.visibleCards.filter {
                    $0.tab == .account && $0 != .account && ($0 != .models || !keys.models.isEmpty)
                }
                VStack(alignment: .leading, spacing: layout.density.spacing) {
                    ForEach(cards) { card in cardView(card) { accountContent(card) } }
                }
                .task(id: account.id) {
                    if cards.contains(.apiKeys), !keys.hasLoaded { await keys.load(auth: auth) }
                }
            }
        case .appearance:
            appearanceControls
            WikiVibeSegments(selection: $preferences.dashboardTab, options: DashboardTab.allCases, title: \.title)
                .accessibilityLabel(L10n.t("Customize cards"))
            cardLayoutControls
            Button(L10n.t("Reset window layout")) { preferences.accountWindowLayout = AccountWindowLayout() }
        case .updates:
            WikiVibeUpdatesView(updater: updater)
        }
    }

    @ViewBuilder
    private func accountContent(_ card: AccountWindowLayout.Card) -> some View {
        switch card {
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
        let accent = AccountControlPalette.accent
        return VStack(alignment: .leading, spacing: layout.density.spacing) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 7) {
                    Image(systemName: section.symbol).font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white).frame(width: 24, height: 24)
                        .background(.black, in: RoundedRectangle(cornerRadius: 7)).accessibilityHidden(true)
                    Text(section.title).font(.headline)
                }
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
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(AccountControlPalette.surface(colorScheme))
        }
        .overlay(alignment: .topLeading) {
            Capsule(style: .continuous)
                .fill(accent.gradient)
                .frame(width: 46, height: 3)
                .padding(.leading, layout.density.padding)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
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
            Text(InformerTab.appearance.title).font(.title3.bold())
            WikiVibeSegments(selection: $preferences.appTheme, options: AppTheme.allCases, title: \.title)
                .accessibilityLabel(L10n.t("Theme"))
            .accessibilityIdentifier("account.theme")
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                formRow(L10n.t("Language")) {
                    AetherSelectionMenu(L10n.t("Language"), selection: $preferences.language,
                                        options: [.system, .english, .russian, .simplifiedChinese],
                                        identifier: "account.language", title: \.title)
                }
            }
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

    private var cardLayoutControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(L10n.t("Compact spacing"), isOn: Binding(
                get: { layout.density == .compact },
                set: { preferences.accountWindowLayout.density = $0 ? .compact : .comfortable }
            )).toggleStyle(WikiVibeSwitch()).accessibilityIdentifier("layout.density")
            Divider()
            Text(L10n.t("Card order and visibility")).font(.subheadline.bold())
            let cards = layout.cards(on: tab).filter { $0 != .account }
            LazyVStack(spacing: 6) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                    cardControl(card, index: index, count: cards.count)
                }
            }
        }
    }

    private func cardControl(_ card: AccountWindowLayout.Card, index: Int, count: Int) -> some View {
        HStack(spacing: 5) {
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
            .disabled(index == count - 1)
            .accessibilityLabel(L10n.t("Move \(card.title) down"))
            .accessibilityIdentifier("layout.move.\(card.rawValue).down")
        }
        .buttonStyle(.plain).padding(.trailing, 8).frame(maxWidth: .infinity, minHeight: 36)
    }
}
