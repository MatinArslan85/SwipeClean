import Photos
import SwiftUI

/// Tab 4 (and modal sheet from pushed Swipe Deck) — Safe Review Bin before batch deletion.
struct TrashReviewView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(TrashQueueStore.self) private var trashQueueStore
    @Environment(StatsStore.self) private var statsStore
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.dismiss) private var dismiss

    var selectedTab: Binding<AppTab>?
    var isPresentedAsSheet: Bool = false

    @State private var activeSummary: DeletionSummary?
    @State private var isShowingErrorAlert = false
    @State private var inspectedContext: ZoomInspectContext?
    @State private var visibleItemLimit = 120

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.background.ignoresSafeArea()

                if trashQueueStore.isEmpty {
                    emptyState
                } else {
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 14) {
                            headerSummary
                                .padding(.horizontal, 16)
                                .padding(.top, 4)

                            LazyVGrid(columns: columns, spacing: 2) {
                                ForEach(trashQueueStore.items.prefix(visibleItemLimit)) { item in
                                    trashCell(for: item)
                                }
                            }

                            if visibleItemLimit < trashQueueStore.items.count {
                                Color.clear
                                    .frame(height: 1)
                                    .onAppear {
                                        visibleItemLimit = min(trashQueueStore.items.count, visibleItemLimit + 120)
                                    }
                            }
                        }
                        .padding(.bottom, 104)
                    }

                    stickyDeleteBar
                }
            }
            .navigationTitle("Trash Queue")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if isPresentedAsSheet {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close") {
                            dismiss()
                        }
                    }
                }

                if !trashQueueStore.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Restore All") {
                            hapticManager.restoreItem()
                            withAnimation(.easeOut(duration: 0.25)) {
                                trashQueueStore.restoreAll()
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    }
                }
            }
            .alert("Couldn't Delete Photos", isPresented: $isShowingErrorAlert) {
                Button("OK", role: .cancel) {
                    trashQueueStore.lastErrorMessage = nil
                }
            } message: {
                Text(trashQueueStore.lastErrorMessage ?? "An unexpected Photo Library error occurred.")
            }
            .onChange(of: trashQueueStore.lastErrorMessage) { _, message in
                if message != nil {
                    isShowingErrorAlert = true
                }
            }
            .sheet(item: $activeSummary) { summary in
                CelebrationSummaryView(summary: summary) {
                    activeSummary = nil
                    if isPresentedAsSheet {
                        dismiss()
                    }
                }
            }
            .task(id: trashQueueStore.count) {
                _ = await trashQueueStore.reconcile()
                await resolveMissingSizes()
            }
            .fullScreenCover(item: $inspectedContext) { context in
                ZoomablePhotoViewer(
                    context: context,
                    primaryActionTitle: "Restore",
                    primaryActionIcon: "arrow.uturn.backward",
                    primaryActionTint: Theme.accent
                ) {
                    hapticManager.restoreItem()
                    withAnimation(.easeOut(duration: 0.2)) {
                        trashQueueStore.restore(id: context.item.id)
                    }
                    inspectedContext = nil
                }
            }
        }
    }

    // MARK: - Subviews

    private var headerSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(trashQueueStore.count) \(trashQueueStore.count == 1 ? "item" : "items")")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)

                Text("·")
                    .foregroundStyle(Theme.textTertiary)

                Text(ByteFormatter.string(from: trashQueueStore.totalBytes))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Theme.deleteRed)

                Spacer()
            }

            HStack(spacing: 7) {
                Image(systemName: "arrow.uturn.left.circle")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)

                Text("Moves to Recently Deleted (30 days) · Tap photo to inspect")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            if statsStore.stats.totalBytesFreed > 0 || statsStore.stats.currentStreakDays >= 1 {
                HStack(spacing: 10) {
                    Label(
                        "Est. \(ByteFormatter.string(from: statsStore.stats.totalBytesFreed)) freed all-time",
                        systemImage: "checkmark.circle.fill"
                    )
                    .foregroundStyle(Theme.keepGreen)

                    if statsStore.stats.currentStreakDays >= 1 {
                        Text("·")
                            .foregroundStyle(Theme.textTertiary)

                        Label(
                            "\(statsStore.stats.currentStreakDays)-day streak",
                            systemImage: "flame.fill"
                        )
                        .foregroundStyle(Theme.textSecondary)
                    }
                }
                .font(.caption.weight(.medium).monospacedDigit())
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func trashCell(for item: PhotoAssetItem) -> some View {
        let bytes = trashQueueStore.size(for: item.id) ?? item.fileSizeBytes

        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    AssetThumbnailView(
                        asset: item.asset,
                        targetSize: DevicePerformanceProfile.gridThumbnailPixelSize
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        hapticManager.selectionChanged()
                        inspectedContext = ZoomInspectContext(
                            item: item,
                            exactFileSize: bytes,
                            badgeTitle: "In Trash",
                            badgeColor: Theme.deleteRed
                        )
                    }

                    // Top-right 1-tap restore button
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                hapticManager.restoreItem()
                                withAnimation(.easeOut(duration: 0.2)) {
                                    trashQueueStore.restore(id: item.id)
                                }
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color.white)
                                    .frame(width: 28, height: 28)
                                    .background(Color.black.opacity(0.62), in: Circle())
                                    .overlay {
                                        Circle()
                                            .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5)
                                    }
                            }
                            .buttonStyle(TactileButtonStyle(pressedScale: 0.88))
                            .padding(6)
                            .accessibilityLabel("Restore photo")
                        }

                        Spacer()

                        // Bottom-left file size pill
                        HStack {
                            if let bytes, bytes > 0 {
                                Text(ByteFormatter.string(from: bytes))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.62), in: Capsule())
                            }
                            Spacer()
                        }
                        .padding(6)
                    }
                }
            }
            .clipped()
            .contentShape(Rectangle())
    }

    private var stickyDeleteBar: some View {
        let totalText = ByteFormatter.string(from: trashQueueStore.totalBytes)

        return VStack(spacing: 0) {
            Divider().overlay(Theme.hairline)

            Button {
                Task {
                    let summary = await trashQueueStore.deleteAll(
                        using: photoLibraryManager,
                        statsStore: statsStore,
                        smartListsStore: smartListsStore,
                        hapticManager: hapticManager
                    )
                    if let summary {
                        activeSummary = summary
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if trashQueueStore.isDeleting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "trash.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("Delete All (Est. \(totalText))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Theme.deleteRed, in: Capsule())
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
            .disabled(trashQueueStore.isDeleting)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.ultraThinMaterial)
    }

    private var emptyState: some View {
        EmptyStateView(
            systemImage: "trash",
            iconTint: Theme.textSecondary,
            title: "Trash Queue is Empty",
            message: "Swipe left on any photo or select duplicates to safely stage them here before deleting.",
            detailText: statsStore.stats.totalBytesFreed > 0
                ? "Est. \(ByteFormatter.string(from: statsStore.stats.totalBytesFreed)) freed all-time"
                : nil,
            ctaTitle: isPresentedAsSheet ? "Keep Swiping" : "Start Swiping",
            onAction: {
                if isPresentedAsSheet {
                    dismiss()
                } else {
                    selectedTab?.wrappedValue = .swipe
                }
            }
        )
    }

    // MARK: - Helpers

    private func resolveMissingSizes() async {
        let missing = trashQueueStore.items.filter { trashQueueStore.size(for: $0.id) == nil }
        guard !missing.isEmpty else { return }

        // Resolve in bounded 80-item chunks using single-transaction batch updates so large queues never stall.
        let chunkSize = 80
        var start = 0
        while start < missing.count {
            if Task.isCancelled { break }
            let end = min(missing.count, start + chunkSize)
            let chunk = Array(missing[start..<end])
            let resolved = await photoLibraryManager.resolveFileSizes(for: chunk)
            guard !Task.isCancelled else { break }
            trashQueueStore.updateSizes(resolved)
            start = end
        }
    }
}
