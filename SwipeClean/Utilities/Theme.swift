import SwiftUI

/// Adaptive Apple Photos-inspired design tokens supporting both Light Mode and Dark Mode seamlessly.
/// Restrained palette: neutral system surfaces, ONE signature iOS Photos Royal Blue accent,
/// and semantic System Red / System Green reserved exclusively for Delete / Keep / Best Shot decisions.
enum Theme {
    // MARK: - Adaptive Surfaces
    static let background = Color(uiColor: .systemBackground)
    static let groupedBackground = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemBackground)
    static let elevatedSurface = Color(uiColor: .tertiarySystemBackground)
    static let cardBackground = Color(uiColor: .secondarySystemBackground)
    static let hairline = Color(uiColor: .separator).opacity(0.45)

    // MARK: - Signature Accent & Semantic Colors
    /// Iconic iOS Photos Royal Blue (#007AFF light / #0A84FF dark via AccentColor.colorset).
    static let accent = Color.accentColor
    /// Strictly for Delete / Trash / destructive actions.
    static let deleteRed = Color(uiColor: .systemRed)
    /// Strictly for Keep / Best Shot / Freed confirmations.
    static let keepGreen = Color(uiColor: .systemGreen)
    /// Used very sparingly for limited-access notices or streaks.
    static let warningAmber = Color(uiColor: .systemOrange)

    // MARK: - Primary CTA Tokens
    static let ctaBackground = Color.accentColor
    static let ctaForeground = Color.white

    // MARK: - Adaptive Typography Ink
    static let textPrimary = Color(uiColor: .label)
    static let textSecondary = Color(uiColor: .secondaryLabel)
    static let textTertiary = Color(uiColor: .tertiaryLabel)

    // MARK: - Radii
    static let cardCornerRadius: CGFloat = 24
    static let tileCornerRadius: CGFloat = 18

    // MARK: - Motion Curves
    static let swipeSpring = Animation.interactiveSpring(response: 0.32, dampingFraction: 0.80, blendDuration: 0.12)
    static let snapBackSpring = Animation.spring(response: 0.36, dampingFraction: 0.74)
    static let buttonSpring = Animation.spring(response: 0.26, dampingFraction: 0.72)
}

/// Crisp tactile scale feedback for primary actions and deck controls.
struct TactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(Theme.buttonSpring, value: configuration.isPressed)
    }
}
