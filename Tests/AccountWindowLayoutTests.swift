import XCTest
@testable import Codenotch

final class AccountWindowLayoutTests: XCTestCase {
    func testLegacyWidgetCardIsRemovedWithoutResettingLayout() throws {
        let saved = Data("""
        {"arrangement":"horizontal","density":"compact",
         "order":["apiKeys","appearance","balance","account"],"hidden":["appearance","balance"]}
        """.utf8)

        var layout = try JSONDecoder().decode(AccountWindowLayout.self, from: saved)
        XCTAssertEqual(layout.arrangement, .horizontal)
        XCTAssertEqual(layout.density, .compact)
        XCTAssertEqual(Array(layout.orderedCards.prefix(3)), [.apiKeys, .balance, .account])
        XCTAssertFalse(layout.isVisible(.balance))
        XCTAssertTrue(layout.isVisible(.updates))

        layout.move(.account, by: -1)
        let persisted = try JSONDecoder().decode(AccountWindowLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(Array(persisted.orderedCards.prefix(3)), [.apiKeys, .account, .balance])
        XCTAssertEqual(persisted.visibleCards, layout.visibleCards)
    }

    func testResizeThroughFiveColumnsThenHideAndRestore() throws {
        var layout = AccountWindowLayout()
        for width in [380, 750, 1100, 1500, 1900, 3000, 1500, 1100, 750, 380] {
            let expected = [380: 1, 750: 2, 1100: 3, 1500: 4, 1900: 5, 3000: 5][width]
            XCTAssertEqual(layout.columnCount(availableWidth: CGFloat(width), sectionCount: 6), expected)
        }
        for tab in DashboardTab.allCases {
            for card in layout.cards(on: tab) { layout.setVisible(false, for: card) }
        }
        layout = try JSONDecoder().decode(AccountWindowLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertTrue(layout.visibleCards.isEmpty)
        layout.setVisible(true, for: .balance)
        layout.setVisible(true, for: .forecast)
        layout.setVisible(true, for: .updates)
        XCTAssertEqual(layout.columnCount(availableWidth: 2500), 2)
        layout.arrangement = .vertical
        XCTAssertEqual(layout.columnCount(availableWidth: 2500), 1)
        layout.arrangement = .horizontal
        XCTAssertEqual(layout.columnCount(availableWidth: 1680, sectionCount: 5), 5)
    }
}
