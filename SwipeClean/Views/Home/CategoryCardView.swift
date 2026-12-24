import Photos
import SwiftUI

/// Native Apple Photos-inspired 2×2 Quick Clean tile with real thumbnail preview,
/// restrained monochrome chrome, and semantic accent strictly where meaningful.
struct QuickCleanTile: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let previewAsset: PHAsset?
    var badgeText: String? = nil
    var isDimmed: Bool = false
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomLeading) {
                if let previewAsset {
                    AssetThumbnailView(
                        asset: previewAsset,
                        targetSize: CGSize(width: 480, height: 480),
                        fallbackSystemImage: systemImage
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.14),
                            Color.black.opacity(0.36),
                            Color.black.opacity(0.84)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Theme.surface
                }

                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        Image(systemName: systemImage)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(previewAsset != nil ? Color.white : Theme.accent)
                            .frame(width: 32, height: 32)
                            .background {
                                if previewAsset != nil {
                                    Circle().fill(Color.black.opacity(0.45))
                                } else {
                                    Circle().fill(Theme.accent.opacity(0.12))
                                }
                            }

                        Spacer()

                        if let badgeText {
                            Text(badgeText)
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(previewAsset != nil ? Color.white : Theme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background {
                                    Capsule().fill(
                                        previewAsset != nil
                                            ? Color.black.opacity(0.48)
                                            : Theme.accent.opacity(0.12)
                                    )
                                }
                        }
                    }

                    Spacer()

                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(previewAsset != nil ? Color.white : Theme.textPrimary)
                            .lineLimit(1)

                        Text(subtitle)
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(previewAsset != nil ? Color.white.opacity(0.82) : Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(14)
            }
            .frame(height: 152)
            .clipShape(RoundedRectangle(cornerRadius: Theme.tileCornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.tileCornerRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
            .opacity(isDimmed ? 0.86 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: Theme.tileCornerRadius, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.97))
    }
}

/// Native iOS Calendar tear-off tile for the animated "Clean by Month" grid.
struct CalendarMonthTile: View {
    let month: MonthGroup
    let progress: Double
    let onTap: () -> Void

    private var clampedProgress: Double {
        min(1, max(0, progress))
    }

    private var isComplete: Bool {
        clampedProgress >= 0.999 && month.assetCount > 0
    }

    private var shortMonthTitle: String {
        month.startDate.formatted(.dateTime.month(.abbreviated)).uppercased()
    }

    private var headerAccent: Color {
        if isComplete { return Theme.keepGreen }
        if clampedProgress > 0 { return Theme.accent }
        return Theme.accent.opacity(0.85)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 0) {
                // Calendar top binding bar
                HStack(spacing: 4) {
                    Text(String(month.year))
                        .font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.white)

                    Spacer(minLength: 2)

                    if isComplete {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.white)
                    } else if clampedProgress > 0 {
                        Text("\(Int((clampedProgress * 100).rounded()))%")
                            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.95))
                    } else {
                        HStack(spacing: 3) {
                            Circle().fill(Color.white.opacity(0.55)).frame(width: 3.5, height: 3.5)
                            Circle().fill(Color.white.opacity(0.55)).frame(width: 3.5, height: 3.5)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(headerAccent)

                // Calendar sheet body
                VStack(spacing: 4) {
                    Text(shortMonthTitle)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    Text("\(month.assetCount) \(month.assetCount == 1 ? "item" : "items")")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)

                    // Animated progress strip
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Theme.hairline.opacity(0.8))
                            Capsule()
                                .fill(isComplete ? Theme.keepGreen : Theme.accent)
                                .frame(width: max(0, proxy.size.width * clampedProgress))
                                .animation(.spring(response: 0.38, dampingFraction: 0.8), value: clampedProgress)
                        }
                    }
                    .frame(height: 4)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity)
                .background(Theme.surface)
            }
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        isComplete ? Theme.keepGreen.opacity(0.45) : Theme.hairline,
                        lineWidth: isComplete ? 1 : 0.6
                    )
            }
            .shadow(color: Color.black.opacity(0.05), radius: 5, x: 0, y: 2)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.94))
    }
}

/// Chronological month row featuring a Royal Blue circular progress ring
/// and a green checkmark once the month reaches 100% reviewed.
struct MonthProgressRow: View {
    let month: MonthGroup
    let progress: Double
    let onTap: () -> Void

    private var clampedProgress: Double {
        min(1, max(0, progress))
    }

    private var isComplete: Bool {
        clampedProgress >= 0.999 && month.assetCount > 0
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 14) {
                // Circular progress ring
                ZStack {
                    if isComplete {
                        Circle()
                            .fill(Theme.keepGreen.opacity(0.14))
                            .frame(width: 38, height: 38)

                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Theme.keepGreen)
                    } else {
                        Circle()
                            .stroke(Theme.hairline, lineWidth: 3)
                            .frame(width: 34, height: 34)

                        Circle()
                            .trim(from: 0, to: clampedProgress)
                            .stroke(
                                Theme.accent,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round)
                            )
                            .frame(width: 34, height: 34)
                            .rotationEffect(.degrees(-90))

                        Text("\(Int((clampedProgress * 100).rounded()))%")
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(clampedProgress > 0 ? Theme.accent : Theme.textTertiary)
                    }
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(month.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)

                        if isComplete {
                            Text("Completed")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.keepGreen)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Theme.keepGreen.opacity(0.14), in: Capsule())
                        }
                    }

                    HStack(spacing: 8) {
                        Text("\(month.assetCount) \(month.assetCount == 1 ? "item" : "items")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)

                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Theme.hairline.opacity(0.75))
                                Capsule()
                                    .fill(isComplete ? Theme.keepGreen : Theme.accent)
                                    .frame(width: max(0, proxy.size.width * clampedProgress))
                            }
                        }
                        .frame(maxWidth: 96, maxHeight: 4)
                    }
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
    }
}
