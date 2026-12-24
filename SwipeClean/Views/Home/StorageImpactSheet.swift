import Charts
import SwiftUI

/// Interactive Cleanup Journey dashboard showing animated radial progress,
/// Photos vs Videos breakdown, daily SwiftUI Charts bar graph, and storage milestones.
struct StorageImpactSheet: View {
    @Environment(StatsStore.self) private var statsStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.dismiss) private var dismiss

    enum TimeRange: Int, CaseIterable, Identifiable {
        case week = 7
        case month = 30

        var id: Int { rawValue }
        var label: String {
            switch self {
            case .week: return "7 Days"
            case .month: return "30 Days"
            }
        }
    }

    @State private var selectedRange: TimeRange = .week
    @State private var animateRing = false
    @State private var displayedBytes: Int64 = 0

    private var stats: CleaningStats { statsStore.stats }

    private var sinceFullDate: String {
        statsStore.trackingSinceDate.formatted(.dateTime.month(.wide).day().year())
    }

    private var chartPoints: [StatsStore.DailyStoragePoint] {
        statsStore.dailyHistory(lastDays: selectedRange.rawValue)
    }

    private var rangeTotalBytes: Int64 {
        chartPoints.reduce(0) { $0 + $1.bytesFreed }
    }

    private let milestoneColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    heroRingCard
                    mediaSplitSection
                    activityChartCard
                    milestonesSection
                    honestFootnote
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Cleanup Journey")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            displayedBytes = 0
            animateRing = false
            withAnimation(.spring(response: 0.85, dampingFraction: 0.78)) {
                animateRing = true
                displayedBytes = stats.totalBytesFreed
            }
        }
    }

    // MARK: - Hero Animated Ring Card

    private var heroRingCard: some View {
        let targetMilestone = stats.nextMilestone
        let progress = animateRing ? stats.nextMilestoneProgress : 0

        return VStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(Theme.hairline.opacity(0.8), lineWidth: 12)

                Circle()
                    .trim(from: 0, to: max(progress, stats.totalBytesFreed > 0 ? 0.04 : 0))
                    .stroke(
                        LinearGradient(
                            colors: [Theme.accent, Theme.keepGreen],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        style: StrokeStyle(lineWidth: 12, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))

                VStack(spacing: 4) {
                    Text(ByteFormatter.string(from: displayedBytes))
                        .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .contentTransition(.numericText())
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)

                    Text("Est. storage cleared")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)

                    Text("\(Int((stats.nextMilestoneProgress * 100).rounded()))% to \(targetMilestone.title)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 16)
            }
            .frame(width: 186, height: 186)
            .padding(.top, 6)

            VStack(spacing: 4) {
                Text("Tracking since \(sinceFullDate)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)

                HStack(spacing: 12) {
                    Label("\(stats.totalPhotosReviewed) reviewed", systemImage: "eye")
                    Text("·")
                        .foregroundStyle(Theme.textTertiary)
                    Label("\(max(0, stats.currentStreakDays))d streak", systemImage: "flame.fill")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - Photos vs Videos Split

    private var mediaSplitSection: some View {
        HStack(spacing: 12) {
            mediaBreakdownTile(
                title: "Photos Cleared",
                icon: "photo.fill",
                tint: Theme.accent,
                count: stats.photosOnlyDeletedCount,
                bytes: stats.resolvedPhotoBytesFreed
            )

            mediaBreakdownTile(
                title: "Videos Cleared",
                icon: "video.fill",
                tint: .indigo,
                count: stats.totalVideosDeleted,
                bytes: stats.totalVideoBytesFreed
            )
        }
    }

    private func mediaBreakdownTile(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        bytes: Int64
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Spacer()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("\(count)")
                    .font(.title2.weight(.bold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
                    .contentTransition(.numericText())

                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)

                Text(ByteFormatter.string(from: bytes))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(tint)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - Daily Activity Chart

    private var activityChartCard: some View {
        let points = chartPoints

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daily Activity")
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)

                    Text("\(ByteFormatter.string(from: rangeTotalBytes)) in last \(selectedRange.rawValue) days")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }

                Spacer()

                Picker("Range", selection: $selectedRange) {
                    ForEach(TimeRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 148)
                .onChange(of: selectedRange) { _, _ in
                    hapticManager.selectionChanged()
                }
            }

            if rangeTotalBytes == 0 {
                VStack(spacing: 6) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.title3)
                        .foregroundStyle(Theme.textTertiary)
                    Text("No cleanups logged in this window yet.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 140)
            } else {
                Chart(points) { point in
                    let megabytes = Double(point.bytesFreed) / 1_048_576.0
                    BarMark(
                        x: .value("Day", point.date, unit: .day),
                        y: .value("MB", megabytes)
                    )
                    .foregroundStyle(
                        point.bytesFreed > 0
                            ? Theme.accent.gradient
                            : Theme.hairline.opacity(0.45).gradient
                    )
                    .cornerRadius(4)
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Theme.hairline)
                        AxisValueLabel {
                            if let mb = value.as(Double.self) {
                                Text(mb >= 1024 ? String(format: "%.1fG", mb / 1024) : "\(Int(mb.rounded()))M")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: selectedRange == .week ? 7 : 5)) { value in
                        AxisValueLabel(
                            format: selectedRange == .week
                                ? .dateTime.weekday(.abbreviated)
                                : .dateTime.month(.abbreviated).day()
                        )
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                    }
                }
                .frame(height: 155)
                .animation(.easeInOut(duration: 0.25), value: selectedRange)
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - Milestones

    private var milestonesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Milestones")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)

            LazyVGrid(columns: milestoneColumns, spacing: 10) {
                ForEach(StorageMilestone.all) { milestone in
                    let unlocked = stats.totalBytesFreed >= milestone.bytes
                    VStack(spacing: 6) {
                        Image(systemName: milestone.icon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(unlocked ? Theme.keepGreen : Theme.textTertiary)
                            .frame(width: 36, height: 36)
                            .background(
                                unlocked ? Theme.keepGreen.opacity(0.14) : Theme.background,
                                in: Circle()
                            )

                        Text(milestone.title)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(unlocked ? Theme.textPrimary : Theme.textTertiary)

                        Text(unlocked ? "Unlocked" : "Locked")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(unlocked ? Theme.keepGreen : Theme.textTertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                unlocked ? Theme.keepGreen.opacity(0.35) : Theme.hairline,
                                lineWidth: unlocked ? 1 : 0.5
                            )
                    }
                }
            }
        }
    }

    // MARK: - Honest Footnote

    private var honestFootnote: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(Theme.textTertiary)
                .padding(.top, 1)

            Text("Totals are estimated from items sent to Photos → Recently Deleted via this app. Empty Recently Deleted in Apple Photos to reclaim physical storage immediately.")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }
}
