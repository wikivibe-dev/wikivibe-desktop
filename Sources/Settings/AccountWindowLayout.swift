import Foundation
import SwiftUI

enum DashboardTab: CaseIterable {
    case account, statistics
    var title: String { self == .account ? L10n.t("Account") : L10n.t("Statistics") }
}

/// Presentation only: hiding a card does not change the account or stop polling.
struct AccountWindowLayout: Codable, Equatable {
    enum Arrangement: String, Codable, CaseIterable, Identifiable {
        case automatic, vertical, horizontal
        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: return L10n.t("Adaptive grid")
            case .vertical: return L10n.t("Vertical cards")
            case .horizontal: return L10n.t("Horizontal cards")
            }
        }
    }

    enum Density: String, Codable, CaseIterable, Identifiable {
        case comfortable, compact
        var id: String { rawValue }
        var title: String {
            switch self {
            case .comfortable: return L10n.t("Comfortable spacing")
            case .compact: return L10n.t("Compact spacing")
            }
        }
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

    var arrangement: Arrangement = .automatic
    var density: Density = .comfortable
    private var order: [Card] = Card.allCases
    private var hidden: Set<Card> = []

    private enum CodingKeys: String, CodingKey { case arrangement, density, order, hidden }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        arrangement = try values.decode(Arrangement.self, forKey: .arrangement)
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

    /// Horizontal mode prioritizes density; automatic leaves more room for text.
    func columnCount(availableWidth: CGFloat, sectionCount: Int? = nil) -> Int {
        guard arrangement != .vertical else { return 1 }
        let minimum: CGFloat = arrangement == .horizontal ? 320 : 352
        let capacity = max(1, Int((availableWidth + density.spacing) / (minimum + density.spacing)))
        return min(capacity, 5, max(1, sectionCount ?? visibleCards.filter { $0.tab == .account }.count))
    }
}

/// Cards keep stable SwiftUI identities while moving into the shortest column.
/// Measuring their actual height avoids blank grid rows when a model list grows.
struct AccountCardLayout: Layout {
    let columns: Int
    let spacing: CGFloat

    struct Cache {
        var width: CGFloat = .nan
        var frames: [CGRect] = []
        var columnHeights: [CGFloat] = []
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = .nan
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = max(0, proposal.width ?? 320)
        measure(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.width != bounds.width {
            measure(width: bounds.width, subviews: subviews, cache: &cache)
        }
        for (index, view) in subviews.enumerated() {
            let frame = cache.frames[index]
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func measure(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        let count = max(1, columns)
        let columnWidth = max(0, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        if cache.frames.count != subviews.count {
            cache.frames = Array(repeating: .zero, count: subviews.count)
        }
        if cache.columnHeights.count != count {
            cache.columnHeights = Array(repeating: 0, count: count)
        } else {
            for column in cache.columnHeights.indices { cache.columnHeights[column] = 0 }
        }
        cache.width = width
        cache.height = 0
        for (index, view) in subviews.enumerated() {
            var column = 0
            for candidate in 1..<count where cache.columnHeights[candidate] < cache.columnHeights[column] {
                column = candidate
            }
            let size = view.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            let frame = CGRect(x: CGFloat(column) * (columnWidth + spacing),
                               y: cache.columnHeights[column], width: columnWidth, height: size.height)
            cache.frames[index] = frame
            cache.columnHeights[column] = frame.maxY + spacing
            cache.height = max(cache.height, frame.maxY)
        }
    }
}
