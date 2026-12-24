import SwiftUI

/// Adaptive top session HUD supporting both embedded Tab 3 (source picker menu)
/// and pushed session mode (back button), plus the persistent Trash queue pill and Royal Blue progress bar.
struct SessionProgressBar<SourceMenu: View>: View {
    let title: String
    let isEmbeddedTab: Bool
    let reviewedCount: Int
    let totalCount: Int
    let isFinished: Bool
    let progress: Double
    let queuedCount: Int
    let queuedBytes: Int64
    let onBack: () -> Void
    let onTapTrash: () -> Void
    @ViewBuilder var sourceMenu: () -> SourceMenu

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if isEmbeddedTab {
                    sourceMenu()
                } else {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 38, height: 38)
                            .background(Theme.surface, in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(TactileButtonStyle())
                    .accessibilityLabel("Back")
                }

                VStack(spacing: 1) {
                    if !isEmbeddedTab {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }

                    if totalCount > 0 && !isFinished {
                        Text("\(min(reviewedCount + 1, totalCount)) / \(totalCount)")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                    } else if isFinished && totalCount > 0 {
                        Text("Done")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.keepGreen)
                    }
                }
                .frame(maxWidth: .infinity)

                Button(action: onTapTrash) {
                    GlassPill(
                        tint: queuedCount > 0 ? Theme.deleteRed.opacity(0.14) : Theme.surface.opacity(0.85),
                        borderColor: queuedCount > 0 ? Theme.deleteRed.opacity(0.42) : Theme.hairline,
                        horizontalPadding: 11,
                        verticalPadding: 8
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: queuedCount > 0 ? "trash.fill" : "trash")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(queuedCount > 0 ? Theme.deleteRed : Theme.textSecondary)

                            if queuedCount > 0 {
                                Text("\(queuedCount) • \(ByteFormatter.string(from: queuedBytes))")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                            } else {
                                Text("Trash")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .buttonStyle(TactileButtonStyle())
                .animation(.spring(response: 0.28, dampingFraction: 0.8), value: queuedCount)
                .accessibilityLabel("Trash queue, \(queuedCount) items")
            }

            // Razor-thin Royal Blue progress indicator
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.hairline.opacity(0.7))

                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: max(0, proxy.size.width * min(1, max(0, progress))))
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: progress)
                }
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
