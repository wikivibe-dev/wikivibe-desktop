import Foundation

/// Inclusive calendar dates in the Mac's time zone. No rolling 24-hour arithmetic.
struct UsagePeriod: Equatable {
    let from: String
    let to: String
    let timeZone: TimeZone

    enum Preset: CaseIterable {
        case today, week, month, custom
        var title: String {
            switch self {
            case .today: L10n.t("Today")
            case .week: L10n.t("7 days")
            case .month: L10n.t("30 days")
            case .custom: L10n.t("Custom dates")
            }
        }
    }

    init(start: Date, end: Date, calendar: Calendar = Calendar(identifier: .gregorian)) {
        func day(_ value: Date) -> String {
            let parts = calendar.dateComponents([.year, .month, .day], from: value)
            return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        }
        from = day(start)
        to = day(end)
        timeZone = calendar.timeZone
    }

    static func recent(_ days: Int, ending: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Self {
        let start = calendar.date(byAdding: .day, value: 1 - days, to: ending)!
        return Self(start: start, end: ending, calendar: calendar)
    }

    static func previousWeek(now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Self {
        recent(7, ending: calendar.date(byAdding: .day, value: -1, to: now)!, calendar: calendar)
    }

    static func currentMonth(now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Self {
        Self(start: calendar.dateInterval(of: .month, for: now)!.start, end: now, calendar: calendar)
    }
}

enum HoverStatistic: String, CaseIterable, Identifiable {
    case spent, month, requests, tokens, forecast, hidden
    var id: String { rawValue }
    var title: String {
        switch self {
        case .spent: L10n.t("Spent today")
        case .month: L10n.t("Spent this month")
        case .requests: L10n.t("Requests today")
        case .tokens: L10n.t("Tokens today")
        case .forecast: L10n.t("Days remaining")
        case .hidden: L10n.t("Hide metric")
        }
    }

    var usesDashboard: Bool { self == .spent || self == .requests || self == .tokens }

    static func days(balance: Double, weeklyCost: Double?) -> String? {
        guard let weeklyCost, weeklyCost > 0 else { return nil }
        let days = max(0, balance) / weeklyCost * 7
        guard days.isFinite else { return nil }
        if days > 0 && days < 1 { return "< 1" }
        return "≈ " + days.formatted(.number.precision(.fractionLength(0)))
    }

    func row(wallet: WikiVibeWallet, spending: AccountSpending?, rangeCost: Double?) -> LimitWindow? {
        let text: String?
        switch self {
        case .spent: text = spending?.today.map { wallet.spendingText($0) }
        case .month: text = rangeCost.map { wallet.spendingText($0) }
        case .requests: text = spending?.todayRequests?.formatted()
        case .tokens: text = spending?.todayTokens?.formatted()
        case .forecast: text = Self.days(balance: wallet.regular, weeklyCost: rangeCost)
        case .hidden: return nil
        }
        return text.map { LimitWindow(id: "hover." + rawValue, label: title, usedText: $0) }
    }
}

/// Driven by successful wallet polls, not a second timer. Cancel before clearing
/// the in-memory result when the owner or the selected range changes.
@MainActor
final class HoverRange {
    private var request: Task<Void, Never>?
    private var owner: Int?
    private var selection: HoverStatistic = .hidden
    private var lastRequest: ContinuousClock.Instant?
    private(set) var cost: Double?

    func update(_ metric: HoverStatistic, auth: WikiVibeAuthCoordinator, onUpdate: @escaping () -> Void) {
        let current = auth.account?.id
        if current != owner || metric != selection {
            request?.cancel()
            request = nil
            lastRequest = nil
            cost = nil
            selection = metric
            owner = current
        }
        guard current != nil, auth.wallet != nil, metric == .month || metric == .forecast else { return }
        if let lastRequest, lastRequest.duration(to: .now) < .seconds(60) { return }
        lastRequest = .now
        let period = metric == .month ? UsagePeriod.currentMonth() : .previousWeek()
        request?.cancel()
        request = Task {
            let totals = try? await auth.usageTotals(from: period.from, to: period.to, timeZone: period.timeZone)
            guard !Task.isCancelled, auth.account?.id == current else { return }
            cost = totals?.actualCost
            onUpdate()
        }
    }
}
