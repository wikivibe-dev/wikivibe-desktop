import AppKit
import SwiftUI
import XCTest
@testable import Codenotch

/// The theme is a persistence key and a pair of appearance decisions; both
/// halves are checked here, because a theme that saves but draws the wrong ink
/// is worse than no option at all.
@MainActor
final class AppThemeTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let name = "AppThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    /// `Palette.currentTheme` is process-wide and a `Preferences` write moves
    /// it. Every test here starts from the shipping default, so a test that
    /// leaves a theme behind cannot decide what a later one measures.
    override func tearDown() {
        Palette.currentTheme = .black
        super.tearDown()
    }

    func testThreeThemesHaveDistinctTitlesAndFills() {
        let titles = AppTheme.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, 3, titles.joined(separator: ", "))

        let black = NSColor(AppTheme.black.notchFill).usingColorSpace(.sRGB)!
        let gray = NSColor(AppTheme.gray.notchFill).usingColorSpace(.sRGB)!
        let white = NSColor(AppTheme.white.notchFill).usingColorSpace(.sRGB)!
        XCTAssertNotEqual(black.brightnessComponent, gray.brightnessComponent, accuracy: 0.001)
        XCTAssertGreaterThan(white.brightnessComponent, gray.brightnessComponent)
        XCTAssertGreaterThan(gray.brightnessComponent, black.brightnessComponent)
        // Cards sit a step away from the notch, so a card reads as a surface.
        XCTAssertNotEqual(AppTheme.gray.cardFill, AppTheme.gray.notchFill)
    }

    /// Black is the theme this option shipped with: it must not change a
    /// single pixel, so it defers to the surface style exactly as before.
    func testBlackDefersToTheSurfaceStyle() {
        XCTAssertNil(AppTheme.black.windowAppearance)
        // Below macOS 26 there is no glass to defer to: `glass` resolves to
        // `solid`, which is dark. On a Mac with Liquid Glass it stays nil, so
        // the system keeps deciding light or dark.
        if NotchSurfaceStyle.glassAvailable {
            XCTAssertNil(AppTheme.black.panelAppearance(style: .glass, reduceTransparency: false))
        } else {
            XCTAssertEqual(AppTheme.black.panelAppearance(style: .glass, reduceTransparency: false)?.name,
                           .darkAqua)
        }
        XCTAssertEqual(AppTheme.black.panelAppearance(style: .solid, reduceTransparency: false)?.name,
                       .darkAqua)
        XCTAssertEqual(AppTheme.black.panelAppearance(style: .glass, reduceTransparency: true)?.name,
                       .darkAqua)
    }

    /// The neutral themes pin their own appearance, whatever the surface does.
    func testNeutralThemesPinTheirAppearance() {
        XCTAssertEqual(AppTheme.gray.windowAppearance?.name, .darkAqua)
        XCTAssertEqual(AppTheme.gray.panelAppearance(style: .glass, reduceTransparency: false)?.name,
                       .darkAqua)
        XCTAssertEqual(AppTheme.white.windowAppearance?.name, .aqua)
        XCTAssertEqual(AppTheme.white.panelAppearance(style: .solid, reduceTransparency: false)?.name,
                       .aqua)
    }

    func testThemeIsPersistedAndUnknownValuesFallBackToBlack() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        let original = Palette.currentTheme
        defer { Palette.currentTheme = original }

        XCTAssertEqual(Preferences(defaults: defaults).appTheme, .black)
        for (key, title) in [("black", L10n.t("Follow system")),
                             ("white", L10n.t("Light")),
                             ("gray", L10n.t("Dark"))] {
            defaults.set(key, forKey: "appTheme")
            XCTAssertEqual(Preferences(defaults: defaults).appTheme.title, title, key)
        }

        Preferences(defaults: defaults).appTheme = .white
        XCTAssertEqual(Preferences(defaults: defaults).appTheme, .white)

        defaults.set("sepia", forKey: "appTheme")
        XCTAssertEqual(Preferences(defaults: defaults).appTheme, .black)
    }

    func testPaletteFollowsTheThemeAndRestoresTheFrameDefault() {
        let original = Palette.currentTheme
        defer { Palette.currentTheme = original }

        Palette.currentTheme = .white
        XCTAssertEqual(Palette.notch, AppTheme.white.notchFill)
        XCTAssertEqual(Palette.card, AppTheme.white.cardFill)

        Palette.currentTheme = .black
        XCTAssertEqual(Palette.notch, Color.black)
        XCTAssertEqual(Palette.card, Color.black)
    }

    /// The account window redraws on `objectWillChange`, which fires before the
    /// property is set. The palette therefore has to move in `didSet`, or a view
    /// evaluated on that notification would paint the previous theme.
    func testChangingThePreferenceMovesThePaletteImmediately() {
        let original = Palette.currentTheme
        defer { Palette.currentTheme = original }
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        let preferences = Preferences(defaults: defaults)
        preferences.appTheme = .white
        XCTAssertEqual(Palette.currentTheme, .white)
        preferences.appTheme = .gray
        XCTAssertEqual(Palette.currentTheme, .gray)
    }

    /// `@Published` publishes in `willSet`, so a subscriber that read the model
    /// back would resolve the previous theme — the reported bug: an open panel
    /// kept the old look until it was reopened.
    func testAppearanceChangesCarryTheEmittedValueNotTheStaleModel() {
        let model = NotchViewModel()
        var seen: [(AppTheme, NotchSurfaceStyle)] = []
        let subscription = NotchWindowController.appearanceChanges(of: model)
            .sink { seen.append($0) }
        defer { subscription.cancel() }

        model.appTheme = .white
        XCTAssertEqual(seen.last?.0, .white, "the new theme never reached the panel")
        XCTAssertEqual(seen.last?.1, model.surfaceStyle)

        model.surfaceStyle = .solid
        XCTAssertEqual(seen.last?.0, .white)
        XCTAssertEqual(seen.last?.1, .solid)
    }

    /// The same thing on a real panel: an open one repaints when the theme
    /// changes, without being closed and reopened.
    func testAnOpenPanelRepaintsWhenTheThemeChanges() {
        let original = Palette.currentTheme
        defer { Palette.currentTheme = original }

        let controller = NotchWindowController()
        controller.show()
        defer { controller.stop() }

        controller.model.appTheme = .white
        XCTAssertEqual(controller.panelContentViewForTesting?.window?.appearance?.name, .aqua,
                       "the open panel kept the previous appearance")

        controller.model.appTheme = .gray
        XCTAssertEqual(controller.panelContentViewForTesting?.window?.appearance?.name, .darkAqua,
                       "the open panel kept the previous appearance")
    }
}
