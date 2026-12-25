import AVFoundation
import BackgroundTasks
import CoreLocation
import Foundation
import Observation
import os
import Photos
import UIKit
import UserNotifications

/// HEVC video compression presets balancing visual fidelity and storage reduction.
enum VideoCompressionPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case balanced1080p
    case highQualityOriginal
    case spaceSaver

    var id: String { rawValue }

    var title: String {
        switch self {
        case .balanced1080p: return String(localized: "Balanced 1080p")
        case .highQualityOriginal: return String(localized: "High Quality")
        case .spaceSaver: return String(localized: "Space Saver")
        }
    }

    var subtitle: String {
        switch self {
        case .balanced1080p: return String(localized: "1080p HEVC · Best size/quality balance")
        case .highQualityOriginal: return String(localized: "Original resolution HEVC · Preserves 4K/HDR")
        case .spaceSaver: return String(localized: "Compact 720p HEVC · Maximum storage freed")
        }
    }

    var avExportPresetName: String {
        switch self {
        case .balanced1080p: return AVAssetExportPresetHEVC1920x1080
        case .highQualityOriginal: return AVAssetExportPresetHEVCHighestQuality
        case .spaceSaver: return AVAssetExportPreset1280x720
        }
    }

    var fallbackExportPresetName: String {
        switch self {
        case .balanced1080p: return AVAssetExportPreset1920x1080
        case .highQualityOriginal: return AVAssetExportPresetHighestQuality
        case .spaceSaver: return AVAssetExportPresetMediumQuality
        }
    }

    /// Ceiling video bitrate in bits per second for bitrate-controlled HEVC `AVAssetWriter`.
    var targetBitsPerSecond: Double {
        switch self {
        case .balanced1080p: return 4_200_000        // ~4.2 Mbps 1080p HEVC
        case .highQualityOriginal: return 8_500_000  // ~8.5 Mbps HEVC (up to 11 Mbps for 4K)
        case .spaceSaver: return 1_800_000           // ~1.8 Mbps 720p HEVC
        }
    }

    /// Maximum long-edge resolution in pixels (`nil` preserves original resolution).
    var maxLongEdgePixels: Int? {
        switch self {
        case .balanced1080p: return 1920
        case .highQualityOriginal: return nil
        case .spaceSaver: return 1280
        }
    }

    /// Conservative bitrate reduction ratio relative to the source video's own bitrate
    /// so already-compact videos are never bloated and estimates match `AVAssetWriter` output.
    var maxBitrateRatio: Double {
        switch self {
        case .balanced1080p: return 0.58
        case .highQualityOriginal: return 0.72
        case .spaceSaver: return 0.42
        }
    }

    /// Exact target audio bitrate used by both the estimator and `AVAssetWriter` AAC input.
    nonisolated static let targetAudioBitsPerSecond: Double = 128_000

    /// Computes the exact target video bitrate (bps) fed into `AVAssetWriter` AND used for UI size estimation.
    nonisolated func effectiveVideoBitrate(
        originalBytes: Int64,
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Double {
        let safeDuration = max(1.0, durationSeconds)
        let ceiling: Double
        if self == .highQualityOriginal {
            let maxEdge = max(pixelWidth, pixelHeight)
            ceiling = maxEdge >= 3000 ? 11_000_000 : (maxEdge >= 1800 ? 7_500_000 : 4_800_000)
        } else {
            ceiling = targetBitsPerSecond
        }

        guard originalBytes > 0 else { return ceiling }
        let originalTotalBps = (Double(originalBytes) * 8.0) / safeDuration
        let originalVideoBps = max(350_000, originalTotalBps - Self.targetAudioBitsPerSecond)
        let ratioTarget = originalVideoBps * maxBitrateRatio
        return max(350_000, min(ceiling, ratioTarget))
    }

    /// Computes even-aligned target video dimensions preserving aspect ratio (required by VideoToolbox HEVC).
    nonisolated func targetDimensions(pixelWidth: Int, pixelHeight: Int) -> (width: Int, height: Int) {
        let safeW = max(16, pixelWidth)
        let safeH = max(16, pixelHeight)
        guard let maxEdge = maxLongEdgePixels else {
            return (max(16, safeW & ~1), max(16, safeH & ~1))
        }
        let currentMax = max(safeW, safeH)
        guard currentMax > maxEdge else {
            return (max(16, safeW & ~1), max(16, safeH & ~1))
        }
        let scale = Double(maxEdge) / Double(currentMax)
        let scaledW = max(16, Int((Double(safeW) * scale).rounded()) & ~1)
        let scaledH = max(16, Int((Double(safeH) * scale).rounded()) & ~1)
        return (scaledW, scaledH)
    }

    /// Estimates output file size in bytes using the exact same target bitrate passed to `AVAssetWriter`.
    nonisolated func estimateOutputBytes(
        originalBytes: Int64,
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Int64 {
        guard originalBytes > 0 else { return 0 }
        let safeDuration = max(1.0, durationSeconds)
        let videoBps = effectiveVideoBitrate(
            originalBytes: originalBytes,
            durationSeconds: safeDuration,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
        // Include 128 kbps AAC audio + ~4% MP4/MOV container overhead.
        let totalBps = videoBps + Self.targetAudioBitsPerSecond
        let estimated = Int64(((totalBps / 8.0) * safeDuration) * 1.04)
        return max(120_000, min(originalBytes, estimated))
    }
}

/// Real 5–10 second side-by-side preview clip comparing Original vs. Compressed HEVC video.
struct VideoQualityPreviewClip: Identifiable, Sendable {
    let id = UUID()
    let assetID: String
    let originalURL: URL?
    let compressedURL: URL
    let preset: VideoCompressionPreset
    let clipStartSeconds: Double
    let clipDurationSeconds: Double
    let originalBytes: Int64
    let estimatedFullCompressedBytes: Int64
    let sampleCompressedBytes: Int64
}

/// Persisted batch queue state supporting clean pause/resume across iOS background task interruptions.
struct VideoCompressionQueueState: Codable, Equatable, Sendable {
    var preset: VideoCompressionPreset
    var orderedAssetIDs: [String]
    var completedAssetIDs: [String]
    var skippedAssetIDs: [String]
    var failedAssetIDs: [String]
    var activeAssetID: String?
    var reclaimableBytes: Int64
    var isPaused: Bool
    var pauseReason: String?
    var updatedAt: Date

    init(
        preset: VideoCompressionPreset = .balanced1080p,
        orderedAssetIDs: [String] = [],
        completedAssetIDs: [String] = [],
        skippedAssetIDs: [String] = [],
        failedAssetIDs: [String] = [],
        activeAssetID: String? = nil,
        reclaimableBytes: Int64 = 0,
        isPaused: Bool = false,
        pauseReason: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.preset = preset
        self.orderedAssetIDs = orderedAssetIDs
        self.completedAssetIDs = completedAssetIDs
        self.skippedAssetIDs = skippedAssetIDs
        self.failedAssetIDs = failedAssetIDs
        self.activeAssetID = activeAssetID
        self.reclaimableBytes = max(0, reclaimableBytes)
        self.isPaused = isPaused
        self.pauseReason = pauseReason
        self.updatedAt = updatedAt
    }

    /// Items still awaiting compression (excludes completed, skipped, and permanently failed items).
    var remainingAssetIDs: [String] {
        let finished = Set(completedAssetIDs).union(skippedAssetIDs).union(failedAssetIDs)
        return orderedAssetIDs.filter { !finished.contains($0) }
    }

    var isFinished: Bool {
        remainingAssetIDs.isEmpty
    }

    var progressFraction: Double {
        guard !orderedAssetIDs.isEmpty else { return 0 }
        let done = orderedAssetIDs.count - remainingAssetIDs.count
        return min(1.0, max(0.0, Double(done) / Double(orderedAssetIDs.count)))
    }

    mutating func beginItem(_ assetID: String) {
        activeAssetID = assetID
        isPaused = false
        pauseReason = nil
        updatedAt = Date()
    }

    mutating func markCompleted(_ assetID: String, savedBytes: Int64) {
        if !completedAssetIDs.contains(assetID) {
            completedAssetIDs.append(assetID)
        }
        reclaimableBytes += max(0, savedBytes)
        if activeAssetID == assetID {
            activeAssetID = nil
        }
        updatedAt = Date()
    }

    mutating func markSkipped(_ assetID: String) {
        if !skippedAssetIDs.contains(assetID) {
            skippedAssetIDs.append(assetID)
        }
        if activeAssetID == assetID {
            activeAssetID = nil
        }
        updatedAt = Date()
    }

    mutating func markFailed(_ assetID: String) {
        if !failedAssetIDs.contains(assetID) {
            failedAssetIDs.append(assetID)
        }
        if activeAssetID == assetID {
            activeAssetID = nil
        }
        updatedAt = Date()
    }

    /// Preserves completed items and resets any interrupted active item so it restarts cleanly on resume.
    mutating func pauseForInterruption(reason: String) {
        activeAssetID = nil
        isPaused = !remainingAssetIDs.isEmpty
        pauseReason = isPaused ? reason : nil
        updatedAt = Date()
    }
}

/// AVFoundation HEVC video compression service with real 5–10s quality preview clips,
/// output-larger-than-original safety guard, metadata/album preservation, single-batch
/// original cleanup, and iOS 26+ `BGContinuedProcessingTask` background continuation.
@Observable
@MainActor
final class VideoCompressionService {
    static let backgroundTaskWildcardIdentifier = "com.matinarslan.swipeclean.videocompression.*"
    static let backgroundTaskPrefix = "com.matinarslan.swipeclean.videocompression."

    private(set) var isCompressing = false
    private(set) var isGeneratingPreview = false
    private(set) var progress: Double = 0
    private(set) var statusText: String = ""
    private(set) var queueState: VideoCompressionQueueState?
    private(set) var pendingOriginalAssets: [PHAsset] = []
    private(set) var pendingOriginalBytes: Int64 = 0
    private(set) var pendingCompressedBytes: Int64 = 0
    private(set) var pendingReclaimableBytes: Int64 = 0
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let queueStorageKey: String
    @ObservationIgnored private var compressionTask: Task<Void, Never>?
    @ObservationIgnored private static weak var activeBackgroundService: VideoCompressionService?
    @ObservationIgnored private static var registeredContinuedTaskIDs: Set<String> = []

    init(
        userDefaults: UserDefaults = .standard,
        queueStorageKey: String = "com.swipeclean.videocompression.queue.v1"
    ) {
        self.userDefaults = userDefaults
        self.queueStorageKey = queueStorageKey
        self.queueState = Self.loadQueueState(from: userDefaults, key: queueStorageKey)
        if let saved = self.queueState, !saved.remainingAssetIDs.isEmpty {
            self.progress = saved.progressFraction
            self.statusText = saved.pauseReason ?? "Paused · \(saved.remainingAssetIDs.count) remaining"
        }
    }

    var canResumeSavedQueue: Bool {
        !isCompressing && (queueState?.isPaused == true) && !(queueState?.remainingAssetIDs.isEmpty ?? true)
    }

    var hasPendingOriginalsToClean: Bool {
        !pendingOriginalAssets.isEmpty
    }

    // MARK: - Pure Safety Guards & Sample Clip Range Helpers

    /// Safety guard: abort/skip if the compressed output is not strictly smaller than the original.
    nonisolated static func shouldAcceptCompressedOutput(
        originalBytes: Int64,
        compressedBytes: Int64
    ) -> Bool {
        guard originalBytes > 0, compressedBytes > 0 else { return false }
        return compressedBytes < originalBytes
    }

    /// Computes a 5–10 second sample window for visual quality comparison before full encoding.
    nonisolated static func sampleClipRange(totalDurationSeconds: TimeInterval) -> (start: Double, duration: Double) {
        guard totalDurationSeconds > 0 else { return (0, 0) }
        if totalDurationSeconds <= 6.0 {
            return (0, totalDurationSeconds)
        }
        let targetDuration = min(8.0, max(5.0, totalDurationSeconds * 0.25))
        let maxStart = max(0, totalDurationSeconds - targetDuration)
        let preferredStart = min(maxStart, totalDurationSeconds * 0.20)
        return (preferredStart, targetDuration)
    }

    // MARK: - iOS 26+ BGContinuedProcessingTask Registration

    /// No-op hook retained for app launch compatibility: iOS 26 `BGContinuedProcessingTask`
    /// identifiers matching the Info.plist wildcard are explicitly exempt from launch-time
    /// registration and MUST be registered with their exact concrete run ID right before submit.
    static func registerBackgroundContinuationHandlerIfAvailable() {
        // Concrete continued-processing task IDs are registered on demand per batch run.
    }

    @available(iOS 26.0, *)
    private static func handleContinuedProcessingTask(_ task: BGContinuedProcessingTask) async {
        guard let service = activeBackgroundService else {
            task.setTaskCompleted(success: false)
            return
        }

        let currentQueue = service.queueState
        let total = max(1, currentQueue?.orderedAssetIDs.count ?? 1)
        task.progress.totalUnitCount = Int64(total * 100)
        let alreadyDone = total - (currentQueue?.remainingAssetIDs.count ?? 0)
        task.progress.completedUnitCount = Int64(alreadyDone * 100)

        task.expirationHandler = {
            Task { @MainActor in
                service.pauseForSystemInterruption(
                    reason: "Paused by iOS — tap Resume to continue remaining videos"
                )
            }
        }

        await service.executeQueue(
            onItemProgress: { fraction, subtitle in
                task.progress.totalUnitCount = 1000
                task.progress.completedUnitCount = Int64((fraction * 1000.0).rounded())
                task.updateTitle("Compressing Videos", subtitle: subtitle)
            }
        )

        let finishedCleanly = service.queueState == nil || service.queueState?.isFinished == true
        task.setTaskCompleted(success: finishedCleanly)
    }

    // MARK: - Real 5–10s Quality Preview

    /// Encodes a real 5–10s sample clip using the selected HEVC preset so the user can visually
    /// compare original vs. compressed quality side-by-side before committing a full encode.
    func generateQualityPreview(
        for asset: PHAsset,
        preset: VideoCompressionPreset
    ) async -> VideoQualityPreviewClip? {
        guard !isGeneratingPreview else { return nil }
        isGeneratingPreview = true
        lastErrorMessage = nil
        defer { isGeneratingPreview = false }

        let sendable = SendableVideoAsset(asset: asset)
        do {
            return try await Self.exportSamplePreviewClip(asset: sendable.asset, preset: preset)
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Batch Compression & Pause/Resume

    func startBatchCompression(
        assets: [PHAsset],
        preset: VideoCompressionPreset
    ) async {
        guard !isCompressing, !assets.isEmpty else { return }

        let ids = assets.map(\.localIdentifier)
        let initialState = VideoCompressionQueueState(
            preset: preset,
            orderedAssetIDs: ids,
            isPaused: false
        )
        queueState = initialState
        persistQueueState()
        pendingOriginalAssets = []
        pendingOriginalBytes = 0
        pendingCompressedBytes = 0
        pendingReclaimableBytes = 0
        lastErrorMessage = nil

        await runOrSubmitContinuedQueue()
    }

    func resumeSavedQueue() async {
        guard !isCompressing, let state = queueState, !state.remainingAssetIDs.isEmpty else { return }
        var resumed = state
        resumed.isPaused = false
        resumed.pauseReason = nil
        queueState = resumed
        persistQueueState()
        lastErrorMessage = nil

        await runOrSubmitContinuedQueue()
    }

    func cancelCompression() {
        compressionTask?.cancel()
        compressionTask = nil
        isCompressing = false
        if var state = queueState {
            state.pauseForInterruption(reason: "Compression paused — tap Resume to continue")
            queueState = state
            persistQueueState()
            statusText = state.pauseReason ?? "Compression paused"
        }
    }

    func discardSavedQueue() {
        compressionTask?.cancel()
        compressionTask = nil
        isCompressing = false
        queueState = nil
        clearPersistedQueueState()
        statusText = ""
        progress = 0
    }

    func clearPendingOriginals() {
        pendingOriginalAssets = []
        pendingOriginalBytes = 0
        pendingCompressedBytes = 0
        pendingReclaimableBytes = 0
    }

    func pauseForSystemInterruption(reason: String) {
        compressionTask?.cancel()
        compressionTask = nil
        isCompressing = false
        if var state = queueState {
            state.pauseForInterruption(reason: reason)
            queueState = state
            persistQueueState()
        }
        statusText = reason
        notifyResumeIfPermitted(remainingCount: queueState?.remainingAssetIDs.count ?? 0)
    }

    /// Single native batch confirmation moving original uncompressed videos to Recently Deleted.
    @discardableResult
    func deletePendingOriginals(
        using photoLibraryManager: PhotoLibraryManager,
        statsStore: StatsStore,
        smartListsStore: SmartListsStore
    ) async -> Int? {
        guard !pendingOriginalAssets.isEmpty else { return nil }
        let originals = pendingOriginalAssets
        let savedBytes = pendingReclaimableBytes
        let deletedIDs = Set(originals.map(\.localIdentifier))

        do {
            let deletedCount = try await photoLibraryManager.deleteAssets(originals)
            statsStore.recordBatchDeletion(
                photosCount: 0,
                videosCount: deletedCount,
                photoBytes: 0,
                videoBytes: savedBytes
            )
            smartListsStore.removeDeletedAssets(ids: deletedIDs)
            pendingOriginalAssets = []
            pendingOriginalBytes = 0
            pendingCompressedBytes = 0
            pendingReclaimableBytes = 0
            statusText = "Moved \(deletedCount) original \(deletedCount == 1 ? "video" : "videos") to Recently Deleted"
            return deletedCount
        } catch PhotoLibraryError.userCancelled {
            return nil
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Execution Core

    private func runOrSubmitContinuedQueue() async {
        Self.activeBackgroundService = self
        // Execute directly at userInitiated priority with UIBackgroundTask protection and
        // screen-idle guard so foreground hardware HEVC encoding runs at full speed without
        // iOS background-scheduler stalls or premature expiration.
        await executeQueue(onItemProgress: nil)
    }

    private func executeQueue(
        onItemProgress: (@MainActor (Double, String) -> Void)?
    ) async {
        guard !isCompressing, let initialState = queueState else { return }
        let remainingIDs = initialState.remainingAssetIDs
        guard !remainingIDs.isEmpty else {
            clearPersistedQueueState()
            return
        }

        isCompressing = true
        UIApplication.shared.isIdleTimerDisabled = true
        let preset = initialState.preset
        let totalCount = initialState.orderedAssetIDs.count

        // Universal background-time protection so brief app switches never kill an active encode.
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "SwipeCleanHEVCCompression") { [weak self] in
            Task { @MainActor [weak self] in
                self?.pauseForSystemInterruption(
                    reason: "Paused in background — tap Resume to continue remaining videos"
                )
            }
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }

            for assetID in remainingIDs {
                if Task.isCancelled { break }

                var state = self.queueState ?? initialState
                let completedSoFar = totalCount - state.remainingAssetIDs.count
                state.beginItem(assetID)
                self.queueState = state
                self.persistQueueState()

                let baseLabel = "Compressing video \(completedSoFar + 1) of \(totalCount)…"
                self.statusText = baseLabel
                let baseFraction = Double(completedSoFar) / Double(max(1, totalCount))
                self.progress = baseFraction
                onItemProgress?(baseFraction, baseLabel)

                let phAsset = await Task.detached(priority: .userInitiated) {
                    Self.fetchSingleAsset(localIdentifier: assetID)
                }.value
                guard let phAsset else {
                    state.markSkipped(assetID)
                    self.queueState = state
                    self.persistQueueState()
                    continue
                }

                do {
                    let result = try await Self.compressAndSaveVideo(
                        asset: phAsset,
                        preset: preset,
                        onStatus: { [weak self] status in
                            Task { @MainActor [weak self] in
                                guard let self, self.isCompressing else { return }
                                self.statusText = status
                            }
                        },
                        onProgress: { [weak self] itemFraction in
                            Task { @MainActor [weak self] in
                                guard let self, self.isCompressing else { return }
                                let overall = min(
                                    0.99,
                                    (Double(completedSoFar) + itemFraction) / Double(max(1, totalCount))
                                )
                                self.progress = overall
                                onItemProgress?(overall, self.statusText)
                            }
                        }
                    )
                    if result.accepted {
                        state.markCompleted(assetID, savedBytes: result.savedBytes)
                        self.pendingOriginalAssets.append(phAsset)
                        self.pendingOriginalBytes += result.originalBytes
                        self.pendingCompressedBytes += result.compressedBytes
                        self.pendingReclaimableBytes += result.savedBytes
                    } else {
                        state.markSkipped(assetID)
                    }
                    self.queueState = state
                    self.persistQueueState()
                } catch is CancellationError {
                    state.pauseForInterruption(reason: "Compression paused — tap Resume to continue")
                    self.queueState = state
                    self.persistQueueState()
                    break
                } catch {
                    state.markFailed(assetID)
                    self.lastErrorMessage = error.localizedDescription
                    self.queueState = state
                    self.persistQueueState()
                }

                let updatedDone = totalCount - (self.queueState?.remainingAssetIDs.count ?? 0)
                let updatedFraction = Double(updatedDone) / Double(max(1, totalCount))
                self.progress = updatedFraction
                onItemProgress?(updatedFraction, "Completed \(updatedDone) of \(totalCount)")
            }

            if let finalState = self.queueState {
                if finalState.isFinished {
                    let saved = finalState.reclaimableBytes
                    let converted = finalState.completedAssetIDs.count
                    let skipped = finalState.skippedAssetIDs.count
                    self.progress = 1.0
                    if converted > 0 {
                        self.statusText = "Compressed \(converted) \(converted == 1 ? "video" : "videos") · \(ByteFormatter.string(from: saved)) saved"
                    } else if skipped > 0 {
                        self.statusText = "Skipped \(skipped) \(skipped == 1 ? "video" : "videos") (already optimal)"
                    } else {
                        self.statusText = "Compression finished"
                    }
                    self.clearPersistedQueueState()
                    self.queueState = nil
                }
            }
        }

        compressionTask = task
        await task.value
        compressionTask = nil
        isCompressing = false
        UIApplication.shared.isIdleTimerDisabled = false

        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    // MARK: - Persistence Helpers

    private func persistQueueState() {
        guard let queueState, let data = try? JSONEncoder().encode(queueState) else { return }
        userDefaults.set(data, forKey: queueStorageKey)
    }

    private func clearPersistedQueueState() {
        userDefaults.removeObject(forKey: queueStorageKey)
    }

    private static func loadQueueState(
        from defaults: UserDefaults,
        key: String
    ) -> VideoCompressionQueueState? {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(VideoCompressionQueueState.self, from: data) else {
            return nil
        }
        return decoded
    }

    private func notifyResumeIfPermitted(remainingCount: Int) {
        guard remainingCount > 0 else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = "Video Compression Paused"
            content.body = "\(remainingCount) \(remainingCount == 1 ? "video" : "videos") remaining. Open SwipeClean to resume."
            let request = UNNotificationRequest(
                identifier: "com.swipeclean.videocompression.resume",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
    }

    // MARK: - Private AVFoundation & PhotoKit Workers

    private struct SendableVideoAsset: @unchecked Sendable {
        let asset: PHAsset
    }

    private struct SingleVideoCompressionResult: Sendable {
        let accepted: Bool
        let originalBytes: Int64
        let compressedBytes: Int64
        let savedBytes: Int64
    }

    private enum CompressionError: LocalizedError {
        case unavailableVideoAsset
        case unsupportedExportPreset
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .unavailableVideoAsset:
                return "Video could not be loaded from Photos or iCloud."
            case .unsupportedExportPreset:
                return "HEVC export preset is not supported for this video."
            case .exportFailed(let reason):
                return reason
            }
        }
    }

    private nonisolated static func fetchSingleAsset(localIdentifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
    }

    private nonisolated static func fetchAVAsset(
        for phAsset: PHAsset,
        onDownloadProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> AVAsset {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.progressHandler = { progress, _, _, _ in
            onDownloadProgress?(progress)
        }

        let requestIDBox = OSAllocatedUnfairLock<PHImageRequestID>(initialState: PHInvalidImageRequestID)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let reqID = PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, info in
                    let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                        if alreadyResumed { return false }
                        alreadyResumed = true
                        return true
                    }
                    guard shouldResume else { return }

                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let error = info?[PHImageErrorKey] as? Error {
                        continuation.resume(throwing: error)
                        return
                    }
                    if let avAsset {
                        continuation.resume(returning: avAsset)
                    } else {
                        continuation.resume(throwing: CompressionError.unavailableVideoAsset)
                    }
                }
                requestIDBox.withLock { $0 = reqID }
            }
        } onCancel: {
            let id = requestIDBox.withLock { $0 }
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
        }
    }

    private nonisolated static func exportSamplePreviewClip(
        asset: PHAsset,
        preset: VideoCompressionPreset
    ) async throws -> VideoQualityPreviewClip {
        let avAsset = try await fetchAVAsset(for: asset)
        let originalBytes = PhotoLibraryManager.computeFileSize(for: asset)
        let totalDuration = max(1.0, asset.duration)
        let window = sampleClipRange(totalDurationSeconds: totalDuration)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwipeCleanVideoPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("preview-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: outputURL)

        let timeRange = CMTimeRange(
            start: CMTime(seconds: window.start, preferredTimescale: 600),
            duration: CMTime(seconds: window.duration, preferredTimescale: 600)
        )

        let targetBitrate = preset.effectiveVideoBitrate(
            originalBytes: originalBytes,
            durationSeconds: totalDuration,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )
        let estimatedFullBytes = preset.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: totalDuration,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )

        let compressedSampleBytes = try await encodeHEVC(
            avAsset: avAsset,
            preset: preset,
            targetVideoBitrate: targetBitrate,
            estimatedTotalBytes: Int64(Double(estimatedFullBytes) * (window.duration / totalDuration)),
            outputURL: outputURL,
            timeRange: timeRange,
            onProgress: nil
        )

        let originalURL = (avAsset as? AVURLAsset)?.url

        return VideoQualityPreviewClip(
            assetID: asset.localIdentifier,
            originalURL: originalURL,
            compressedURL: outputURL,
            preset: preset,
            clipStartSeconds: window.start,
            clipDurationSeconds: window.duration,
            originalBytes: originalBytes,
            estimatedFullCompressedBytes: estimatedFullBytes,
            sampleCompressedBytes: compressedSampleBytes
        )
    }

    private nonisolated static func compressAndSaveVideo(
        asset: PHAsset,
        preset: VideoCompressionPreset,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SingleVideoCompressionResult {
        let avAsset = try await fetchAVAsset(for: asset) { dlProgress in
            if dlProgress > 0 && dlProgress < 0.99 {
                let pct = Int((dlProgress * 100).rounded())
                onStatus?("Downloading from iCloud (\(pct)%)…")
                onProgress?(dlProgress * 0.25)
            }
        }
        try Task.checkCancellation()

        let originalBytes = PhotoLibraryManager.computeFileSize(for: asset)
        let durationSeconds = max(1.0, asset.duration)
        let albumIDs = fetchContainingUserAlbumIDs(for: asset)

        let targetBitrate = preset.effectiveVideoBitrate(
            originalBytes: originalBytes,
            durationSeconds: durationSeconds,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )
        let estimatedTargetBytes = preset.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: durationSeconds,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwipeCleanVideoEncode", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("hevc-\(UUID().uuidString).mov")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        onStatus?("Encoding HEVC…")
        let compressedBytes = try await encodeHEVC(
            avAsset: avAsset,
            preset: preset,
            targetVideoBitrate: targetBitrate,
            estimatedTotalBytes: estimatedTargetBytes,
            outputURL: outputURL,
            timeRange: nil,
            onProgress: { encodeFraction in
                let pct = Int((encodeFraction * 100).rounded())
                onStatus?("Encoding HEVC (\(pct)%)…")
                onProgress?(encodeFraction)
            }
        )

        // Safety Guard: abort/skip automatically if compressed output is not smaller than original.
        guard shouldAcceptCompressedOutput(originalBytes: originalBytes, compressedBytes: compressedBytes) else {
            return SingleVideoCompressionResult(
                accepted: false,
                originalBytes: originalBytes,
                compressedBytes: compressedBytes,
                savedBytes: 0
            )
        }

        onStatus?("Saving to Photos…")
        try await saveCompressedVideo(
            fileURL: outputURL,
            creationDate: asset.creationDate,
            location: asset.location,
            isFavorite: asset.isFavorite,
            albumIDs: albumIDs
        )

        return SingleVideoCompressionResult(
            accepted: true,
            originalBytes: originalBytes,
            compressedBytes: compressedBytes,
            savedBytes: max(0, originalBytes - compressedBytes)
        )
    }

    /// Hardware-accelerated bitrate-controlled HEVC encoder using `AVAssetReader` + `AVAssetWriter`
    /// so actual compressed file size closely matches the UI estimate and frames pump smoothly without freezes.
    /// Falls back cleanly to `AVAssetExportSession` (with `fileLengthLimit`) for exotic compositions.
    private nonisolated static func encodeHEVC(
        avAsset: AVAsset,
        preset: VideoCompressionPreset,
        targetVideoBitrate: Double,
        estimatedTotalBytes: Int64,
        outputURL: URL,
        timeRange: CMTimeRange?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> Int64 {
        do {
            return try await transcodeWithAssetWriter(
                avAsset: avAsset,
                preset: preset,
                targetVideoBitrate: targetVideoBitrate,
                outputURL: outputURL,
                timeRange: timeRange,
                onProgress: onProgress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Clean up any partial file before attempting bounded export-session fallback.
            try? FileManager.default.removeItem(at: outputURL)
            return try await runFallbackExportSession(
                avAsset: avAsset,
                preset: preset,
                fileLengthLimit: estimatedTotalBytes > 0 ? Int64(Double(estimatedTotalBytes) * 1.12) : nil,
                outputURL: outputURL,
                timeRange: timeRange,
                onProgress: onProgress
            )
        }
    }

    private nonisolated static func transcodeWithAssetWriter(
        avAsset: AVAsset,
        preset: VideoCompressionPreset,
        targetVideoBitrate: Double,
        outputURL: URL,
        timeRange: CMTimeRange?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> Int64 {
        let videoTracks = try await avAsset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw CompressionError.unavailableVideoAsset
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let assetDuration = try await avAsset.load(.duration)
        let audioTracks = (try? await avAsset.loadTracks(withMediaType: .audio)) ?? []

        let dims = preset.targetDimensions(
            pixelWidth: Int(abs(naturalSize.width).rounded()),
            pixelHeight: Int(abs(naturalSize.height).rounded())
        )

        let reader = try AVAssetReader(asset: avAsset)
        if let timeRange {
            reader.timeRange = timeRange
        }

        let videoReaderSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        ]
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: videoReaderSettings)
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw CompressionError.unsupportedExportPreset
        }
        reader.add(videoOutput)

        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        writer.shouldOptimizeForNetworkUse = true

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: Int(max(350_000, targetVideoBitrate).rounded()),
            AVVideoExpectedSourceFrameRateKey: 30,
            AVVideoAllowFrameReorderingKey: true
        ]
        let videoWriterSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: dims.width,
            AVVideoHeightKey: dims.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = preferredTransform
        guard writer.canAdd(videoInput) else {
            throw CompressionError.unsupportedExportPreset
        }
        writer.add(videoInput)

        // Optional audio track transcoding (downmixes 4-ch Spatial Audio / 48 kHz cleanly to stereo AAC 128 kbps)
        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let audioTrack = audioTracks.first {
            let audioReadSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioReadSettings)
            aOut.alwaysCopiesSampleData = false

            let audioWriteSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVEncoderBitRateKey: Int(VideoCompressionPreset.targetAudioBitsPerSecond),
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioWriteSettings)
            aIn.expectsMediaDataInRealTime = false

            if reader.canAdd(aOut) && writer.canAdd(aIn) {
                reader.add(aOut)
                writer.add(aIn)
                audioOutput = aOut
                audioInput = aIn
            }
        }

        let startSeconds = timeRange?.start.seconds ?? 0
        let totalSeconds = max(
            0.25,
            timeRange?.duration.seconds ?? assetDuration.seconds
        )

        guard reader.startReading(), writer.startWriting() else {
            throw CompressionError.exportFailed(
                reader.error?.localizedDescription ?? writer.error?.localizedDescription ?? "Unable to start HEVC encoder."
            )
        }

        let sessionStartTime = timeRange?.start ?? .zero
        writer.startSession(atSourceTime: sessionStartTime)

        final class WriterSessionBox: @unchecked Sendable {
            let reader: AVAssetReader
            let writer: AVAssetWriter
            let videoOutput: AVAssetReaderTrackOutput
            let videoInput: AVAssetWriterInput
            let audioOutput: AVAssetReaderTrackOutput?
            let audioInput: AVAssetWriterInput?
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let onCancelHook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

            init(
                reader: AVAssetReader,
                writer: AVAssetWriter,
                videoOutput: AVAssetReaderTrackOutput,
                videoInput: AVAssetWriterInput,
                audioOutput: AVAssetReaderTrackOutput?,
                audioInput: AVAssetWriterInput?
            ) {
                self.reader = reader
                self.writer = writer
                self.videoOutput = videoOutput
                self.videoInput = videoInput
                self.audioOutput = audioOutput
                self.audioInput = audioInput
            }

            func cancel() {
                let shouldCancel = cancelled.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                guard shouldCancel else { return }
                reader.cancelReading()
                writer.cancelWriting()
                let hook = onCancelHook.withLock { h -> (@Sendable () -> Void)? in
                    let copy = h
                    h = nil
                    return copy
                }
                hook?()
            }

            var isCancelled: Bool {
                cancelled.withLock { $0 }
            }
        }

        let box = WriterSessionBox(
            reader: reader,
            writer: writer,
            videoOutput: videoOutput,
            videoInput: videoInput,
            audioOutput: audioOutput,
            audioInput: audioInput
        )

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let videoQueue = DispatchQueue(
                    label: "com.swipeclean.hevc.video",
                    qos: .userInitiated,
                    autoreleaseFrequency: .workItem
                )
                let audioQueue = DispatchQueue(
                    label: "com.swipeclean.hevc.audio",
                    qos: .userInitiated,
                    autoreleaseFrequency: .workItem
                )

                let group = DispatchGroup()
                let lastProgressEmit = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
                let continuationResumed = OSAllocatedUnfairLock(initialState: false)

                let resumeOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                    let shouldResume = continuationResumed.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    guard shouldResume else { return }
                    switch result {
                    case .success: continuation.resume()
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }

                // Pump video frames with explicit autoreleasepool & backpressure
                group.enter()
                let videoFinished = OSAllocatedUnfairLock(initialState: false)
                let finishVideo: @Sendable () -> Void = {
                    let shouldLeave = videoFinished.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldLeave {
                        box.videoInput.markAsFinished()
                        group.leave()
                    }
                }

                let audioFinished = OSAllocatedUnfairLock(initialState: false)
                let finishAudio: @Sendable () -> Void = {
                    guard let aIn = box.audioInput else { return }
                    let shouldLeave = audioFinished.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldLeave {
                        aIn.markAsFinished()
                        group.leave()
                    }
                }

                box.onCancelHook.withLock {
                    $0 = {
                        finishVideo()
                        finishAudio()
                        resumeOnce(.failure(CancellationError()))
                    }
                }

                box.videoInput.requestMediaDataWhenReady(on: videoQueue) {
                    while box.videoInput.isReadyForMoreMediaData {
                        if box.isCancelled || box.writer.status == .failed || box.writer.status == .cancelled {
                            finishVideo()
                            return
                        }

                        var reachedEnd = false
                        autoreleasepool {
                            if let sample = box.videoOutput.copyNextSampleBuffer() {
                                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                                if pts.isFinite {
                                    let now = CFAbsoluteTimeGetCurrent()
                                    let shouldEmit = lastProgressEmit.withLock { last -> Bool in
                                        if now - last >= 0.16 {
                                            last = now
                                            return true
                                        }
                                        return false
                                    }
                                    if shouldEmit {
                                        let fraction = min(0.99, max(0.0, (pts - startSeconds) / totalSeconds))
                                        onProgress?(fraction)
                                    }
                                }
                                if !box.videoInput.append(sample) {
                                    reachedEnd = true
                                }
                            } else {
                                reachedEnd = true
                            }
                        }

                        if reachedEnd {
                            finishVideo()
                            return
                        }
                    }
                }

                // Pump audio samples in parallel on dedicated audio queue
                if let aOut = box.audioOutput, let aIn = box.audioInput {
                    group.enter()
                    aIn.requestMediaDataWhenReady(on: audioQueue) {
                        while aIn.isReadyForMoreMediaData {
                            if box.isCancelled || box.writer.status == .failed || box.writer.status == .cancelled {
                                finishAudio()
                                return
                            }

                            var reachedEnd = false
                            autoreleasepool {
                                if let sample = aOut.copyNextSampleBuffer() {
                                    if !aIn.append(sample) {
                                        reachedEnd = true
                                    }
                                } else {
                                    reachedEnd = true
                                }
                            }

                            if reachedEnd {
                                finishAudio()
                                return
                            }
                        }
                    }
                }

                group.notify(queue: videoQueue) {
                    box.onCancelHook.withLock { $0 = nil }
                    if box.isCancelled {
                        resumeOnce(.failure(CancellationError()))
                        return
                    }
                    if box.reader.status == .failed {
                        box.writer.cancelWriting()
                        resumeOnce(
                            .failure(
                                CompressionError.exportFailed(
                                    box.reader.error?.localizedDescription ?? "Failed reading source video."
                                )
                            )
                        )
                        return
                    }
                    box.writer.finishWriting {
                        if box.isCancelled || box.writer.status == .cancelled {
                            resumeOnce(.failure(CancellationError()))
                        } else if box.writer.status == .completed {
                            onProgress?(1.0)
                            resumeOnce(.success(()))
                        } else {
                            resumeOnce(
                                .failure(
                                    CompressionError.exportFailed(
                                        box.writer.error?.localizedDescription ?? "HEVC writer failed."
                                    )
                                )
                            )
                        }
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }

        let values = try? outputURL.resourceValues(forKeys: [.fileSizeKey])
        let outputSize = Int64(values?.fileSize ?? 0)
        guard outputSize > 0 else {
            throw CompressionError.exportFailed("Compressed file was empty.")
        }
        return outputSize
    }

    private nonisolated static func runFallbackExportSession(
        avAsset: AVAsset,
        preset: VideoCompressionPreset,
        fileLengthLimit: Int64?,
        outputURL: URL,
        timeRange: CMTimeRange?,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Int64 {
        let compatible = AVAssetExportSession.exportPresets(compatibleWith: avAsset)
        let chosenPreset: String
        if compatible.contains(preset.avExportPresetName) {
            chosenPreset = preset.avExportPresetName
        } else if compatible.contains(preset.fallbackExportPresetName) {
            chosenPreset = preset.fallbackExportPresetName
        } else {
            throw CompressionError.unsupportedExportPreset
        }

        guard let session = AVAssetExportSession(asset: avAsset, presetName: chosenPreset) else {
            throw CompressionError.unsupportedExportPreset
        }

        session.shouldOptimizeForNetworkUse = true
        if let fileLengthLimit, fileLengthLimit > 200_000 {
            session.fileLengthLimit = fileLengthLimit
        }
        if let timeRange {
            session.timeRange = timeRange
        }

        let fileType: AVFileType = session.supportedFileTypes.contains(.mov) ? .mov : .mp4

        if #available(iOS 18.0, *) {
            let progressTask: Task<Void, Never>? = onProgress.map { callback in
                Task {
                    for await state in session.states(updateInterval: 0.25) {
                        if case .exporting(let prog) = state {
                            callback(prog.fractionCompleted)
                        }
                    }
                }
            }
            defer { progressTask?.cancel() }
            try await session.export(to: outputURL, as: fileType)
        } else {
            session.outputURL = outputURL
            session.outputFileType = fileType
            await session.export()
            if session.status == .cancelled {
                throw CancellationError()
            }
            if session.status != .completed {
                throw CompressionError.exportFailed(
                    session.error?.localizedDescription ?? "Video export failed."
                )
            }
        }

        let values = try? outputURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private nonisolated static func fetchContainingUserAlbumIDs(for asset: PHAsset) -> [String] {
        var ids: [String] = []
        let collections = PHAssetCollection.fetchAssetCollectionsContaining(
            asset,
            with: .album,
            options: nil
        )
        collections.enumerateObjects { collection, _, _ in
            if collection.assetCollectionSubtype == .albumRegular {
                ids.append(collection.localIdentifier)
            }
        }
        return ids
    }

    private nonisolated static func saveCompressedVideo(
        fileURL: URL,
        creationDate: Date?,
        location: CLLocation?,
        isFavorite: Bool,
        albumIDs: [String]
    ) async throws {
        let albums: [PHAssetCollection]
        if !albumIDs.isEmpty {
            let fetch = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIDs, options: nil)
            var list: [PHAssetCollection] = []
            fetch.enumerateObjects { col, _, _ in list.append(col) }
            albums = list
        } else {
            albums = []
        }

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: fileURL, options: nil)
            request.creationDate = creationDate
            request.location = location
            request.isFavorite = isFavorite

            if let placeholder = request.placeholderForCreatedAsset {
                for album in albums {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }
    }
}
