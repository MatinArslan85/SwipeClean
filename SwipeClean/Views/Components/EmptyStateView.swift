import SwiftUI

/// Calm, centered empty or completion state with a single clear call-to-action.
struct EmptyStateView: View {
    let systemImage: String
    var iconTint: Color = Theme.accent
    let title: String
    let message: String
    var detailText: String? = nil
    var ctaTitle: String? = nil
    var secondaryTitle: String? = nil
    var onAction: (() -> Void)? = nil
    var onSecondaryAction: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(Theme.surface)
                    .frame(width: 76, height: 76)
                    .overlay {
                        Circle()
                            .strokeBorder(Theme.hairline, lineWidth: 0.5)
                    }

                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(iconTint)
            }

            VStack(spacing: 8) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .frame(maxWidth: 296)
            }

            if let detailText {
                GlassPill {
                    Text(detailText)
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                }
            }

            VStack(spacing: 12) {
                if let ctaTitle, let onAction {
                    Button(action: onAction) {
                        Text(ctaTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ctaForeground)
                            .frame(maxWidth: 260)
                            .frame(height: 50)
                            .background(Theme.ctaBackground, in: Capsule())
                    }
                    .buttonStyle(TactileButtonStyle())
                }

                if let secondaryTitle, let onSecondaryAction {
                    Button(action: onSecondaryAction) {
                        Text(secondaryTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 16)
                    }
                    .buttonStyle(TactileButtonStyle())
                }
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}
