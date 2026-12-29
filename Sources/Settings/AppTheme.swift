import AppKit
import SwiftUI

/// Case names preserve the saved notch colors. The picker lists them by
/// account window appearance, with the system setting first.
enum AppTheme: String, CaseIterable, Identifiable {
    case black
    case white
    case gray

    var id: String { rawValue }

    var title: String {
        switch self {
        case .black: return L10n.t("Follow system")
        case .white: return L10n.t("Light")
        case .gray: return L10n.t("Dark")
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
