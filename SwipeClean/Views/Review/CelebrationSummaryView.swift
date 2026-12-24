import SwiftUI

/// Honest post-delete confirmation sheet shown after a successful batch move into Recently Deleted.
struct CelebrationSummaryView: View {
    @Environment(StatsStore.self) private var statsStore
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager

    let summary: DeletionSummary
    let onDone: () -> Void

    @State private var animateCheck = false
    @State private var animatedSessionBytes: Int64 = 0
    @State private var animatedLifetimeBytes: Int64 = 0
    @State private var animatedRingProgress: Double = 0

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer(minLength: 10)

                ZStack {
                    Circle()
                        .stroke(Theme.hairline.opacity(0.75), lineWidth: 7)
                        .frame(width: 96, height: 96)

                    Circle()
                        .trim(from: 0, to: animatedRingProgress)
                        .stroke(
                            LinearGradient(
                                colors: [Theme.accent, Theme.keepGreen],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            style: StrokeStyle(lineWidth: 7, lineCap: .round)
                        )
                        .frame(width: 96, height: 96)
                        .rotationEffect(.degrees(-90))

                    Circle()
                        .fill(Theme.keepGreen.opacity(0.14))
                        .frame(width: 74, height: 74)
                        .scaleEffect(animateCheck ? 1.0 : 0.72)

                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 42, weight: .semibold))
                        .foregroundStyle(Theme.keepGreen)
                        .scaleEffect(animateCheck ? 1.0 : 0.5)
                        .opacity(animateCheck ? 1.0 : 0.0)
                }
                .animation(.spring(response: 0.52, dampingFraction: 0.72), value: animateCheck)

                VStack(spacing: 8) {
                    Text("+\(ByteFormatter.string(from: animatedSessionBytes))")
                        .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Theme.keepGreen)
                        .contentTransition(.numericText())

                    Text("\(summary.deletedCount) \(summary.deletedCount == 1 ? "Item" : "Items") Queued for Removal")
                        .font(.title3.weight(.bold))
                        .tracking(-0.2)
                        .foregroundStyle(Theme.textPrimary)
                        .multilineTextAlignment(.center)

                    if summary.photosDeletedCount > 0 || summary.videosDeletedCount > 0 {
                        HStack(spacing: 10) {
                            if summary.photosDeletedCount > 0 {
                                Label("\(summary.photosDeletedCount) \(summary.photosDeletedCount == 1 ? "photo" : "photos")", systemImage: "photo.fill")
                                    .foregroundStyle(Theme.accent)
                            }
                            if summary.videosDeletedCount > 0 {
                                Label("\(summary.videosDeletedCount) \(summary.videosDeletedCount == 1 ? "video" : "videos")", systemImage: "video.fill")
                                    .foregroundStyle(.indigo)
                            }
                        }
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Theme.surface, in: Capsule())
                    }

                    Text("Moved to Photos → Recently Deleted (recoverable for 30 days). Empty Recently Deleted in Photos to reclaim this space immediately.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.horizontal, 22)
                }

                // Clear step hint
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)

                    Text("Photos → Utilities → Recently Deleted → Select → Delete All")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
                .padding(.horizontal, 20)

                // 3-column animated lifetime stat strip
                HStack(spacing: 0) {
                    statColumn(
                        value: ByteFormatter.string(from: animatedLifetimeBytes),
                        label: "Est. All-Time"
                    )

                    Divider()
                        .frame(height: 34)
                        .overlay(Theme.hairline)

                    statColumn(
                        value: "\(statsStore.stats.totalPhotosDeleted)",
                        label: "Cleaned"
                    )

                    Divider()
                        .frame(height: 34)
                        .overlay(Theme.hairline)

                    statColumn(
                        value: "\(summary.currentStreakDays)d",
                        label: "Streak"
                    )
                }
                .padding(.vertical, 14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
                .padding(.horizontal, 20)

                Spacer(minLength: 8)

                VStack(spacing: 10) {
                    Button {
                        photoLibraryManager.openPhotosApp()
                    } label: {
                        Label("Open Photos to Empty Recently Deleted", systemImage: "photo.on.rectangle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(TactileButtonStyle())

                    Button(action: onDone) {
                        Text("Done")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.ctaForeground)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Theme.ctaBackground, in: Capsule())
                    }
                    .buttonStyle(TactileButtonStyle())
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
        .onAppear {
            animatedSessionBytes = 0
            animatedLifetimeBytes = summary.previousLifetimeBytesFreed
            let prevProgress = statsStore.stats.nextMilestone.bytes > 0
                ? min(1.0, Double(summary.previousLifetimeBytesFreed) / Double(statsStore.stats.nextMilestone.bytes))
                : 0
            animatedRingProgress = prevProgress
            animateCheck = true

            withAnimation(.spring(response: 0.78, dampingFraction: 0.80).delay(0.12)) {
                animatedSessionBytes = summary.bytesFreedThisSession
                animatedLifetimeBytes = summary.lifetimeBytesFreed
                animatedRingProgress = max(0.06, statsStore.stats.nextMilestoneProgress)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func statColumn(value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.headline.weight(.bold).monospacedDigit())
                .foregroundStyle(Theme.textPrimary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }
}
