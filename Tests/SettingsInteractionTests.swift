import SwiftUI
import XCTest
@testable import Codenotch

final class SettingsInteractionTests: XCTestCase {
    func testReduceMotionKeepsFeedbackButStopsMovement() {
        XCTAssertNil(SettingsMotion.feedback(true))
        XCTAssertNil(SettingsMotion.change(true))
        XCTAssertNotNil(SettingsMotion.feedback(false))
        XCTAssertNotNil(SettingsMotion.change(false))
        for depth: CGFloat in [0.92, 0.94, 0.97] {
            XCTAssertEqual(SettingsMotion.scale(pressed: true, reduced: true, depth: depth), 1)
            XCTAssertEqual(SettingsMotion.scale(pressed: false, reduced: false, depth: depth), 1)
            XCTAssertEqual(SettingsMotion.scale(pressed: true, reduced: false, depth: depth), depth)
        }
    }

    func testFocusIsSeparateFromTheActionFill() {
        XCTAssertEqual(AccountControlPalette.link(.light), AccountControlPalette.lightLink)
        XCTAssertEqual(AccountControlPalette.link(.dark), AccountControlPalette.darkLink)
        XCTAssertNotEqual(AccountControlPalette.link(.dark), AccountControlPalette.accent)
        XCTAssertNotEqual(AccountControlPalette.link(.light), AccountControlPalette.link(.dark))
        XCTAssertNotEqual(AccountControlPalette.accent, AccountControlPalette.accentHover)
    }

    func testAccountTextContrastOnNeutralAndPinnedSurfaces() {
        func luminance(_ color: Color) -> Float {
            let rgb = color.resolve(in: EnvironmentValues())
            return 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
        }
        func check(_ ink: Color, _ paper: Color) {
            let a = luminance(ink), b = luminance(paper)
            XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5)
        }

        check(AccountControlPalette.onAccent, AccountControlPalette.accent)
        check(AccountControlPalette.onAccent, AccountControlPalette.accentHover)
        for scheme in [ColorScheme.light, .dark] {
            let paper = Color(hex: scheme == .light ? 0xF2F2F7 : 0x3A3A3C)
            check(AccountControlPalette.link(scheme), paper)
            for status in [AccountControlPalette.Status.success, .warning, .failure] {
                check(AccountControlPalette.ink(status, scheme), paper)
            }
        }
    }
}
