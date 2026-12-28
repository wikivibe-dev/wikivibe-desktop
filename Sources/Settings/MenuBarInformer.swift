import SwiftUI

enum CheckInIcon {
    static let calendar: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            NSColor.labelColor.set()
            let outline = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 13, height: 12), xRadius: 2, yRadius: 2)
            outline.lineWidth = 1.5
            outline.lineCapStyle = .round
            for x in [5, 11] {
                outline.move(to: NSPoint(x: x, y: 12))
                outline.line(to: NSPoint(x: x, y: 15))
            }
            outline.move(to: NSPoint(x: 2, y: 10))
            outline.line(to: NSPoint(x: 14, y: 10))
            outline.stroke()
            NSBezierPath(ovalIn: NSRect(x: 6.25, y: 4, width: 3.5, height: 3.5)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

enum InformerMetric: String, Codable, CaseIterable, Identifiable {
    case balance, rewards, bonus, spent, month, requests, tokens, forecast, speed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .balance: L10n.t("Balance")
        case .rewards: L10n.t("Check-in rewards")
        case .bonus: L10n.t("Bonus")
        case .spent: HoverStatistic.spent.title
        case .month: HoverStatistic.month.title
        case .requests: HoverStatistic.requests.title
        case .tokens: HoverStatistic.tokens.title
        case .forecast: HoverStatistic.forecast.title
        case .speed: L10n.t("Model speed (TPS)")
        }
    }
}

struct MenuBarInformer: Codable, Equatable {
    var metrics: [InformerMetric] = []
    var compact = true
    var openAtLaunch = true
    var modelID: String?
    var lastVisible: NotchVisibility.RawValue = NotchVisibility.onHover.rawValue
    // Optional so Preview 34 preferences decode without resetting the selection.
    var showLabels: Bool?
    var fontSize: Int?
    var points: Int { min(16, max(10, fontSize ?? 13)) }

    mutating func toggle(_ metric: InformerMetric) {
        if let index = metrics.firstIndex(of: metric) { metrics.remove(at: index) }
        else { metrics.append(metric) }
    }

    var needsSummary: Bool { metrics.contains { [.spent, .requests, .tokens].contains($0) } }

    func model(in selected: [String]) -> String? {
        if let modelID, selected.contains(modelID) { return modelID }
        return selected.first
    }

    func readings(wallet: WikiVibeWallet?, spending: AccountSpending?, month: Double?, week: Double?,
                  speed: String?, checkIn: CheckIn = CheckIn()) -> [(label: String, value: String)] {
        func count(_ value: Int?) -> String? {
            guard let value else { return nil }
            return compact ? value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) : value.formatted()
        }
        func suffix(_ unit: String) -> String { showLabels == false ? "" : unit }
        return metrics.map { metric in
            let value: String?
            switch metric {
            case .balance: value = wallet?.regularText
            case .rewards: value = wallet?.spendingText(checkIn.total)
            case .bonus: value = wallet?.visibleBonus.map { "+" + $0 }
            case .spent: value = wallet.flatMap { w in spending?.today.map { "−" + w.spendingText($0) } }
            case .month: value = wallet.flatMap { w in month.map { "−" + w.spendingText($0) + suffix(L10n.t("/mo")) } }
            case .requests: value = count(spending?.todayRequests).map { $0 + suffix(" " + L10n.t("req.")) }
            case .tokens: value = count(spending?.todayTokens).map { $0 + suffix(" " + L10n.t("tok.")) }
            case .forecast: value = wallet.flatMap { HoverStatistic.days(balance: $0.regular, weeklyCost: week) }.map { $0 + suffix(" " + L10n.t("days")) }
            case .speed: value = showLabels == false ? speed?.replacingOccurrences(of: " tok/s", with: "") : speed
            }
            return (metric.title, value ?? "—")
        }
    }
}

@MainActor
final class InformerValues: ObservableObject {
    @Published var values: [InformerMetric: String] = [:]
    @Published var selection = InformerTab.widget
}

struct InformerOptions: View {
    @Binding var info: MenuBarInformer

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(L10n.t("Compact counts"), isOn: $info.compact)
            Toggle(L10n.t("Show labels"), isOn: Binding(get: { info.showLabels ?? true }, set: { info.showLabels = $0 }))
            HStack {
                Text(L10n.t("Font size"))
                Spacer()
                Text(verbatim: String(info.points)).monospacedDigit()
                Stepper(L10n.t("Font size"), value: Binding(get: { info.points }, set: { info.fontSize = $0 }), in: 10...16)
                    .labelsHidden()
            }
            Button(L10n.t("Icon only")) { info.metrics = [] }.disabled(info.metrics.isEmpty)
        }
    }
}

struct InformerMenu: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var readings: InformerValues
    @ObservedObject var performance: WikiVibePerformanceStore
    let showBonus: Bool

    var body: some View {
        let metrics = InformerMetric.allCases.filter { $0 != .bonus || showBonus }
        VStack(alignment: .leading, spacing: 1) {
            ForEach(metrics) { metric in
                let selected = preferences.informer.metrics.contains(metric)
                Button { preferences.informer.toggle(metric) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 14)
                        Text(metric.title)
                        Spacer(minLength: 8)
                        Text(readings.values[metric] ?? "—").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("informer.metric." + metric.rawValue)
            }
            Divider().padding(.vertical, 8)
            InformerOptions(info: $preferences.informer)
            InformerModelPicker(preferences: preferences, performance: performance)
        }
    }
}

private struct InformerModelPicker: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var performance: WikiVibePerformanceStore

    var body: some View {
        if preferences.informer.metrics.contains(.speed) {
            if let current = preferences.informer.model(in: performance.selectedIDs) {
                Picker("TPS", selection: Binding(get: { current }, set: { preferences.informer.modelID = $0 })) {
                    ForEach(performance.selectedIDs, id: \.self) { id in
                        Text(performance.models.first { $0.id == id }?.displayName ?? id).tag(id)
                    }
                }
            } else {
                Text(L10n.t("Select a model in the speed card first.")).foregroundStyle(.secondary)
            }
        }
    }
}

struct InformerSettings: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var performance: WikiVibePerformanceStore
    @Environment(\.dismiss) private var dismiss
    var showBonus = false

    var body: some View {
        let selected = preferences.informer.metrics
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.t("Menu bar"), systemImage: "menubar.rectangle").font(.headline)
                Spacer()
                Button(L10n.t("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Toggle(L10n.t("Open account window at launch"), isOn: $preferences.informer.openAtLaunch)
            Toggle(L10n.t("Show widget"), isOn: Binding(
                get: { preferences.notchVisibility != .hidden },
                set: { preferences.setWidgetShown($0) }))
            Divider()
            InformerOptions(info: $preferences.informer)
            let choices = selected + InformerMetric.allCases.filter { !selected.contains($0) }
            ForEach(choices.filter { $0 != .bonus || showBonus }) { metric in
                HStack {
                    Toggle(metric.title, isOn: Binding(get: { selected.contains(metric) }, set: { enabled in
                        if enabled != selected.contains(metric) { preferences.informer.toggle(metric) }
                    }))
                    Spacer()
                    if let index = selected.firstIndex(of: metric) {
                        ForEach([-1, 1], id: \.self) { step in
                            Button { preferences.informer.metrics.swapAt(index, index + step) } label: {
                                Image(systemName: step < 0 ? "arrow.up" : "arrow.down")
                            }
                            .help(step < 0 ? L10n.t("Move earlier") : L10n.t("Move later"))
                            .disabled(!selected.indices.contains(index + step))
                        }
                    }
                }.frame(height: 22)
            }
            InformerModelPicker(preferences: preferences, performance: performance)
        }
        .padding(20).frame(width: 390)
    }
}
