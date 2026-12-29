import Foundation
import SwiftUI

enum DashboardTab: CaseIterable {
    case account, statistics
    var title: String { self == .account ? L10n.t("Account") : L10n.t("Statistics") }
}

/// Presentation only: hiding a card does not change the account or stop polling.
struct AccountWindowLayout: Codable, Equatable {
    enum Density: String, Codable {
        case comfortable, compact
        var spacing: CGFloat { self == .compact ? 12 : 18 }
        var padding: CGFloat { self == .compact ? 14 : 20 }
    }

    enum Card: String, Codable, CaseIterable, Identifiable {
        case account, balance, apiKeys
        case updates, speed, models
        case summary, trend, modelCosts, tokenCounts, forecast, keyCosts

        var tab: DashboardTab {
            switch self {
            case .account, .balance, .apiKeys, .updates, .speed, .models: .account
            default: .statistics
            }
        }
        var id: String { rawValue }
        var title: String {
            switch self {
            case .account: return L10n.t("Account")
            case .balance: return L10n.t("Balance")
            case .apiKeys: return L10n.t("API keys")
            case .updates: return L10n.t("App updates")
            case .speed: return L10n.t("Model speed in hover card")
            case .models: return L10n.t("Model context windows")
            case .summary: return L10n.t("Period summary")
            case .trend: return L10n.t("Daily spending")
            case .modelCosts: return L10n.t("Spending by model")
            case .tokenCounts: return L10n.t("Token usage")
            case .forecast: return L10n.t("Days remaining")
            case .keyCosts: return L10n.t("Spending by API key")
            }
        }
        var symbol: String {
            switch self {
            case .account: return "person.crop.circle"
            case .balance: return "creditcard"
            case .apiKeys: return "key.horizontal"
            case .updates: return "arrow.triangle.2.circlepath"
            case .speed: return "speedometer"
            case .models: return "square.stack.3d.up"
            case .summary: return "sum"
            case .trend: return "chart.bar.fill"
            case .modelCosts: return "cpu"
            case .tokenCounts: return "number"
            case .forecast: return "calendar.badge.clock"
            case .keyCosts: return "key"
            }
        }
    }

    var density: Density = .comfortable
    private var order: [Card] = Card.allCases
    private var hidden: Set<Card> = []

    private enum CodingKeys: String, CodingKey { case density, order, hidden }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        density = try values.decode(Density.self, forKey: .density)
        // Older builds stored "appearance" in both lists. Retire that card
        // without discarding the saved order or visibility of the others.
        order = try values.decode([String].self, forKey: .order).compactMap(Card.init(rawValue:))
        hidden = try Set(values.decode([String].self, forKey: .hidden).compactMap(Card.init(rawValue:)))
    }

    /// A saved order must never create duplicate SwiftUI identities or lose a
    /// newly introduced card. Hidden cards keep their place when shown again.
    var orderedCards: [Card] {
        var seen = Set<Card>()
        return (order + Card.allCases).filter { seen.insert($0).inserted }
    }
    var visibleCards: [Card] { orderedCards.filter(isVisible) }
    func cards(on tab: DashboardTab) -> [Card] { orderedCards.filter { $0.tab == tab } }
    func isVisible(_ card: Card) -> Bool { !hidden.contains(card) }

    mutating func setVisible(_ visible: Bool, for card: Card) {
        if visible { hidden.remove(card) } else { hidden.insert(card) }
    }

    mutating func move(_ card: Card, by offset: Int) {
        var cards = cards(on: card.tab)
        guard let index = cards.firstIndex(of: card),
              cards.indices.contains(index + offset) else { return }
        cards.swapAt(index, index + offset)
        order = cards + orderedCards.filter { $0.tab != card.tab }
    }

}
