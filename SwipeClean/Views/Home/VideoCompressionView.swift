import AVKit
import Photos
import SwiftUI

/// HEVC Video Compression workspace with preset selection, real 5–10s side-by-side quality preview,
/// iOS 26 background continuation / pause-resume queue recovery, and safe single-batch original cleanup.
struct VideoCompressionView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(StatsStore.self) private var statsStore
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(TrashQueueStore.self) private var trashQueueStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(VideoCompressionService.self) private var service
    @Environment(SubscriptionManager.self) private var subscriptionManager

    @State private var selectedPreset: VideoCompressionPreset = .balanced1080p
    @State private var isShowingPaywall = false
    @State private var videos: [PhotoAssetItem] = []
    @State private var selectedIDs = Set<String>()
    @State private var isLoading = true
    @State private var previewClip: VideoQualityPreviewClip?
    @State private var previewingAssetID: String?
    @State private var deletedOriginalsCount: Int?

    private var selectedEstimatedSavings: Int64 {
        videos
            .filter { selectedIDs.contains($0.id) }
            .reduce(Int64(0)) { partial, item in
                let original = item.fileSizeBytes ?? 0
                let estimatedOut = selectedPreset.estimateOutputBytes(
                    originalBytes: original,
                    durationSeconds: item.duration,
                    pixelWidth: item.pixelWidth,
                    pixelHeight: item.pixelHeight
                )
                return partial + max(0, original - estimatedOut)
            }
    }

    private var allSelected: Bool {
        !videos.isEmpty && selectedIDs.count == videos.count
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.background.ignoresSafeArea()

            if isLoading {
                ProgressView("Loading Large Videos…")
                    .tint(Theme.accent)
            } else if videos.isEmpty {
                EmptyStateView(
                    systemImage: "video.slash",
                    title: "No Videos Found",
                    message: "Your library doesn't have any videos available for HEVC compression."
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        presetSelectorCard

                        if service.canResumeSavedQueue, let saved = service.queueState {
                            resumeQueueBanner(saved)
                        }

                        if service.isCompressing {
                            progressCard
                        }

                        if service.hasPendingOriginalsToClean {
                            pendingOriginalsBanner
                        }

                        if let error = service.lastErrorMessage {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Theme.warningAmber)
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.warningAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        LazyVStack(spacing: 10) {
                            ForEach(videos) { item in
                                videoRow(item)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 120)
                }
            }

            if !videos.isEmpty {
                bottomActionBar
            }
        }
        .navigationTitle("Compress Videos")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !videos.isEmpty && !service.isCompressing {
                    Button(allSelected ? "Clear" : "Select All") {
                        hapticManager.selectionChanged()
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(videos.map(\.id))
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
        }
        .sheet(item: $previewClip, onDismiss: {
            if let url = previewClip?.compressedURL {
                try? FileManager.default.removeItem(at: url)
            }
        }) { clip in
            VideoQualityPreviewSheet(clip: clip)
        }
        .sheet(isPresented: $isShowingPaywall) {
            PaywallView(contextMessage: ProFeatureGate.videoCompression.limitMessage)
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
            Text("\(deletedOriginalsCount ?? 0) original videos moved safely to Recently Deleted (recoverable for 30 days). Compressed HEVC copies keep your dates, GPS locations, audio, HDR, and albums.")
        }
        .task {
            await loadVideos()
        }
    }

    // MARK: - Preset Selector

    private var presetSelectorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HEVC Quality Preset")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .textCase(.uppercase)
                .tracking(0.4)

            Picker("Preset", selection: $selectedPreset) {
                ForEach(VideoCompressionPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .disabled(service.isCompressing)

            Text(selectedPreset.subtitle)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)

            Text("Tap Preview on any video to compare a real 5–8s Original vs. HEVC clip before encoding.")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private func resumeQueueBanner(_ state: VideoCompressionQueueState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(Theme.warningAmber)
                Text("Paused Compression Queue · \(state.remainingAssetIDs.count) left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }

            if let reason = state.pauseReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            HStack(spacing: 10) {
                Button {
                    hapticManager.selectionChanged()
                    Task { await service.resumeSavedQueue() }
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ctaForeground)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Theme.ctaBackground, in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())

                Button("Discard") {
                    hapticManager.selectionChanged()
                    service.discardSavedQueue()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warningAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.warningAmber.opacity(0.35), lineWidth: 0.75)
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(service.statusText.isEmpty ? "Compressing with HEVC…" : service.statusText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(Int((service.progress * 100).rounded()))%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.accent)
            }
            ProgressView(value: service.progress)
                .tint(Theme.accent)
            Text("If a compressed copy isn't smaller than the original, it is skipped automatically.")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accent.opacity(0.3), lineWidth: 0.75)
        }
    }

    private var pendingOriginalsBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.keepGreen)
                Text("\(service.pendingOriginalAssets.count) compressed \(service.pendingOriginalAssets.count == 1 ? "video" : "videos") saved")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }

            if service.pendingOriginalBytes > 0 && service.pendingCompressedBytes > 0 {
                let pct = Int(((Double(service.pendingReclaimableBytes) / Double(service.pendingOriginalBytes)) * 100.0).rounded())
                Text("\(ByteFormatter.string(from: service.pendingOriginalBytes)) → \(ByteFormatter.string(from: service.pendingCompressedBytes)) · Saved \(ByteFormatter.string(from: service.pendingReclaimableBytes)) (\(pct)%). Move originals to Recently Deleted or Trash Queue to reclaim space.")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text("Review your compressed copies, then move originals to Recently Deleted or Trash Queue to reclaim \(ByteFormatter.string(from: service.pendingReclaimableBytes)).")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            HStack(spacing: 10) {
                Button {
                    hapticManager.selectionChanged()
                    Task {
                        if let deleted = await service.deletePendingOriginals(
                            using: photoLibraryManager,
                            statsStore: statsStore,
                            smartListsStore: smartListsStore
                        ) {
                            hapticManager.batchDeleteSuccess()
                            deletedOriginalsCount = deleted
                            await loadVideos()
                        }
                    }
                } label: {
                    Label("Move Originals to Recently Deleted", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Theme.deleteRed, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(TactileButtonStyle())

                Button {
                    hapticManager.selectionChanged()
                    let items = service.pendingOriginalAssets.map { PhotoAssetItem(asset: $0) }
                    trashQueueStore.enqueue(items: items)
                    service.clearPendingOriginals()
                } label: {
                    Text("Queue")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Theme.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(TactileButtonStyle())
            }
        }
        .padding(14)
        .background(Theme.keepGreen.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.keepGreen.opacity(0.35), lineWidth: 0.75)
        }
    }

    private func videoRow(_ item: PhotoAssetItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        let originalBytes = item.fileSizeBytes ?? 0
        let estimatedBytes = selectedPreset.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: item.duration,
            pixelWidth: item.pixelWidth,
            pixelHeight: item.pixelHeight
        )
        let savings = max(0, originalBytes - estimatedBytes)
        let isLoadingThisPreview = previewingAssetID == item.id && service.isGeneratingPreview

        return HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? Theme.accent : Theme.textTertiary)

            AssetThumbnailView(
                asset: item.asset,
                targetSize: CGSize(width: 180, height: 180),
                fallbackSystemImage: "video.fill"
            )
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                Text(formatDuration(item.duration))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .padding(4)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("\(ByteFormatter.string(from: originalBytes)) → Est. \(ByteFormatter.string(from: estimatedBytes))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                Text("Save Est. \(ByteFormatter.string(from: savings)) · \(item.pixelWidth)×\(item.pixelHeight)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.keepGreen)
                    .lineLimit(1)

                if let date = item.creationDate {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }
            }

            Spacer(minLength: 4)

            Button {
                hapticManager.selectionChanged()
                previewingAssetID = item.id
                Task {
                    let clip = await service.generateQualityPreview(for: item.asset, preset: selectedPreset)
                    previewingAssetID = nil
                    if let clip {
                        previewClip = clip
                    }
                }
            } label: {
                if isLoadingThisPreview {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 62, height: 30)
                } else {
                    Text("Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
            }
            .buttonStyle(TactileButtonStyle())
            .disabled(service.isGeneratingPreview || service.isCompressing)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? Theme.accent.opacity(0.45) : Theme.hairline, lineWidth: isSelected ? 1 : 0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !service.isCompressing else { return }
            hapticManager.selectionChanged()
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(selectedIDs.count) selected")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)

                Text(selectedEstimatedSavings > 0
                     ? "Est. \(ByteFormatter.string(from: selectedEstimatedSavings)) saved"
                     : "Select videos to compress")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            if service.isCompressing {
                Button {
                    hapticManager.selectionChanged()
                    service.cancelCompression()
                } label: {
                    Text("Pause")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.warningAmber)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(Theme.warningAmber.opacity(0.14), in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            } else {
                Button {
                    hapticManager.selectionChanged()
                    let chosen = videos
                        .filter { selectedIDs.contains($0.id) }
                        .map(\.asset)
                    guard subscriptionManager.canUse(.videoCompression, count: chosen.count) else {
                        isShowingPaywall = true
                        return
                    }
                    subscriptionManager.recordUsage(of: .videoCompression, count: chosen.count)
                    Task {
                        await service.startBatchCompression(assets: chosen, preset: selectedPreset)
                        selectedIDs.removeAll()
                    }
                } label: {
                    Label("Compress HEVC", systemImage: "film.stack")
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

    private func loadVideos() async {
        isLoading = true
        let allLarge = await photoLibraryManager.fetchAssets(for: .largeFiles)
        videos = allLarge.filter { $0.mediaType == .video }
        isLoading = false
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Real side-by-side 5–10 second Original vs. Compressed HEVC comparison sheet.
private struct VideoQualityPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let clip: VideoQualityPreviewClip

    @State private var originalPlayer: AVPlayer?
    @State private var compressedPlayer: AVPlayer?
    @State private var isPlaying = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Original")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                        Text(ByteFormatter.string(from: clip.originalBytes))
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(Theme.textPrimary)
                    }

                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(clip.preset.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.keepGreen)
                        Text("Est. \(ByteFormatter.string(from: clip.estimatedFullCompressedBytes))")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(Theme.keepGreen)
                    }

                    Spacer()

                    Text("\(Int(clip.clipDurationSeconds.rounded()))s sample")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.elevatedSurface, in: Capsule())
                }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                HStack(spacing: 10) {
                    VStack(spacing: 6) {
                        Text("ORIGINAL")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.textSecondary)

                        if let originalPlayer {
                            VideoPlayer(player: originalPlayer)
                                .aspectRatio(9.0 / 14.0, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Theme.surface)
                                .aspectRatio(9.0 / 14.0, contentMode: .fit)
                                .overlay {
                                    Text("Original clip unavailable")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textTertiary)
                                }
                        }
                    }

                    VStack(spacing: 6) {
                        Text("HEVC COMPRESSED")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.keepGreen)

                        if let compressedPlayer {
                            VideoPlayer(player: compressedPlayer)
                                .aspectRatio(9.0 / 14.0, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }

                Button {
                    togglePlayback()
                } label: {
                    Label(isPlaying ? "Pause Both" : "Play Side-by-Side", systemImage: isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ctaForeground)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Theme.ctaBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(TactileButtonStyle())

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Quality Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        stopPlayers()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            setupPlayers()
        }
        .onDisappear {
            stopPlayers()
        }
    }

    private func setupPlayers() {
        let comp = AVPlayer(url: clip.compressedURL)
        comp.isMuted = true
        compressedPlayer = comp

        if let origURL = clip.originalURL {
            let orig = AVPlayer(url: origURL)
            orig.isMuted = true
            let startTime = CMTime(seconds: clip.clipStartSeconds, preferredTimescale: 600)
            orig.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero)
            originalPlayer = orig
        }
        togglePlayback()
    }

    private func togglePlayback() {
        if isPlaying {
            originalPlayer?.pause()
            compressedPlayer?.pause()
            isPlaying = false
        } else {
            let startTime = CMTime(seconds: clip.clipStartSeconds, preferredTimescale: 600)
            originalPlayer?.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero)
            compressedPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            originalPlayer?.play()
            compressedPlayer?.play()
            isPlaying = true
        }
    }

    private func stopPlayers() {
        originalPlayer?.pause()
        compressedPlayer?.pause()
        isPlaying = false
    }
}
