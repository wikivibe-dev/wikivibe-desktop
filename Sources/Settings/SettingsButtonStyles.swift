import SwiftUI

/// The settings window shares timings with WikiVibe Design. The notch keeps its
/// independent spring vocabulary; both honor the same system motion switch.
enum SettingsMotion {
    static func feedback(_ reduced: Bool) -> Animation? {
        NotchMotion.respectingReduceMotion(.timingCurve(0.4, 0, 0.2, 1, duration: 0.15), reduced)
    }

    static func change(_ reduced: Bool) -> Animation? {
        NotchMotion.respectingReduceMotion(.timingCurve(0.4, 0, 0.2, 1, duration: 0.25), reduced)
    }

    static func scale(pressed: Bool, reduced: Bool, depth: CGFloat) -> CGFloat {
        pressed && !reduced ? depth : 1
    }
}

private struct SettingsButtonFeedback: ViewModifier {
    let pressed: Bool
    let depth: CGFloat
    @Binding var hovered: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(SettingsMotion.scale(pressed: pressed && isEnabled, reduced: reduceMotion, depth: depth))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { inside in
                withAnimation(SettingsMotion.feedback(reduceMotion)) { hovered = inside && isEnabled }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { hovered = false }
            }
            .animation(SettingsMotion.feedback(reduceMotion), value: pressed)
    }
}

/// Buttons in Settings, drawn to match the panel rather than as stock macOS
/// push buttons, and every one of them answering the pointer: brighter on
/// hover, a touch smaller and darker while pressed, dimmed when it can't be
/// used. Set once over each pane (see `SettingsView.pane(for:)`), so a button
/// added later gets it without anyone having to remember to.
struct SettingsButtonStyle: ButtonStyle {
    enum Kind {
        /// A soft dark pill.
        case standard
        /// The one action a pane leads with: gold in the dashboard, white in Settings.
        case prominent
    }

    var kind: Kind = .standard
    /// Smaller type and padding, for a button beside small text.
    var compact = false
    var dashboard = false

    func makeBody(configuration: Configuration) -> some View {
        SettingsButtonBody(configuration: configuration, kind: kind, compact: compact, dashboard: dashboard)
    }
}

private struct SettingsButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: SettingsButtonStyle.Kind
    let compact: Bool
    let dashboard: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private static let destructiveRed = Color(red: 1, green: 0.42, blue: 0.4)

    private var fill: Color {
        let pressed = configuration.isPressed
        switch kind {
        case .standard:
            if dashboard {
                return (colorScheme == .dark ? Color.white : Color.black)
                    .opacity(pressed ? 0.15 : isHovered ? 0.10 : 0.055)
            }
            return .white.opacity(pressed ? 0.20 : isHovered ? 0.14 : 0.08)
        case .prominent:
            if dashboard {
                return pressed || isHovered ? AccountControlPalette.accentHover : AccountControlPalette.accent
            }
            return .white.opacity(pressed ? 0.72 : isHovered ? 0.86 : 0.96)
        }
    }

    private var foreground: Color {
        if configuration.role == .destructive { return Self.destructiveRed }
        switch kind {
        case .standard:  return dashboard ? .primary : .white.opacity(isHovered ? 1 : 0.9)
        case .prominent: return dashboard ? AccountControlPalette.onAccent : .black
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: dashboard ? 8 : 100, style: .continuous)
    }

    var body: some View {
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: compact ? .semibold : .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, dashboard ? (compact ? 5 : 8) : (compact ? 3 : 5))
            .background(shape.fill(fill))
            .overlay {
                if kind == .standard {
                    shape.strokeBorder(dashboard ? Color.primary.opacity(isHovered ? 0.24 : 0.12) : .white.opacity(isHovered ? 0.16 : 0.09), lineWidth: 1)
                }
            }
            .contentShape(shape)
            .modifier(SettingsButtonFeedback(pressed: configuration.isPressed, depth: 0.97, hovered: $isHovered))
    }
}

/// A bare symbol that gains a soft circle under the pointer: the play,
/// bell and remove buttons that sit inside a row.
struct SettingsIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsIconButtonBody(configuration: configuration)
    }
}

private struct SettingsIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .foregroundStyle(configuration.role == .destructive
                             ? Color(red: 1, green: 0.42, blue: 0.4)
                             : Color.white.opacity(isHovered ? 0.95 : 0.6))
            .frame(width: 24, height: 24)
            .background(Circle().fill(.white.opacity(configuration.isPressed ? 0.16 : isHovered ? 0.09 : 0)))
            .contentShape(Circle())
            .modifier(SettingsButtonFeedback(pressed: configuration.isPressed, depth: 0.92, hovered: $isHovered))
    }
}

/// Text that reads as a link: the accent colour, underlined while the
/// pointer is on it.
struct SettingsLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsLinkButtonBody(configuration: configuration)
    }
}

private struct SettingsLinkButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.tint)
            .underline(isHovered)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}
