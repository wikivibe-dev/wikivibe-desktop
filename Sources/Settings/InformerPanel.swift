import Combine
import SwiftUI

enum InformerTab: String, CaseIterable, Identifiable {
    case widget, informer, speed, statistics, agents, account, appearance, updates
    static let toolbar: [Self] = [.widget, .informer, .speed, .statistics, .agents, .account, .appearance]
    var id: String { rawValue }

    var title: String {
        switch self {
        case .widget: L10n.t("Widget")
        case .informer: L10n.t("Informer")
        case .speed: L10n.t("Speed")
        case .statistics: L10n.t("Statistics")
        case .agents: L10n.t("Agents")
        case .account: L10n.t("Account")
        case .appearance: L10n.t("Appearance")
        case .updates: L10n.t("Updates")
        }
    }

    var icon: (symbol: String, color: Color) {
        switch self {
        case .widget: ("rectangle.split.2x1", .blue)
        case .informer: ("menubar.rectangle", .gray)
        case .speed: ("speedometer", .teal)
        case .statistics: ("chart.xyaxis.line", .purple)
        case .agents: ("chevron.left.forwardslash.chevron.right", .indigo)
        case .account: ("person", .blue)
        case .appearance: ("slider.horizontal.3", .gray)
        case .updates: ("arrow.down.circle", .blue)
        }
    }

    func matches(_ query: String) -> Bool {
        if query.isEmpty || title.localizedCaseInsensitiveContains(query) { return true }
        let terms: [String]
        switch self {
        case .agents: terms = WikiVibeAgent.allCases.map(\.title) + [L10n.t("API key"), "API"]
        case .widget: terms = [L10n.t("Size"), L10n.t("Visibility"), L10n.t("Screen edge"), L10n.t("Hover metric")]
        case .informer: terms = [L10n.t("Font size"), L10n.t("Menu bar")] + InformerMetric.allCases.map(\.title)
        case .speed: terms = ["TPS", L10n.t("Model speed (TPS)")]
        case .appearance: terms = [L10n.t("Theme"), L10n.t("Language"), L10n.t("Card layout")]
        case .account: terms = [L10n.t("Balance"), L10n.t("Daily check-in"), L10n.t("Sign in")]
        case .statistics: terms = [L10n.t("Spent today"), L10n.t("Total spent")]
        case .updates: terms = [L10n.t("Check for updates…")]
        }
        return terms.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct InformerPanelContext {
    let readings: InformerValues
    let size: CGSize
    let close: () -> Void
    let refresh: () -> Void
    let topUp: () -> Void
}

struct InformerPanel<Content: View>: View {
    let context: InformerPanelContext
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var readings: InformerValues
    @ViewBuilder let content: (InformerTab) -> Content
    @State private var searching = false
    @State private var query = ""
    @FocusState private var focused: Bool

    private func select(_ tab: InformerTab) {
        readings.selection = tab
        searching = false
        query = ""
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                WikiVibeLogo(size: 22)
                Text("WikiVibe").font(.headline)
                Spacer()
                Button {
                    searching.toggle()
                    query = ""
                } label: { Label("⌘ K", systemImage: "magnifyingglass") }
                .keyboardShortcut("k").accessibilityLabel(L10n.t("Search settings"))
                Button(action: context.close) { Image(systemName: "xmark") }
                    .accessibilityLabel(L10n.t("Close"))
            }
            .buttonStyle(.plain).padding(12)
            Divider()
            HStack {
                Button(auth.wallet?.regularText ?? "—") { select(.account) }
                    .font(.title3.bold()).monospacedDigit().buttonStyle(.plain)
                Button(L10n.t("Top up"), action: context.topUp).buttonStyle(.borderedProminent)
                Spacer(minLength: 4)
                Link(destination: CheckIn.page) {
                    HStack(spacing: 5) {
                        Image(nsImage: CheckInIcon.calendar)
                        Text(L10n.t("Check-in") + " · " + auth.checkIn.statusText)
                    }
                }.help(L10n.t("Daily check-in"))
            }
            .lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            HStack(spacing: 2) {
                ForEach(InformerTab.toolbar) { tab in
                    let selected = readings.selection == tab && !searching
                    Button { select(tab) } label: {
                        VStack(spacing: 4) {
                            Image(systemName: tab.icon.symbol).foregroundStyle(.white)
                                .frame(width: 25, height: 25).background(tab.icon.color.gradient, in: RoundedRectangle(cornerRadius: 7))
                            Text(tab.title).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.78)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                        .background(Color.accentColor.opacity(selected ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("informer.tab." + tab.id)
                }
            }.padding(6)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if searching {
                        let matches = InformerTab.allCases.filter { $0.matches(query) }
                        TextField(L10n.t("Search settings"), text: $query)
                            .focused($focused).onAppear { focused = true }
                            .onSubmit { if let first = matches.first { select(first) } }
                        ForEach(matches) { tab in
                            Button { select(tab) } label: { Label(tab.title, systemImage: tab.icon.symbol) }
                        }
                    } else {
                        content(readings.selection)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .id(searching ? "search" : readings.selection.id)
            Divider()
            HStack(spacing: 12) {
                Button { select(.account) } label: {
                    Text(L10n.t("Open account")).frame(minWidth: 102, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .keyboardShortcut(",").accessibilityIdentifier("informer.openAccount")
                Spacer()
                Button(action: context.refresh) { Label(L10n.t("Refresh"), systemImage: "arrow.clockwise") }
                Button(L10n.t("Updates")) { select(.updates) }
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .keyboardShortcut("q").help(L10n.t("Quit WikiVibe")).accessibilityLabel(L10n.t("Quit WikiVibe"))
            }.font(.callout).buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(width: context.size.width, height: context.size.height)
        .onReceive(readings.$selection.dropFirst()) { _ in searching = false }
        .onExitCommand { if searching { searching = false } else { context.close() } }
    }
}

struct WidgetPreview: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var readings: InformerValues
    @State private var hovering = false

    private var alignment: Alignment {
        switch preferences.notchEdge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("WikiVibe").bold()
                Spacer()
                Image("MenuBarIcon").resizable().frame(width: 12, height: 12)
                Text(preferences.informer.metrics.compactMap { readings.values[$0] }.joined(separator: " · "))
                    .lineLimit(1).monospacedDigit()
            }.font(.caption).padding(5).background(.regularMaterial)
            LinearGradient(colors: [.indigo, .orange.opacity(0.6), .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(alignment: alignment) {
                    if preferences.notchVisibility != .hidden {
                        let folded = preferences.notchVisibility == .onHover && !hovering
                        HStack(spacing: 4) {
                            WikiVibeLogo(size: 15)
                            Text(readings.values[.balance] ?? "—").monospacedDigit()
                        }.padding(6).foregroundStyle(.white).opacity(folded ? 0 : 1)
                        .frame(width: folded ? 45 : nil, height: folded ? 6 : nil)
                        .background(.black, in: Capsule()).scaleEffect(preferences.notchScale, anchor: .center)
                    }
                }
        }.frame(height: 112).clipShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
    }
}
