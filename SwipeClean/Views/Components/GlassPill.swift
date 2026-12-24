import SwiftUI

/// Subtle translucent pill container with a hairline stroke — adaptive for Light and Dark Mode.
struct GlassPill<Content: View>: View {
    var tint: Color = Theme.elevatedSurface.opacity(0.65)
    var borderColor: Color = Theme.hairline
    var horizontalPadding: CGFloat = 12
    var verticalPadding: CGFloat = 7
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(tint))
            }
            .overlay {
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 0.5)
            }
    }
}
