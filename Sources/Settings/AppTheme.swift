import AppKit
import SwiftUI

/// The three surfaces the app is painted in: the notch, its tooltips and the
/// account window.
///
/// Raw values are persistence keys, not display copy: keeping them stable lets
/// labels change without losing an existing choice. `black` is the default and
/// is a strict no-op — the notch keeps its frame-sampled black and the account
/// window keeps following the Mac's Appearance, exactly as before this option
/// existed. `gray` and `white` pin the appearance, because a neutral surface
/// only reads as one when the text on it is chosen for it, not inherited from
/// whatever the desktop happens to be.
enum AppTheme: String, CaseIterable, Identifiable {
    case black
    case gray
    case white

    var id: String { rawValue }

    var title: String {
        switch self {
        case .black: return L10n.t("Black")
        case .gray: return L10n.t("Gray")
        case .white: return L10n.t("White")
        }
    }

    var explanation: String {
        switch self {
        case .black:
            return L10n.t("The original opaque black notch. The account window follows this Mac's Appearance settings.")
        case .gray:
            return L10n.t("Neutral gray surfaces with light text. Softer than black, still dark whatever the Mac is doing.")
        case .white:
            return L10n.t("Light surfaces with dark text, matching the Mac's light appearance.")
        }
    }

    var isLight: Bool { self == .white }

    /// Stored once: `Color` equality is identity, so a computed colour would
    /// make two reads of the same fill unequal.
    private static let blackNotch = Color.black
    private static let grayNotch = Color(hex: 0x3A3A3C)
    private static let whiteNotch = Color(hex: 0xF2F2F7)
    private static let blackCard = Color.black
    private static let grayCard = Color(hex: 0x48484A)
    private static let whiteCard = Color(hex: 0xFFFFFF)
    private static let grayInk = Color(hex: 0xF2F2F7)
    private static let graySecondaryInk = Color(hex: 0xC7C7CC)
    private static let whiteInk = Color(hex: 0x1C1C1E)
    private static let whiteSecondaryInk = Color(hex: 0x6B6B6B)

    /// What the notch, its goo necks and the resting pill are filled with.
    ///
    /// `black` is the frame's own `#000000`; the other two are the macOS
    /// system grays that sit at the same perceived distance from the bezel.
    var notchFill: Color {
        switch self {
        case .black: return Self.blackNotch
        case .gray: return Self.grayNotch
        case .white: return Self.whiteNotch
        }
    }

    /// Tooltip and update cards. Slightly offset from `notchFill` so a card
    /// reads as a surface on the notch rather than a hole in it.
    var cardFill: Color {
        switch self {
        case .black: return Self.blackCard
        case .gray: return Self.grayCard
        case .white: return Self.whiteCard
        }
    }

    /// `nil` keeps the palette's own dynamic ink, which is what `black` means.
    var textPrimary: Color? {
        switch self {
        case .black: return nil
        case .gray: return Self.grayInk
        case .white: return Self.whiteInk
        }
    }

    var textSecondary: Color? {
        switch self {
        case .black: return nil
        case .gray: return Self.graySecondaryInk
        case .white: return Self.whiteSecondaryInk
        }
    }

    /// The appearance the notch panel is pinned to, if any.
    ///
    /// `black` defers to the surface style, so Liquid Glass keeps following the
    /// Mac and the opaque styles stay dark — the behaviour this option shipped
    /// with. The neutral themes pin their own appearance instead, because a
    /// gray surface in a light appearance or a white one in a dark appearance
    /// would draw the wrong ink for its fill.
    func panelAppearance(style: NotchSurfaceStyle, reduceTransparency: Bool) -> NSAppearance? {
        switch self {
        case .black:
            return style.panelAppearance(reduceTransparency: reduceTransparency)
        case .gray:
            return NSAppearance(named: .darkAqua)
        case .white:
            return NSAppearance(named: .aqua)
        }
    }

    /// The account window's appearance. `nil` is "follow the Mac", which is
    /// what `black` has always done.
    var windowAppearance: NSAppearance? {
        switch self {
        case .black: return nil
        case .gray: return NSAppearance(named: .darkAqua)
        case .white: return NSAppearance(named: .aqua)
        }
    }
}
