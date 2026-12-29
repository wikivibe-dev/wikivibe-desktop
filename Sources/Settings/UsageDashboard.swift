import Charts
import SwiftUI

// A settings window can be ordered out without removing its SwiftUI hierarchy.
final class ReportVisibilityView: NSView {
    var visibilityChanged: (Bool) -> Void = { _ in }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(updateVisibility),
                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updateVisibility()
    }

    @objc private func updateVisibility() {
        let visible = window?.occlusionState.contains(.visible) == true
        DispatchQueue.main.async { [weak self] in self?.visibilityChanged(visible) }
    }
}

private struct ReportVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> ReportVisibilityView {
        let view = ReportVisibilityView()
        view.visibilityChanged = { visible = $0 }
        return view
    }

    func updateNSView(_ view: ReportVisibilityView, context: Context) {}
}

private struct UsageQuery: Equatable {
    let period: UsagePeriod
    let cards: Set<AccountWindowLayout.Card>
    let revision: Int
}

struct UsageReport {
    var totals: UsageTotals?
    var days: [UsageDay]?
    var models: [UsageModelCost]?
    var previousWeek: Double?

    var costPerRequest: Double? {
        guard let cost = totals?.actualCost, let requests = totals?.requests, requests > 0 else { return nil }
        return cost / Double(requests)
    }
}

struct UsageDashboard<Panel: View>: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var keys: WikiVibeKeysController
    let cards: [AccountWindowLayout.Card]
    let spacing: CGFloat
    let panel: (AccountWindowLayout.Card, UsagePanel) -> Panel

    @State private var preset: UsagePeriod.Preset = .week
    @State private var start = Calendar.current.date(byAdding: .day, value: -6, to: Date())!
    @State private var end = Date()
    @State private var revision = 0
    @State private var visible = false
    @State private var report: UsageReport?
    @State private var displayedPeriod: UsagePeriod?

    private var period: UsagePeriod {
        switch preset {
        case .today: .recent(1)
        case .week: .recent(7)
        case .month: .recent(30)
        case .custom: UsagePeriod(start: start, end: end)
        }
    }

    var body: some View {
        let query = UsageQuery(period: period, cards: Set(cards), revision: revision)
        VStack(alignment: .leading, spacing: spacing) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { periodPicker; dateControls; Spacer(); refresh }
                VStack(alignment: .leading, spacing: 10) {
                    HStack { periodPicker; Spacer(); refresh }
                    dateControls
                }
            }
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(cards) { card in
                    panel(card, UsagePanel(card: card, auth: auth, keys: keys, report: report,
                                           period: query.period, revision: revision))
                }
            }
        }
        .task(id: query) { await load(query) }
        .background(ReportVisibility(visible: $visible))
        .task(id: visible) {
            guard visible else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard !Task.isCancelled else { return }
                revision += 1
            }
        }
    }

    private var periodPicker: some View {
        AetherSelectionMenu(L10n.t("Period"), selection: $preset, options: UsagePeriod.Preset.allCases,
                            identifier: "usage.period", title: \.title)
            .frame(width: 164)
    }

    @ViewBuilder private var dateControls: some View {
        if preset == .custom {
            HStack {
                DatePicker(L10n.t("From"), selection: $start, in: ...end, displayedComponents: .date)
                DatePicker(L10n.t("To"), selection: $end, in: start...max(start, Date()), displayedComponents: .date)
            }
            .fixedSize()
        } else {
            Text(period.from == period.to ? period.from : period.from + " – " + period.to)
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
    }

    private var refresh: some View {
        Button { revision += 1 } label: { Label(L10n.t("Refresh"), systemImage: "arrow.clockwise") }
            .controlSize(.small).accessibilityIdentifier("usage.refresh")
    }

    private func load(_ query: UsageQuery) async {
        if displayedPeriod != query.period { report = nil }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let range = query.period
        let week = UsagePeriod.previousWeek()
        async let totals = query.cards.isDisjoint(with: [.summary, .tokenCounts]) ? nil :
            try? auth.usageTotals(from: range.from, to: range.to, timeZone: range.timeZone)
        async let trend = query.cards.contains(.trend) ? try? auth.usageTrend(from: range.from, to: range.to, timeZone: range.timeZone) : nil
        async let models = query.cards.contains(.modelCosts) ? try? auth.usageModels(from: range.from, to: range.to, timeZone: range.timeZone) : nil
        async let baseline = query.cards.contains(.forecast) ? try? auth.usageTotals(from: week.from, to: week.to, timeZone: week.timeZone) : nil
        let result = await UsageReport(totals: totals, days: trend?.sorted { $0.date < $1.date },
                                       models: models?.sorted { $0.actualCost > $1.actualCost },
                                       previousWeek: baseline?.actualCost)
        guard !Task.isCancelled else { return }
        displayedPeriod = query.period
        report = result
    }
}

struct UsagePanel: View {
    let card: AccountWindowLayout.Card
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var keys: WikiVibeKeysController
    let report: UsageReport?
    let period: UsagePeriod
    let revision: Int

    private func money(_ value: Double?) -> String { auth.wallet?.spendingText(value) ?? "—" }

    @ViewBuilder var body: some View {
        if card == .keyCosts {
            KeySpending(auth: auth, keys: keys, period: period, revision: revision)
        } else if let report {
            switch card {
            case .summary:
                Text(money(report.totals?.actualCost)).font(.largeTitle.bold()).monospacedDigit()
                number(L10n.t("Requests"), report.totals?.requests)
                number(L10n.t("Tokens"), report.totals?.tokens)
                LabeledContent(L10n.t("Average per request"), value: average(report.costPerRequest))
            case .trend:
                if let days = report.days, !days.isEmpty {
                    DailyChart(days: days, wallet: auth.wallet)
                } else { empty(report.days == nil) }
            case .modelCosts:
                if let models = report.models, let first = models.first {
                    ForEach(models.indices, id: \.self) { index in
                        let row = models[index]
                        VStack(alignment: .leading, spacing: 5) {
                            LabeledContent { Text(money(row.actualCost)).monospacedDigit() } label: {
                                Text(row.model).lineLimit(1).truncationMode(.middle).help(row.model)
                            }
                            if first.actualCost > 0 {
                                ProgressView(value: max(0, row.actualCost), total: first.actualCost).tint(AccountControlPalette.accent)
                            }
                        }
                    }
                } else { empty(report.models == nil) }
            case .tokenCounts:
                number(L10n.t("Input tokens"), report.totals?.inputTokens)
                number(L10n.t("Output tokens"), report.totals?.outputTokens)
                number(L10n.t("Cache reads"), report.totals?.cacheReadTokens)
                number(L10n.t("Cache writes"), report.totals?.cacheWriteTokens)
            case .forecast:
                let remaining = auth.wallet.flatMap { HoverStatistic.days(balance: $0.regular, weeklyCost: report.previousWeek) }
                Text(remaining ?? "—").font(.largeTitle.bold()).monospacedDigit()
                Text(L10n.t("Based on regular balance and average spending over the previous 7 full days."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            default: EmptyView()
            }
        } else { ProgressView().controlSize(.small) }
    }

    private func average(_ cost: Double?) -> String {
        guard let cost, let wallet = auth.wallet else { return "—" }
        if cost > 0 && cost < 0.000001 { return money(cost) }
        let value = cost.formatted(.number.precision(.fractionLength(2...6)))
        return wallet.currencySymbol.isEmpty ? value + " " + wallet.currencyName : wallet.currencySymbol + value
    }

    private func number(_ title: String, _ n: Int?) -> some View {
        LabeledContent(title, value: n?.formatted() ?? "—").monospacedDigit()
    }

    private func empty(_ unavailable: Bool) -> some View {
        Text(unavailable ? L10n.t("Statistics unavailable") : L10n.t("No activity for these dates"))
            .foregroundStyle(.secondary)
    }
}

struct DailyChart: View {
    let days: [UsageDay]
    let wallet: WikiVibeWallet?
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let point = days.first(where: { $0.date == selection }) ?? days.last {
                LabeledContent(point.date, value: wallet?.spendingText(point.actualCost) ?? "—")
                    .font(.callout.monospacedDigit())
            }
            Chart(days, id: \.date) { day in
                BarMark(x: .value(L10n.t("Date"), day.date), y: .value(L10n.t("Daily spending"), day.actualCost))
                    .foregroundStyle(day.date == selection ? AccountControlPalette.accent : Color.primary.opacity(0.48))
                    .cornerRadius(3)
            }
            .chartXSelection(value: $selection)
            .chartXAxis {
                AxisMarks(values: days.enumerated().compactMap { index, day in
                    index.isMultiple(of: max(1, (days.count + 4) / 5)) ? day.date : nil
                }) { tick in
                    AxisValueLabel { Text(String((tick.as(String.self) ?? "").suffix(5))) }
                }
            }
            .frame(height: 150)
        }
    }
}

private struct KeySpending: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var keys: WikiVibeKeysController
    let period: UsagePeriod
    let revision: Int
    @State private var costs = [Int: Double]()
    @State private var loaded = Set<Int>()
    @State private var limit = 5
    @State private var previousQuery: Query?

    private struct Query: Equatable {
        let ids: [Int]
        let period: UsagePeriod
        let revision: Int
    }

    var body: some View {
        let shown = keys.keys.prefix(limit)
        let query = Query(ids: shown.map(\.id), period: period, revision: revision)
        VStack(alignment: .leading, spacing: 12) {
            if shown.isEmpty {
                if keys.isBusy { ProgressView().controlSize(.small) }
                else { Text(keys.hasLoaded ? L10n.t("No API keys") : L10n.t("Statistics unavailable")).foregroundStyle(.secondary) }
            }
            ForEach(shown) { key in
                LabeledContent {
                    if loaded.contains(key.id) {
                        Text(auth.wallet?.spendingText(costs[key.id]) ?? "—").monospacedDigit()
                    } else { ProgressView().controlSize(.mini) }
                } label: {
                    Text(key.displayName.isEmpty ? "#\(key.id)" : key.displayName).lineLimit(1).truncationMode(.middle)
                }
            }
            if limit < keys.keys.count { Button(L10n.t("Show more")) { limit += 5 } }
        }
        .task(id: query) {
            if previousQuery?.period != query.period || previousQuery?.revision != query.revision {
                costs = [:]
                loaded = []
            }
            previousQuery = query
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            for id in query.ids where !loaded.contains(id) {
                let total = try? await auth.usageTotals(from: period.from, to: period.to, timeZone: period.timeZone, keyID: id)
                guard !Task.isCancelled else { return }
                costs[id] = total?.actualCost
                loaded.insert(id)
            }
        }
    }
}
