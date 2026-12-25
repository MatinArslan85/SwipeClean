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

    /// Approximate target bitrate in bits per second used for pre-encode output size estimation.
    var targetBitsPerSecond: Double {
        switch self {
        case .balanced1080p: return 5_500_000     // ~5.5 Mbps 1080p HEVC
        case .highQualityOriginal: return 11_000_000 // ~11 Mbps HEVC original resolution
        case .spaceSaver: return 2_600_000        // ~2.6 Mbps 720p compact
        }
    }

    /// Estimates output file size in bytes before encoding.
    nonisolated func estimateOutputBytes(
        originalBytes: Int64,
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Int64 {
        guard originalBytes > 0 else { return 0 }
        let safeDuration = max(1.0, durationSeconds)
        let resolutionFactor: Double
        if self == .highQualityOriginal {
            let maxEdge = max(pixelWidth, pixelHeight)
            resolutionFactor = maxEdge >= 3000 ? 1.45 : (maxEdge >= 1800 ? 0.85 : 0.65)
        } else {
            resolutionFactor = 1.0
        }

        let bitrateBytes = Int64(((targetBitsPerSecond * resolutionFactor) / 8.0) * safeDuration)
        // Include ~128 kbps audio + container overhead.
        let audioOverhead = Int64(16_000.0 * safeDuration)
        let bitrateEstimate = bitrateBytes + audioOverhead

        // Blend with a conservative ratio cap so already-compact videos don't show unrealistic savings.
        let maxRatio: Double
        switch self {
        case .balanced1080p: maxRatio = 0.62
        case .highQualityOriginal: maxRatio = 0.78
        case .spaceSaver: maxRatio = 0.42
        }
        let ratioCap = Int64(Double(originalBytes) * maxRatio)
        return max(120_000, min(originalBytes, min(bitrateEstimate, ratioCap)))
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

        #if !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            let remaining = queueState?.remainingAssetIDs.count ?? 0
            let runIdentifier = "\(Self.backgroundTaskPrefix)\(UUID().uuidString.prefix(8).lowercased())"

            // Register this exact concrete run ID ONCE before submitting;
            // never call submit() unless register() returns true (prevents NSInternalInconsistencyException).
            let didRegister: Bool
            if Self.registeredContinuedTaskIDs.contains(runIdentifier) {
                didRegister = true
            } else {
                let ok = BGTaskScheduler.shared.register(
                    forTaskWithIdentifier: runIdentifier,
                    using: nil
                ) { task in
                    guard let continuedTask = task as? BGContinuedProcessingTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    Task { @MainActor in
                        await Self.handleContinuedProcessingTask(continuedTask)
                    }
                }
                if ok {
                    Self.registeredContinuedTaskIDs.insert(runIdentifier)
                }
                didRegister = ok
            }

            if didRegister {
                let request = BGContinuedProcessingTaskRequest(
                    identifier: runIdentifier,
                    title: "Compressing Videos",
                    subtitle: "\(remaining) \(remaining == 1 ? "video" : "videos") queued (HEVC)"
                )
                // Use `.fail` so if iOS cannot launch the continued task immediately,
                // we fall through cleanly to direct foreground execution instead of hanging.
                request.strategy = .fail

                if (try? BGTaskScheduler.shared.submit(request)) != nil {
                    statusText = "Starting HEVC compression…"
                    // Wait briefly for the system launch handler to claim `isCompressing`;
                    // if iOS does not launch it right away, fall back smoothly to foreground execution.
                    try? await Task.sleep(for: .milliseconds(450))
                    if isCompressing || queueState == nil || queueState?.isFinished == true {
                        return
                    }
                }
            }
        }
        #endif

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
        let preset = initialState.preset
        let totalCount = initialState.orderedAssetIDs.count

        // Universal background-time protection so short app switches never interrupt encoding.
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

                let subtitle = "Compressing video \(completedSoFar + 1) of \(totalCount)…"
                self.statusText = subtitle
                let baseFraction = Double(completedSoFar) / Double(max(1, totalCount))
                self.progress = baseFraction
                onItemProgress?(baseFraction, subtitle)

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
                        onProgress: { [weak self] itemFraction in
                            Task { @MainActor [weak self] in
                                guard let self, self.isCompressing else { return }
                                let overall = min(
                                    0.99,
                                    (Double(completedSoFar) + itemFraction) / Double(max(1, totalCount))
                                )
                                self.progress = overall
                                onItemProgress?(overall, subtitle)
                            }
                        }
                    )
                    if result.accepted {
                        state.markCompleted(assetID, savedBytes: result.savedBytes)
                        self.pendingOriginalAssets.append(phAsset)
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
                        self.statusText = "Compressed \(converted) \(converted == 1 ? "video" : "videos") · Est. \(ByteFormatter.string(from: saved)) saved"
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

    private nonisolated static func fetchAVAsset(for phAsset: PHAsset) async throws -> AVAsset {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, info in
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                guard shouldResume else { return }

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

        let compressedSampleBytes = try await runExportSession(
            avAsset: avAsset,
            preset: preset,
            outputURL: outputURL,
            timeRange: timeRange
        )

        let originalURL = (avAsset as? AVURLAsset)?.url
        let fullEstimate = preset.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: totalDuration,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )

        return VideoQualityPreviewClip(
            assetID: asset.localIdentifier,
            originalURL: originalURL,
            compressedURL: outputURL,
            preset: preset,
            clipStartSeconds: window.start,
            clipDurationSeconds: window.duration,
            originalBytes: originalBytes,
            estimatedFullCompressedBytes: fullEstimate,
            sampleCompressedBytes: compressedSampleBytes
        )
    }

    private nonisolated static func compressAndSaveVideo(
        asset: PHAsset,
        preset: VideoCompressionPreset,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SingleVideoCompressionResult {
        let avAsset = try await fetchAVAsset(for: asset)
        let originalBytes = PhotoLibraryManager.computeFileSize(for: asset)
        let albumIDs = fetchContainingUserAlbumIDs(for: asset)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwipeCleanVideoEncode", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("hevc-\(UUID().uuidString).mov")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let compressedBytes = try await runExportSession(
            avAsset: avAsset,
            preset: preset,
            outputURL: outputURL,
            timeRange: nil,
            onProgress: onProgress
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

    private nonisolated static func runExportSession(
        avAsset: AVAsset,
        preset: VideoCompressionPreset,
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
