import Photos
import SwiftUI

/// Batch Live Photo → Still converter screen supporting selection, progress/cancel,
/// iCloud error reporting, and a single native confirmation to move originals to Recently Deleted.
struct LivePhotoConverterView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(StatsStore.self) private var statsStore
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(LivePhotoConverterService.self) private var converter
    @Environment(SubscriptionManager.self) private var subscriptionManager

    @State private var livePhotos: [PhotoAssetItem] = []
    @State private var isShowingPaywall = false
    @State private var savingsByID: [String: Int64] = [:]
    @State private var selectedIDs = Set<String>()
    @State private var isLoading = true
    @State private var visibleItemLimit = 120
    @State private var zoomContext: ZoomInspectContext?
    @State private var deletedOriginalsCount: Int?

    private let columns = [
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3)
    ]

    private var selectedEstimatedBytes: Int64 {
        selectedIDs.reduce(Int64(0)) { partial, id in
            partial + (savingsByID[id] ?? 0)
        }
    }

    private var allSelected: Bool {
        !livePhotos.isEmpty && selectedIDs.count == livePhotos.count
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.background.ignoresSafeArea()

            if isLoading {
                ProgressView("Loading Live Photos…")
                    .tint(Theme.accent)
            } else if livePhotos.isEmpty {
                EmptyStateView(
                    systemImage: "livephoto.slash",
                    title: "No Live Photos Found",
                    message: "Your library doesn't contain any Live Photos to convert right now."
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerInfoCard

                        if converter.hasPendingOriginalsToClean {
                            pendingCleanupBanner
                        }

                        if let errorMessage = converter.lastErrorMessage {
                            HStack(spacing: 10) {
                                Image(systemName: "icloud.slash")
                                    .foregroundStyle(Theme.warningAmber)
                                Text(errorMessage)
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.warningAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(livePhotos.prefix(visibleItemLimit)) { item in
                                let isSelected = selectedIDs.contains(item.id)
                                livePhotoCell(item: item, isSelected: isSelected)
                            }
                        }

                        if visibleItemLimit < livePhotos.count {
                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    visibleItemLimit = min(livePhotos.count, visibleItemLimit + 120)
                                }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 120)
                }
            }

            if !livePhotos.isEmpty {
                bottomActionBar
            }
        }
        .navigationTitle("Convert Live Photos")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !livePhotos.isEmpty && !converter.isConverting {
                    Button(allSelected ? "Clear" : "Select All") {
                        hapticManager.selectionChanged()
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(livePhotos.map(\.id))
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
        }
        .fullScreenCover(item: $zoomContext) { context in
            ZoomablePhotoViewer(context: context)
        }
        .sheet(isPresented: $isShowingPaywall) {
            PaywallView(contextMessage: ProFeatureGate.livePhotoConversion.limitMessage)
        }
        .alert("Originals Moved to Recently Deleted", isPresented: Binding(
            get: { deletedOriginalsCount != nil },
            set: { if !$0 { deletedOriginalsCount = nil } }
        )) {
            Button("Open Photos") {
                deletedOriginalsCount = nil
                photoLibraryManager.openPhotosApp()
            }
            Button("Done", role: .cancel) {
                deletedOriginalsCount = nil
            }
        } message: {
            Text("\(deletedOriginalsCount ?? 0) original Live Photos moved safely to Recently Deleted (recoverable for 30 days). Your full-quality HDR stills, dates, GPS locations, favorites, and albums were preserved.")
        }
        .task {
            await loadLivePhotos()
        }
    }

    private var headerInfoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "livephoto")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Still · Drop Motion Video")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)

                    Text("Preserves HDR/HEIC quality, capture date, GPS location, favorites, and album memberships.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            if converter.isConverting {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(converter.statusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Text("\(converter.convertedCount)/\(converter.totalCount)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Theme.accent)
                    }
                    ProgressView(value: converter.progress)
                        .tint(Theme.accent)
                }
                .padding(.top, 4)
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private var pendingCleanupBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.keepGreen)

                Text("\(converter.pendingOriginalAssets.count) still \(converter.pendingOriginalAssets.count == 1 ? "photo" : "photos") saved safely")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }

            Text("Originals are untouched until you confirm below. Moving originals to Recently Deleted reclaims Est. \(ByteFormatter.string(from: converter.pendingReclaimableBytes)).")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)

            Button {
                hapticManager.selectionChanged()
                Task {
                    if let deleted = await converter.deletePendingOriginals(
                        using: photoLibraryManager,
                        statsStore: statsStore,
                        smartListsStore: smartListsStore
                    ) {
                        hapticManager.batchDeleteSuccess()
                        deletedOriginalsCount = deleted
                        await loadLivePhotos()
                    }
                }
            } label: {
                Label(
                    "Move \(converter.pendingOriginalAssets.count) Originals to Recently Deleted",
                    systemImage: "trash"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Theme.deleteRed, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(TactileButtonStyle())
        }
        .padding(14)
        .background(Theme.keepGreen.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.keepGreen.opacity(0.35), lineWidth: 0.75)
        }
    }

    private func livePhotoCell(item: PhotoAssetItem, isSelected: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    AssetThumbnailView(
                        asset: item.asset,
                        targetSize: DevicePerformanceProfile.gridThumbnailPixelSize,
                        fallbackSystemImage: "livephoto"
                    )
                }
                .clipped()
                .contentShape(Rectangle())
                .overlay(alignment: .bottomLeading) {
                    if let saved = savingsByID[item.id], saved > 0 {
                        Text("-\(ByteFormatter.string(from: saved))")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.62), in: Capsule())
                            .padding(5)
                    }
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Theme.accent, lineWidth: 2.5)
                    }
                }

            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(isSelected ? Theme.accent : .white)
                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                .padding(6)
        }
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            guard !converter.isConverting else { return }
            hapticManager.selectionChanged()
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            hapticManager.selectionChanged()
            zoomContext = ZoomInspectContext(
                item: item,
                exactFileSize: savingsByID[item.id],
                badgeTitle: "Live Photo"
            )
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(selectedIDs.count) selected")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)

                Text(selectedEstimatedBytes > 0
                     ? "Est. \(ByteFormatter.string(from: selectedEstimatedBytes)) saved"
                     : "Select Live Photos to convert")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            if converter.isConverting {
                Button {
                    hapticManager.selectionChanged()
                    converter.cancelConversion()
                } label: {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.deleteRed)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(Theme.deleteRed.opacity(0.14), in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            } else {
                Button {
                    hapticManager.selectionChanged()
                    let chosenAssets = livePhotos
                        .filter { selectedIDs.contains($0.id) }
                        .map(\.asset)
                    guard subscriptionManager.canUse(.livePhotoConversion, count: chosenAssets.count) else {
                        isShowingPaywall = true
                        return
                    }
                    subscriptionManager.recordUsage(of: .livePhotoConversion, count: chosenAssets.count)
                    Task {
                        await converter.convertBatch(assets: chosenAssets)
                        selectedIDs.removeAll()
                    }
                } label: {
                    Label("Convert to Still", systemImage: "photo")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ctaForeground)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(
                            selectedIDs.isEmpty ? Theme.textTertiary : Theme.ctaBackground,
                            in: Capsule()
                        )
                }
                .disabled(selectedIDs.isEmpty)
                .buttonStyle(TactileButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().overlay(Theme.hairline)
        }
    }

    private func loadLivePhotos() async {
        isLoading = true
        let fetched = await photoLibraryManager.fetchLivePhotoAssets()
        livePhotos = fetched
        isLoading = false

        let itemsToEstimate = Array(fetched.prefix(150))
        let estimated = await Task.detached(priority: .utility) { () -> [String: Int64] in
            var map: [String: Int64] = [:]
            map.reserveCapacity(itemsToEstimate.count)
            for item in itemsToEstimate {
                if Task.isCancelled { break }
                autoreleasepool {
                    map[item.id] = LivePhotoConverterService.estimateSavings(for: item.asset)
                }
            }
            return map
        }.value
        savingsByID = estimated
    }
}
