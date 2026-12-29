import XCTest
@testable import Codenotch

final class AccountWindowLayoutTests: XCTestCase {
    func testLegacyWidgetCardIsRemovedWithoutResettingLayout() throws {
        let saved = Data("""
        {"arrangement":"horizontal","density":"compact",
         "order":["apiKeys","appearance","balance","account"],"hidden":["appearance","balance"]}
        """.utf8)

        var layout = try JSONDecoder().decode(AccountWindowLayout.self, from: saved)
        XCTAssertEqual(layout.density, .compact)
        XCTAssertEqual(Array(layout.orderedCards.prefix(3)), [.apiKeys, .balance, .account])
        XCTAssertFalse(layout.isVisible(.balance))
        XCTAssertTrue(layout.isVisible(.updates))

        layout.move(.account, by: -1)
        let persisted = try JSONDecoder().decode(AccountWindowLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(Array(persisted.orderedCards.prefix(3)), [.apiKeys, .account, .balance])
        XCTAssertEqual(persisted.visibleCards, layout.visibleCards)
    }

    func testHideAndRestoreCardsAcrossTabs() throws {
        var layout = AccountWindowLayout()
        for tab in DashboardTab.allCases {
            for card in layout.cards(on: tab) { layout.setVisible(false, for: card) }
        }
        layout = try JSONDecoder().decode(AccountWindowLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertTrue(layout.visibleCards.isEmpty)
        layout.setVisible(true, for: .balance)
        layout.setVisible(true, for: .forecast)
        layout.setVisible(true, for: .updates)
        XCTAssertEqual(Set(layout.visibleCards), [.balance, .forecast, .updates])
    }
}
