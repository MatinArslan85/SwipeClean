import CoreImage
import Foundation
import ImageIO
import Observation
import Photos
import UIKit
import Vision

/// Configurable OCR accuracy safeguard allowing benchmarking `.fast` vs `.accurate`
/// (guards against reported `.accurate` line-skipping regressions while keeping scans fast).
enum OCRRecognitionMode: String, CaseIterable, Identifiable, Sendable {
    case fast
    case accurate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fast: return String(localized: "Fast (Recommended)")
        case .accurate: return String(localized: "Accurate")
        }
    }

    var visionLevel: VNRequestTextRecognitionLevel {
        switch self {
        case .fast: return .fast
        case .accurate: return .accurate
        }
    }
}

/// Thread-safe lifecycle, memory-pressure, thermal, and background GPU revocation monitor.
private final class ScanRuntimeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var _thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private var _memoryWarningTriggered = false
    private var _isBackgrounded = false
    private var tokens: [NSObjectProtocol] = []
    private let onBecameActive: @Sendable () -> Void

    init(onBecameActive: @escaping @Sendable () -> Void) {
        self.onBecameActive = onBecameActive
        let center = NotificationCenter.default

        tokens.append(
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                let state = ProcessInfo.processInfo.thermalState
                self.lock.lock()
                self._thermalState = state
                self.lock.unlock()
            }
        )

        tokens.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self._memoryWarningTriggered = true
                self.lock.unlock()
            }
        )

        tokens.append(
            center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self._isBackgrounded = true
                self.lock.unlock()
            }
        )

        tokens.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self._isBackgrounded = true
                self.lock.unlock()
            }
        )

        tokens.append(
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self._isBackgrounded = false
                self.lock.unlock()
                self.onBecameActive()
            }
        )
    }

    deinit {
        let center = NotificationCenter.default
        for token in tokens {
            center.removeObserver(token)
        }
    }

    var thermalState: ProcessInfo.ThermalState {
        lock.lock()
        defer { lock.unlock() }
        return _thermalState
    }

    var isBackgrounded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isBackgrounded
    }

    func consumeMemoryWarning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasTriggered = _memoryWarningTriggered
        _memoryWarningTriggered = false
        return wasTriggered
    }

    func resetForNewRun() {
        lock.lock()
        _memoryWarningTriggered = false
        _thermalState = ProcessInfo.processInfo.thermalState
        lock.unlock()
    }
}

/// Thermally-safe, memory-guarded, incremental SQLite-backed Apple Vision gallery analyzer:
/// - Bokeh-aware fixed-640px Laplacian blur scoring (subject ROI for `.photoDepthEffect` portraits)
/// - iOS 18+ `CalculateImageAestheticsScoresRequest` (`overallScore` + `isUtility` OCR pre-filter)
/// - Multilingual AZ/TR/RU/EN receipt OCR with dynamic locale lookup & `.fast`/`.accurate` safeguard
/// - Strict per-asset `autoreleasepool`, adaptive 1–3 worker concurrency, live `os_proc_available_memory()` guard,
///   thermal throttling, clean background GPU pause/resume, and SQLite WAL checkpoints every 60 assets.
@Observable
@MainActor
final class GalleryScannerService {
    /// Feature flag keeping legacy face/people clustering disabled in standard scans so it consumes zero RAM/CPU.
    nonisolated static let isFaceClusteringEnabled = false

    /// Fixed width used for scale-consistent Laplacian variance blur detection.
    nonisolated static let blurAnalysisWidth = 640

    /// Laplacian variance threshold calibrated for fixed-640px grayscale analysis.
    nonisolated static let blurVarianceThreshold: Double = 45.0

    private static let ocrModeDefaultsKey = "com.swipeclean.ocrRecognitionMode"
    private static let receiptRevalidationVersionKey = "com.swipeclean.receiptRevalidationVersion"
    private static let currentReceiptRevalidationVersion = 2

    private(set) var isScanning = false
    private(set) var isPaused = false
    private(set) var pauseReason: String?
    private(set) var progress: Double = 0
    private(set) var statusText: String = ""

    var ocrRecognitionMode: OCRRecognitionMode {
        didSet {
            UserDefaults.standard.set(ocrRecognitionMode.rawValue, forKey: Self.ocrModeDefaultsKey)
        }
    }

    @ObservationIgnored private let database: ScanIndexDatabase
    @ObservationIgnored private var runtimeGuard: ScanRuntimeGuard?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pausedForBackground = false
    @ObservationIgnored private weak var lastPhotoLibraryManager: PhotoLibraryManager?
    @ObservationIgnored private weak var lastSmartListsStore: SmartListsStore?
    @ObservationIgnored private var lastMaxAssets: Int = 1800

    /// Dedicated work-item autorelease queue for synchronous Vision/CoreGraphics execution.
    private nonisolated static let visionWorkerQueue = DispatchQueue(
        label: "com.swipeclean.vision.worker",
        qos: .utility,
        attributes: .concurrent,
        autoreleaseFrequency: .workItem
    )

    init(database: ScanIndexDatabase = .shared) {
        self.database = database
        if let raw = UserDefaults.standard.string(forKey: Self.ocrModeDefaultsKey),
           let stored = OCRRecognitionMode(rawValue: raw) {
            self.ocrRecognitionMode = stored
        } else {
            self.ocrRecognitionMode = .fast
        }

        if let checkpoint = database.loadCheckpoint(), checkpoint.isIncomplete {
            self.isPaused = true
            self.pauseReason = checkpoint.pauseReason ?? "Paused — tap Resume to continue"
            if checkpoint.totalCount > 0 {
                self.progress = min(0.95, Double(checkpoint.processedCount) / Double(checkpoint.totalCount))
            }
        }

        self.runtimeGuard = ScanRuntimeGuard { [weak self] in
            Task { @MainActor [weak self] in
                await self?.resumeAfterForegroundIfNeeded()
            }
        }
    }

    var canResume: Bool {
        !isScanning && isPaused
    }

    /// Unified incremental on-device library scan that resumes cleanly from SQLite checkpoints
    /// and skips already-indexed unmodified assets.
    func scanLibrary(
        using photoLibraryManager: PhotoLibraryManager,
        into smartListsStore: SmartListsStore,
        maxAssets: Int = 1800
    ) async {
        guard !isScanning else { return }
        guard photoLibraryManager.isAuthorized else {
            statusText = "Photo library access required"
            progress = 0
            return
        }

        lastPhotoLibraryManager = photoLibraryManager
        lastSmartListsStore = smartListsStore
        lastMaxAssets = maxAssets

        isScanning = true
        isPaused = false
        pauseReason = nil
        pausedForBackground = false
        if progress >= 1.0 {
            progress = 0
        }
        statusText = "Preparing incremental index..."

        let guardRef = runtimeGuard
        guardRef?.resetForNewRun()

        let resolvedCameraLimit: Int
        let resolvedScreenshotLimit: Int
        if maxAssets <= 0 {
            resolvedCameraLimit = 1800
            resolvedScreenshotLimit = 900
        } else {
            resolvedCameraLimit = maxAssets
            resolvedScreenshotLimit = max(1, min(1200, (maxAssets * 2) / 3))
        }

        let activeOCRMode = ocrRecognitionMode
        let db = smartListsStore.scanDatabase ?? database
        let protectedIDs = smartListsStore.protectedAssetIDs

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await Self.runScanPipeline(
                maxCameraAssets: resolvedCameraLimit,
                maxScreenshots: resolvedScreenshotLimit,
                ocrMode: activeOCRMode,
                protectedAssetIDs: protectedIDs,
                database: db,
                runtimeGuard: guardRef,
                onProgress: { [weak self] value, status in
                    Task { @MainActor [weak self] in
                        guard let self, self.isScanning else { return }
                        self.progress = value
                        self.statusText = status
                    }
                },
                onSeedSnapshot: { [weak self] seed in
                    Task { @MainActor [weak self] in
                        guard let self, self.isScanning else { return }
                        smartListsStore.updateScanSnapshot(seed, persistToDisk: false)
                    }
                }
            )

            guard !Task.isCancelled else { return }

            switch outcome {
            case .completed(let snapshot):
                smartListsStore.updateScanSnapshot(snapshot, persistToDisk: true)
                self.isPaused = false
                self.pauseReason = nil
                self.pausedForBackground = false
                self.progress = 1.0
                self.statusText = snapshot.scannedAssetCount == 0
                    ? "No photos found to scan"
                    : "Indexed \(snapshot.scannedAssetCount) photos"

            case .paused(let snapshot, let reason, let dueToBackground, let currentProgress):
                if let snapshot {
                    smartListsStore.updateScanSnapshot(snapshot, persistToDisk: true)
                }
                self.isPaused = true
                self.pauseReason = reason
                self.pausedForBackground = dueToBackground
                self.progress = currentProgress
                self.statusText = reason

            case .cancelled:
                break
            }
        }

        scanTask = task
        await task.value

        scanTask = nil
        isScanning = false
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        pausedForBackground = false
        statusText = ""
    }

    /// Revalidates already-flagged receipts against the strict classifier (removing stale false positives
    /// from earlier loose scans) and extracts structured merchant/amount metadata + full OCR tokens,
    /// without forcing a full 15,000-photo library rescan.
    func revalidateAndEnrichReceipts(
        into smartListsStore: SmartListsStore,
        limit: Int = 400
    ) async {
        let currentReceiptIDs = smartListsStore.scanSnapshot.receiptsAssetIDs
        guard !currentReceiptIDs.isEmpty else { return }

        let savedVersion = UserDefaults.standard.integer(forKey: Self.receiptRevalidationVersionKey)
        let needsFullRevalidation = savedVersion < Self.currentReceiptRevalidationVersion
        let existingMeta = smartListsStore.scanSnapshot.receiptMetadataByID ?? [:]

        let targetIDs: [String]
        if needsFullRevalidation {
            targetIDs = Array(currentReceiptIDs.prefix(limit))
        } else {
            targetIDs = Array(currentReceiptIDs.filter { existingMeta[$0] == nil }.prefix(80))
        }
        guard !targetIDs.isEmpty else { return }

        let activeOCRMode = ocrRecognitionMode
        let db = smartListsStore.scanDatabase ?? database

        struct RevalidationOutcome: Sendable {
            let validMetadata: [String: ReceiptMetadata]
            let prunedIDs: Set<String>
        }

        let outcome: RevalidationOutcome = await Task.detached(priority: .utility) {
            var prunedIDs = Set<String>()
            var idsToOCR = targetIDs

            // Instant zero-OCR pass: drop stale low-score records (< 5) flagged under old loose rules.
            if needsFullRevalidation {
                let existingRecs = db.fetchRecords(forIDs: currentReceiptIDs)
                var lowScoreUpdates: [IndexedAssetRecord] = []
                for rec in existingRecs where rec.receiptScore < 5 {
                    prunedIDs.insert(rec.localIdentifier)
                    lowScoreUpdates.append(
                        IndexedAssetRecord(
                            localIdentifier: rec.localIdentifier,
                            creationDate: rec.creationDate,
                            modificationDate: rec.modificationDate,
                            aspectRatio: rec.aspectRatio,
                            resolutionScore: rec.resolutionScore,
                            fileSize: rec.fileSize,
                            dHash: rec.dHash,
                            compressedFeaturePrint: rec.compressedFeaturePrint,
                            blurScore: rec.blurScore,
                            isBlurry: rec.isBlurry,
                            aestheticsScore: rec.aestheticsScore,
                            isUtility: rec.isUtility,
                            receiptScore: rec.receiptScore,
                            isReceipt: false,
                            isDocument: rec.isDocument,
                            isScreenshot: rec.isScreenshot,
                            isSensitive: rec.isSensitive,
                            ocrTokens: rec.ocrTokens,
                            receiptMetadata: nil,
                            scanVersion: rec.scanVersion,
                            updatedAt: Date()
                        )
                    )
                }
                if !lowScoreUpdates.isEmpty {
                    db.upsertRecords(lowScoreUpdates)
                }
                idsToOCR = targetIDs.filter { !prunedIDs.contains($0) }
            }

            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: idsToOCR, options: nil)
            var assets: [PHAsset] = []
            assets.reserveCapacity(fetch.count)
            fetch.enumerateObjects { asset, _, _ in
                assets.append(asset)
            }

            var validMeta: [String: ReceiptMetadata] = [:]
            var tokensByID: [String: [String]] = [:]
            var scoreByID: [String: Int] = [:]
            var docByID: [String: Bool] = [:]

            for asset in assets {
                if Task.isCancelled { break }
                autoreleasepool {
                    guard let uiImage = Self.fetchSyncImage(asset: asset, targetSize: CGSize(width: 960, height: 960)),
                          let rawCGImage = uiImage.cgImage else {
                        return
                    }
                    let isSS = asset.mediaSubtypes.contains(.photoScreenshot)
                    let orientation = Self.cgImagePropertyOrientation(from: uiImage.imageOrientation)
                    let handler = VNImageRequestHandler(cgImage: rawCGImage, orientation: orientation, options: [:])
                    let textRequest = Self.makeReceiptTextRequest(mode: activeOCRMode)
                    do {
                        try handler.perform([textRequest])
                        let lines = (textRequest.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        let tokens = Self.prioritizedOCRTokens(from: lines)
                        tokensByID[asset.localIdentifier] = tokens
                        let classified = Self.classifyTextWithScore(lines: lines, isScreenshot: isSS)
                        scoreByID[asset.localIdentifier] = classified.receiptScore
                        docByID[asset.localIdentifier] = classified.isDocument
                        if classified.isReceipt {
                            if let parsed = ReceiptMetadataParser.parse(lines: lines) {
                                validMeta[asset.localIdentifier] = parsed
                            }
                        } else {
                            prunedIDs.insert(asset.localIdentifier)
                        }
                    } catch {
                        // Keep item untouched on transient Vision failure.
                    }
                }
            }

            let touchedIDs = Array(Set(tokensByID.keys))
            if !touchedIDs.isEmpty {
                let existingRecords = db.fetchRecords(forIDs: touchedIDs)
                let updatedRecords: [IndexedAssetRecord] = existingRecords.map { rec in
                    let isPruned = prunedIDs.contains(rec.localIdentifier)
                    return IndexedAssetRecord(
                        localIdentifier: rec.localIdentifier,
                        creationDate: rec.creationDate,
                        modificationDate: rec.modificationDate,
                        aspectRatio: rec.aspectRatio,
                        resolutionScore: rec.resolutionScore,
                        fileSize: rec.fileSize,
                        dHash: rec.dHash,
                        compressedFeaturePrint: rec.compressedFeaturePrint,
                        blurScore: rec.blurScore,
                        isBlurry: rec.isBlurry,
                        aestheticsScore: rec.aestheticsScore,
                        isUtility: rec.isUtility,
                        receiptScore: scoreByID[rec.localIdentifier] ?? rec.receiptScore,
                        isReceipt: !isPruned,
                        isDocument: docByID[rec.localIdentifier] ?? rec.isDocument,
                        isScreenshot: rec.isScreenshot,
                        isSensitive: rec.isSensitive,
                        ocrTokens: tokensByID[rec.localIdentifier] ?? rec.ocrTokens,
                        receiptMetadata: isPruned ? nil : (validMeta[rec.localIdentifier] ?? rec.receiptMetadata),
                        scanVersion: rec.scanVersion,
                        updatedAt: Date()
                    )
                }
                if !updatedRecords.isEmpty {
                    db.upsertRecords(updatedRecords)
                }
            }

            return RevalidationOutcome(validMetadata: validMeta, prunedIDs: prunedIDs)
        }.value

        if needsFullRevalidation && currentReceiptIDs.count <= limit {
            UserDefaults.standard.set(Self.currentReceiptRevalidationVersion, forKey: Self.receiptRevalidationVersionKey)
        }

        if !outcome.prunedIDs.isEmpty || !outcome.validMetadata.isEmpty {
            smartListsStore.applyReceiptRevalidation(
                prunedIDs: outcome.prunedIDs,
                metadataByID: outcome.validMetadata
            )
        }
    }

    private func resumeAfterForegroundIfNeeded() async {
        guard pausedForBackground,
              !isScanning,
              let photoManager = lastPhotoLibraryManager,
              let smartStore = lastSmartListsStore,
              photoManager.isAuthorized else {
            return
        }
        pausedForBackground = false
        await scanLibrary(
            using: photoManager,
            into: smartStore,
            maxAssets: lastMaxAssets
        )
    }

    // MARK: - Pipeline Result & Internal Structures

    private enum PipelineOutcome: Sendable {
        case completed(GalleryScanSnapshot)
        case paused(snapshot: GalleryScanSnapshot?, reason: String, dueToBackground: Bool, progress: Double)
        case cancelled
    }

    private struct SendableAsset: @unchecked Sendable {
        let asset: PHAsset
    }

    private struct FeatureRecord: @unchecked Sendable {
        let id: String
        let print: VNFeaturePrintObservation
        let dHash: UInt64
        let creationDate: Date?
        let aspectRatio: Double
        let isScreenshot: Bool
        let ocrTokens: Set<String>
    }

    private struct AssetAnalysisOutput: Sendable {
        let index: Int
        let record: IndexedAssetRecord?
        let hitBackgroundGPURevocation: Bool
    }

    // MARK: - Off-Main-Actor Incremental, Memory- & Thermal-Guarded Pipeline

    private nonisolated static func runScanPipeline(
        maxCameraAssets: Int,
        maxScreenshots: Int,
        ocrMode: OCRRecognitionMode,
        protectedAssetIDs: Set<String>,
        database: ScanIndexDatabase,
        runtimeGuard: ScanRuntimeGuard?,
        onProgress: @escaping @Sendable (Double, String) -> Void,
        onSeedSnapshot: @escaping @Sendable (GalleryScanSnapshot) -> Void
    ) async -> PipelineOutcome {
        await Task.detached(priority: .utility) { () -> PipelineOutcome in
            if Task.isCancelled { return .cancelled }

            onProgress(0.02, "Checking library changes...")

            // 1. Collect stratified camera & screenshot candidates.
            let cameraOptions = PHFetchOptions()
            cameraOptions.predicate = NSPredicate(
                format: "(mediaSubtype & %d) == 0",
                PHAssetMediaSubtype.photoScreenshot.rawValue
            )
            cameraOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let cameraResult = PHAsset.fetchAssets(with: .image, options: cameraOptions)

            var cameraIDSet = Set<String>()
            var cameraAssets = selectStratifiedAssets(
                from: cameraResult,
                limit: maxCameraAssets,
                excluding: &cameraIDSet,
                newestRatio: 0.60
            )

            let ssOptions = PHFetchOptions()
            ssOptions.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoScreenshot.rawValue
            )
            ssOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let ssResult = PHAsset.fetchAssets(with: .image, options: ssOptions)

            var ssIDSet = Set<String>()
            var screenshotAssets = selectStratifiedAssets(
                from: ssResult,
                limit: maxScreenshots,
                excluding: &ssIDSet,
                newestRatio: 0.60
            )

            let allCandidateIDs = cameraIDSet.union(ssIDSet)
            guard !allCandidateIDs.isEmpty else {
                database.clearCheckpoint()
                return .completed(
                    GalleryScanSnapshot(
                        scanSchemaVersion: GalleryScanSnapshot.currentSchemaVersion,
                        lastScannedAt: Date(),
                        scannedAssetCount: 0
                    )
                )
            }

            // 2. Delta check against SQLite WAL index & purge deleted items.
            let existingMeta = database.fetchIndexMetadata()
            if !existingMeta.isEmpty {
                let existingIDs = Array(existingMeta.keys)
                let stillPresent = fetchExistingAssetIDs(from: existingIDs)
                database.purgeDeletedAssets(validIDs: stillPresent)
            }

            let targetVersion = GalleryScanSnapshot.currentSchemaVersion
            let cameraWork = cameraAssets.filter { asset in
                ScanIndexDatabase.needsIndexing(
                    existing: existingMeta[asset.localIdentifier],
                    assetModificationDate: asset.modificationDate,
                    targetScanVersion: targetVersion
                )
            }
            let screenshotWork = screenshotAssets.filter { asset in
                ScanIndexDatabase.needsIndexing(
                    existing: existingMeta[asset.localIdentifier],
                    assetModificationDate: asset.modificationDate,
                    targetScanVersion: targetVersion
                )
            }

            let totalCandidates = cameraAssets.count + screenshotAssets.count
            let alreadyIndexedCount = max(0, totalCandidates - (cameraWork.count + screenshotWork.count))

            // Emit instant results from existing SQLite index right away (< 5s launch experience).
            if alreadyIndexedCount > 0 {
                let instantSnapshot = buildSnapshotFromDatabase(
                    database: database,
                    protectedAssetIDs: protectedAssetIDs
                )
                onSeedSnapshot(instantSnapshot)
            }

            let pendingTotal = cameraWork.count + screenshotWork.count
            if pendingTotal == 0 {
                database.clearCheckpoint()
                onProgress(0.95, "Finalizing duplicate groups...")
                let finalSnapshot = buildSnapshotFromDatabase(
                    database: database,
                    protectedAssetIDs: protectedAssetIDs
                )
                return .completed(finalSnapshot)
            }

            let cachingManager = PHCachingImageManager()
            cachingManager.allowsCachingHighQualityImages = false
            defer {
                cachingManager.stopCachingImagesForAllAssets()
            }

            let prefetchOptions = PHImageRequestOptions()
            prefetchOptions.deliveryMode = .highQualityFormat
            prefetchOptions.resizeMode = .fast
            prefetchOptions.isNetworkAccessAllowed = false
            prefetchOptions.isSynchronous = false

            // Combine work queue: screenshots first for fast receipt/duplicate payoff, then camera photos.
            struct WorkEntry: @unchecked Sendable {
                let asset: PHAsset
                let isScreenshot: Bool
            }

            let workQueue: [WorkEntry] =
                screenshotWork.map { WorkEntry(asset: $0, isScreenshot: true) }
                + cameraWork.map { WorkEntry(asset: $0, isScreenshot: false) }

            let checkpointInterval = DevicePerformanceProfile.scannerCheckpointInterval
            var pendingWrites: [IndexedAssetRecord] = []
            pendingWrites.reserveCapacity(checkpointInterval + 24)

            var processedInRun = 0
            var batchesSinceLiveEmit = 0
            var cursor = 0

            while cursor < workQueue.count {
                if Task.isCancelled {
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    return .cancelled
                }

                // Background GPU revocation guard: clean pause before entering Vision.
                if runtimeGuard?.isBackgrounded == true {
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    let frac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                    database.saveCheckpoint(
                        ScanCheckpoint(
                            scanVersion: targetVersion,
                            phase: "background_paused",
                            processedCount: alreadyIndexedCount + processedInRun,
                            totalCount: totalCandidates,
                            lastAssetID: workQueue[max(0, cursor - 1)].asset.localIdentifier,
                            isIncomplete: true,
                            pauseReason: "Paused in background — resumes automatically"
                        )
                    )
                    let snap = buildSnapshotFromDatabase(database: database, protectedAssetIDs: protectedAssetIDs)
                    return .paused(
                        snapshot: snap,
                        reason: "Paused in background — resumes automatically",
                        dueToBackground: true,
                        progress: frac
                    )
                }

                // Live memory & thermal guard BEFORE every batch.
                let memoryWarning = runtimeGuard?.consumeMemoryWarning() ?? false
                let availableMemory = DevicePerformanceProfile.availableMemoryBytes
                let thermal = runtimeGuard?.thermalState ?? ProcessInfo.processInfo.thermalState

                if thermal == .critical {
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    cachingManager.stopCachingImagesForAllAssets()
                    let frac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                    database.saveCheckpoint(
                        ScanCheckpoint(
                            scanVersion: targetVersion,
                            phase: "thermal_paused",
                            processedCount: alreadyIndexedCount + processedInRun,
                            totalCount: totalCandidates,
                            lastAssetID: workQueue[max(0, cursor - 1)].asset.localIdentifier,
                            isIncomplete: true,
                            pauseReason: "Paused to let device cool down"
                        )
                    )
                    let snap = buildSnapshotFromDatabase(database: database, protectedAssetIDs: protectedAssetIDs)
                    return .paused(
                        snapshot: snap,
                        reason: "Paused to let device cool down",
                        dueToBackground: false,
                        progress: frac
                    )
                }

                if availableMemory > 0 && availableMemory < DevicePerformanceProfile.memoryCriticalPauseThresholdBytes {
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    cachingManager.stopCachingImagesForAllAssets()
                    let frac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                    database.saveCheckpoint(
                        ScanCheckpoint(
                            scanVersion: targetVersion,
                            phase: "memory_paused",
                            processedCount: alreadyIndexedCount + processedInRun,
                            totalCount: totalCandidates,
                            lastAssetID: workQueue[max(0, cursor - 1)].asset.localIdentifier,
                            isIncomplete: true,
                            pauseReason: "Paused to free memory — tap Resume"
                        )
                    )
                    let snap = buildSnapshotFromDatabase(database: database, protectedAssetIDs: protectedAssetIDs)
                    return .paused(
                        snapshot: snap,
                        reason: "Paused to free memory — tap Resume",
                        dueToBackground: false,
                        progress: frac
                    )
                }

                let lowMemoryThrottle = memoryWarning
                    || (availableMemory > 0 && availableMemory < DevicePerformanceProfile.memoryThrottleThresholdBytes)
                if lowMemoryThrottle {
                    cachingManager.stopCachingImagesForAllAssets()
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                }

                if thermal == .serious {
                    let frac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                    onProgress(frac, "Throttling briefly to stay cool...")
                    try? await Task.sleep(for: .milliseconds(160))
                }

                let concurrency = DevicePerformanceProfile.adaptiveScannerConcurrency(
                    physicalMemory: ProcessInfo.processInfo.physicalMemory,
                    availableMemoryBytes: availableMemory,
                    thermalState: thermal,
                    isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    memoryWarningActive: memoryWarning
                )
                let batchSize = lowMemoryThrottle
                    ? min(8, DevicePerformanceProfile.scannerBatchSize)
                    : DevicePerformanceProfile.scannerBatchSize

                let batchEnd = min(workQueue.count, cursor + batchSize)
                let batch = Array(workQueue[cursor..<batchEnd])
                let batchAssets = batch.map(\.asset)
                let prefetchSize = CGSize(width: 320, height: 320)

                let frac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                let isCurrentlySS = batch.first?.isScreenshot == true
                onProgress(
                    frac,
                    isCurrentlySS
                        ? "Analyzing screenshots (\(processedInRun + 1)/\(pendingTotal))..."
                        : "Analyzing photos (\(processedInRun + 1)/\(pendingTotal))..."
                )

                if !lowMemoryThrottle {
                    cachingManager.startCachingImages(
                        for: batchAssets,
                        targetSize: prefetchSize,
                        contentMode: .aspectFit,
                        options: prefetchOptions
                    )
                }

                let outputs = await withTaskGroup(of: AssetAnalysisOutput.self, returning: [AssetAnalysisOutput].self) { group in
                    var nextIdx = 0
                    var results: [AssetAnalysisOutput] = []
                    results.reserveCapacity(batch.count)

                    while nextIdx < min(concurrency, batch.count) {
                        let idx = nextIdx
                        let entry = batch[idx]
                        nextIdx += 1
                        group.addTask(priority: .utility) {
                            await analyzeSingleAsset(
                                index: idx,
                                asset: entry.asset,
                                isScreenshot: entry.isScreenshot,
                                ocrMode: ocrMode,
                                isSensitive: protectedAssetIDs.contains(entry.asset.localIdentifier),
                                scanVersion: targetVersion,
                                runtimeGuard: runtimeGuard
                            )
                        }
                    }

                    for await output in group {
                        results.append(output)
                        if nextIdx < batch.count && !Task.isCancelled && runtimeGuard?.isBackgrounded != true {
                            let idx = nextIdx
                            let entry = batch[idx]
                            nextIdx += 1
                            group.addTask(priority: .utility) {
                                await analyzeSingleAsset(
                                    index: idx,
                                    asset: entry.asset,
                                    isScreenshot: entry.isScreenshot,
                                    ocrMode: ocrMode,
                                    isSensitive: protectedAssetIDs.contains(entry.asset.localIdentifier),
                                    scanVersion: targetVersion,
                                    runtimeGuard: runtimeGuard
                                )
                            }
                        }
                    }
                    return results
                }

                cachingManager.stopCachingImages(
                    for: batchAssets,
                    targetSize: prefetchSize,
                    contentMode: .aspectFit,
                    options: prefetchOptions
                )

                var hitBackgroundGPU = false
                for output in outputs.sorted(by: { $0.index < $1.index }) {
                    if output.hitBackgroundGPURevocation {
                        hitBackgroundGPU = true
                    }
                    if let record = output.record {
                        pendingWrites.append(record)
                        processedInRun += 1
                    }
                }

                if hitBackgroundGPU || runtimeGuard?.isBackgrounded == true {
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    let pauseFrac = 0.05 + (Double(alreadyIndexedCount + processedInRun) / Double(max(1, totalCandidates))) * 0.85
                    database.saveCheckpoint(
                        ScanCheckpoint(
                            scanVersion: targetVersion,
                            phase: "background_paused",
                            processedCount: alreadyIndexedCount + processedInRun,
                            totalCount: totalCandidates,
                            lastAssetID: batch.last?.asset.localIdentifier,
                            isIncomplete: true,
                            pauseReason: "Paused in background — resumes automatically"
                        )
                    )
                    let snap = buildSnapshotFromDatabase(database: database, protectedAssetIDs: protectedAssetIDs)
                    return .paused(
                        snapshot: snap,
                        reason: "Paused in background — resumes automatically",
                        dueToBackground: true,
                        progress: pauseFrac
                    )
                }

                // Write SQLite batch & checkpoint every 60 processed assets (50–100 target).
                if pendingWrites.count >= checkpointInterval {
                    database.upsertRecords(pendingWrites)
                    let lastID = pendingWrites.last?.localIdentifier
                    pendingWrites.removeAll(keepingCapacity: true)
                    database.saveCheckpoint(
                        ScanCheckpoint(
                            scanVersion: targetVersion,
                            phase: isCurrentlySS ? "screenshots" : "camera",
                            processedCount: alreadyIndexedCount + processedInRun,
                            totalCount: totalCandidates,
                            lastAssetID: lastID,
                            isIncomplete: true,
                            pauseReason: nil
                        )
                    )
                }

                batchesSinceLiveEmit += 1
                if batchesSinceLiveEmit >= DevicePerformanceProfile.scannerLiveEmitBatchInterval {
                    batchesSinceLiveEmit = 0
                    if !pendingWrites.isEmpty {
                        database.upsertRecords(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    // Lightweight mid-scan update: skips BLOB unarchiving and duplicate re-clustering until completion/pause.
                    let light = database.fetchLightweightSummaryFlags()
                    let filteredBlurry = light.blurryIDs.filter { !protectedAssetIDs.contains($0) }
                    onSeedSnapshot(
                        GalleryScanSnapshot(
                            scanSchemaVersion: GalleryScanSnapshot.currentSchemaVersion,
                            lastScannedAt: Date(),
                            scannedAssetCount: light.scannedCount,
                            blurryAssetIDs: filteredBlurry,
                            receiptsAssetIDs: light.receiptsIDs,
                            documentsAssetIDs: light.documentsIDs
                        )
                    )
                }

                cursor = batchEnd
            }

            if !pendingWrites.isEmpty {
                database.upsertRecords(pendingWrites)
                pendingWrites.removeAll(keepingCapacity: false)
            }

            if Task.isCancelled { return .cancelled }

            onProgress(0.92, "Grouping duplicates & ranking best shots...")
            database.clearCheckpoint()

            let finalSnapshot = buildSnapshotFromDatabase(
                database: database,
                protectedAssetIDs: protectedAssetIDs
            )
            return .completed(finalSnapshot)
        }.value
    }

    // MARK: - Per-Asset Targeted Downscaling, Vision & Bokeh-Aware Analysis

    private nonisolated static func analyzeSingleAsset(
        index: Int,
        asset: PHAsset,
        isScreenshot: Bool,
        ocrMode: OCRRecognitionMode,
        isSensitive: Bool,
        scanVersion: Int,
        runtimeGuard: ScanRuntimeGuard?
    ) async -> AssetAnalysisOutput {
        if Task.isCancelled || runtimeGuard?.isBackgrounded == true {
            return AssetAnalysisOutput(index: index, record: nil, hitBackgroundGPURevocation: runtimeGuard?.isBackgrounded == true)
        }

        let assetID = asset.localIdentifier
        let creationDate = asset.creationDate
        let modificationDate = asset.modificationDate
        let aspectRatio = asset.pixelHeight > 0 ? Double(asset.pixelWidth) / Double(asset.pixelHeight) : 1.0
        let pixels = Double(max(1, asset.pixelWidth * asset.pixelHeight))
        let resolutionScore = log10(pixels) * 25.0
        let isPortraitDepth = !isScreenshot && asset.mediaSubtypes.contains(.photoDepthEffect)

        // Accurate multi-resource file size on background worker (handles 0-byte iCloud placeholders).
        let exactFileSize = PhotoLibraryManager.computeFileSize(for: asset)

        // Single-decode targeted pipeline:
        // - Screenshots: ONE 960×960 decode for dHash + FeaturePrint + OCR (skip Aesthetics).
        // - Camera photos: ONE 640×640 decode for dHash + FeaturePrint + Aesthetics + Bokeh-aware Laplacian blur;
        //   only decode 960×960 for the small subset where `isUtility == true`.
        struct PrimaryPassResult: Sendable {
            let dHash: UInt64
            let compressedFeaturePrint: Data?
            let cgImageForAesthetics: CGImage?
            let orientation: CGImagePropertyOrientation
            let blurScore: Double?
            let isBlurry: Bool
            let hasNoLargeFace: Bool
            let ocrTokens: [String]
            let receiptScore: Int
            let isReceipt: Bool
            let isDocument: Bool
            let receiptMetadata: ReceiptMetadata?
            let hitBackgroundGPU: Bool
            let loaded: Bool
        }

        let primaryTargetSize = isScreenshot ? CGSize(width: 960, height: 960) : CGSize(width: 640, height: 640)
        let primary: PrimaryPassResult = await runOnVisionQueue {
            autoreleasepool {
                guard let uiImage = fetchSyncImage(asset: asset, targetSize: primaryTargetSize),
                      let rawCGImage = uiImage.cgImage else {
                    return PrimaryPassResult(
                        dHash: 0,
                        compressedFeaturePrint: nil,
                        cgImageForAesthetics: nil,
                        orientation: .up,
                        blurScore: nil,
                        isBlurry: false,
                        hasNoLargeFace: false,
                        ocrTokens: [],
                        receiptScore: 0,
                        isReceipt: false,
                        isDocument: false,
                        receiptMetadata: nil,
                        hitBackgroundGPU: false,
                        loaded: false
                    )
                }

                let dHash = computeOrientedDHash(for: uiImage, rawCGImage: rawCGImage)
                let orientation = cgImagePropertyOrientation(from: uiImage.imageOrientation)
                let handler = VNImageRequestHandler(cgImage: rawCGImage, orientation: orientation, options: [:])
                let featurePrintRequest = VNGenerateImageFeaturePrintRequest()
                featurePrintRequest.revision = VNGenerateImageFeaturePrintRequestRevision2

                var compressedFP: Data?
                var blurScore: Double?
                var isBlurry = false
                var hasNoLargeFace = true
                var ocrTokens: [String] = []
                var receiptScore = 0
                var isReceipt = false
                var isDocument = false
                var receiptMetadata: ReceiptMetadata?
                var hitBG = false

                if isScreenshot {
                    let textRequest = makeReceiptTextRequest(mode: ocrMode)
                    do {
                        try handler.perform([featurePrintRequest, textRequest])
                        if let obs = featurePrintRequest.results?.first as? VNFeaturePrintObservation {
                            compressedFP = ScanIndexDatabase.compressFeaturePrint(obs)
                        }
                        let lines = (textRequest.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        if !lines.isEmpty {
                            ocrTokens = prioritizedOCRTokens(from: lines)
                            let classified = classifyTextWithScore(lines: lines, isScreenshot: true)
                            receiptScore = classified.receiptScore
                            isReceipt = classified.isReceipt
                            isDocument = classified.isDocument
                            if classified.isReceipt {
                                receiptMetadata = ReceiptMetadataParser.parse(lines: lines)
                            }
                        }
                    } catch {
                        if isBackgroundGPUError(error) || runtimeGuard?.isBackgrounded == true {
                            hitBG = true
                        }
                    }
                } else {
                    var roiForBlur: CGRect?
                    do {
                        if isPortraitDepth {
                            let faceReq = VNDetectFaceRectanglesRequest()
                            try handler.perform([featurePrintRequest, faceReq])
                            if let obs = featurePrintRequest.results?.first as? VNFeaturePrintObservation {
                                compressedFP = ScanIndexDatabase.compressFeaturePrint(obs)
                            }
                            if let largestFace = (faceReq.results ?? []).max(by: {
                                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
                            }) {
                                roiForBlur = largestFace.boundingBox
                                if (largestFace.boundingBox.width * largestFace.boundingBox.height) >= 0.04 {
                                    hasNoLargeFace = false
                                }
                            } else {
                                let saliencyReq = VNGenerateObjectnessBasedSaliencyImageRequest()
                                try? handler.perform([saliencyReq])
                                roiForBlur = saliencyReq.results?.first?.salientObjects?.first?.boundingBox
                            }
                        } else {
                            try handler.perform([featurePrintRequest])
                            if let obs = featurePrintRequest.results?.first as? VNFeaturePrintObservation {
                                compressedFP = ScanIndexDatabase.compressFeaturePrint(obs)
                            }
                        }
                    } catch {
                        if isBackgroundGPUError(error) || runtimeGuard?.isBackgrounded == true {
                            hitBG = true
                        }
                    }

                    if !hitBG {
                        let orientedForROI: CGImage
                        if roiForBlur != nil, let upright = makeUprightCGImage(from: uiImage) {
                            orientedForROI = upright
                        } else {
                            orientedForROI = rawCGImage
                        }
                        let variance = computeLaplacianVariance(
                            for: orientedForROI,
                            analysisWidth: Self.blurAnalysisWidth,
                            normalizedROI: roiForBlur
                        )
                        blurScore = variance
                        isBlurry = variance < Self.blurVarianceThreshold
                    }
                }

                return PrimaryPassResult(
                    dHash: dHash,
                    compressedFeaturePrint: compressedFP,
                    cgImageForAesthetics: isScreenshot ? nil : rawCGImage,
                    orientation: orientation,
                    blurScore: blurScore,
                    isBlurry: isBlurry,
                    hasNoLargeFace: hasNoLargeFace,
                    ocrTokens: ocrTokens,
                    receiptScore: receiptScore,
                    isReceipt: isReceipt,
                    isDocument: isDocument,
                    receiptMetadata: receiptMetadata,
                    hitBackgroundGPU: hitBG,
                    loaded: true
                )
            }
        }

        if primary.hitBackgroundGPU {
            return AssetAnalysisOutput(index: index, record: nil, hitBackgroundGPURevocation: true)
        }

        guard primary.loaded else {
            return AssetAnalysisOutput(index: index, record: nil, hitBackgroundGPURevocation: false)
        }

        // iOS 18+ Aesthetics & Utility scoring (camera photos only — skipped on screenshots).
        var aestheticsScore: Float?
        var isUtility = isScreenshot
        if !isScreenshot, #available(iOS 18.0, *), let cgForAesthetics = primary.cgImageForAesthetics {
            do {
                let aestheticsRequest = CalculateImageAestheticsScoresRequest()
                let obs = try await aestheticsRequest.perform(
                    on: cgForAesthetics,
                    orientation: primary.orientation
                )
                aestheticsScore = obs.overallScore
                isUtility = obs.isUtility
            } catch {
                if isBackgroundGPUError(error) || runtimeGuard?.isBackgrounded == true {
                    return AssetAnalysisOutput(index: index, record: nil, hitBackgroundGPURevocation: true)
                }
            }
        }

        // Camera OCR ONLY for the small `isUtility == true` subset (screenshots already ran OCR in primary pass).
        var ocrTokens = primary.ocrTokens
        var receiptScore = primary.receiptScore
        var isReceipt = primary.isReceipt
        var isDocument = primary.isDocument
        var receiptMetadata = primary.receiptMetadata

        let cameraNeedsOCR: Bool
        if isScreenshot {
            cameraNeedsOCR = false
        } else if #available(iOS 18.0, *) {
            cameraNeedsOCR = isUtility
        } else {
            cameraNeedsOCR = primary.hasNoLargeFace && !isPortraitDepth
        }

        if cameraNeedsOCR {
            struct OCRPassResult: Sendable {
                let tokens: [String]
                let receiptScore: Int
                let isReceipt: Bool
                let isDocument: Bool
                let receiptMetadata: ReceiptMetadata?
                let hitBackgroundGPU: Bool
            }

            let ocrPass: OCRPassResult = await runOnVisionQueue {
                autoreleasepool {
                    guard let uiImage = fetchSyncImage(asset: asset, targetSize: CGSize(width: 960, height: 960)),
                          let rawCGImage = uiImage.cgImage else {
                        return OCRPassResult(tokens: [], receiptScore: 0, isReceipt: false, isDocument: false, receiptMetadata: nil, hitBackgroundGPU: false)
                    }

                    let orientation = cgImagePropertyOrientation(from: uiImage.imageOrientation)
                    let handler = VNImageRequestHandler(cgImage: rawCGImage, orientation: orientation, options: [:])
                    let textRequest = makeReceiptTextRequest(mode: ocrMode)

                    do {
                        try handler.perform([textRequest])
                        let lines = (textRequest.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        guard !lines.isEmpty else {
                            return OCRPassResult(tokens: [], receiptScore: 0, isReceipt: false, isDocument: false, receiptMetadata: nil, hitBackgroundGPU: false)
                        }
                        let tokens = prioritizedOCRTokens(from: lines)
                        let classified = classifyTextWithScore(lines: lines, isScreenshot: false)
                        let parsedMeta = classified.isReceipt ? ReceiptMetadataParser.parse(lines: lines) : nil
                        return OCRPassResult(
                            tokens: tokens,
                            receiptScore: classified.receiptScore,
                            isReceipt: classified.isReceipt,
                            isDocument: classified.isDocument,
                            receiptMetadata: parsedMeta,
                            hitBackgroundGPU: false
                        )
                    } catch {
                        let hitBG = isBackgroundGPUError(error) || runtimeGuard?.isBackgrounded == true
                        return OCRPassResult(tokens: [], receiptScore: 0, isReceipt: false, isDocument: false, receiptMetadata: nil, hitBackgroundGPU: hitBG)
                    }
                }
            }

            if ocrPass.hitBackgroundGPU {
                return AssetAnalysisOutput(index: index, record: nil, hitBackgroundGPURevocation: true)
            }
            ocrTokens = ocrPass.tokens
            receiptScore = ocrPass.receiptScore
            isReceipt = ocrPass.isReceipt
            isDocument = ocrPass.isDocument
            receiptMetadata = ocrPass.receiptMetadata
        }

        let record = IndexedAssetRecord(
            localIdentifier: assetID,
            creationDate: creationDate,
            modificationDate: modificationDate,
            aspectRatio: aspectRatio,
            resolutionScore: resolutionScore,
            fileSize: exactFileSize,
            dHash: primary.dHash,
            compressedFeaturePrint: primary.compressedFeaturePrint,
            blurScore: primary.blurScore,
            isBlurry: primary.isBlurry,
            aestheticsScore: aestheticsScore,
            isUtility: isUtility,
            receiptScore: receiptScore,
            isReceipt: isReceipt,
            isDocument: isDocument,
            isScreenshot: isScreenshot,
            isSensitive: isSensitive,
            ocrTokens: ocrTokens,
            receiptMetadata: receiptMetadata,
            scanVersion: scanVersion,
            updatedAt: Date()
        )

        return AssetAnalysisOutput(index: index, record: record, hitBackgroundGPURevocation: false)
    }

    private nonisolated static func runOnVisionQueue<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            visionWorkerQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private nonisolated static func fetchSyncImage(
        asset: PHAsset,
        targetSize: CGSize
    ) -> UIImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        options.isSynchronous = true

        var loadedImage: UIImage?
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: options
        ) { image, _ in
            loadedImage = image
        }
        return loadedImage
    }

    private nonisolated static func isBackgroundGPUError(_ error: Error) -> Bool {
        let desc = error.localizedDescription.lowercased()
        let nsError = error as NSError
        if desc.contains("background") && (desc.contains("gpu") || desc.contains("metal") || desc.contains("execution")) {
            return true
        }
        // Metal background execution error domain/codes or Vision internal GPU denial.
        if nsError.domain.lowercased().contains("metal") || nsError.domain.lowercased().contains("espresso") {
            return UIApplication.shared.applicationState == .background
        }
        return false
    }

    private nonisolated static func fetchExistingAssetIDs(from ids: [String]) -> Set<String> {
        var existing = Set<String>()
        existing.reserveCapacity(ids.count)
        let chunkSize = 500
        var start = 0
        while start < ids.count {
            let end = min(ids.count, start + chunkSize)
            let chunk = Array(ids[start..<end])
            autoreleasepool {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                fetch.enumerateObjects { asset, _, _ in
                    existing.insert(asset.localIdentifier)
                }
            }
            start = end
        }
        return existing
    }

    // MARK: - Build Snapshot From SQLite Index

    private nonisolated static func buildSnapshotFromDatabase(
        database: ScanIndexDatabase,
        protectedAssetIDs: Set<String>
    ) -> GalleryScanSnapshot {
        let allRecords = database.fetchRecords()
        guard !allRecords.isEmpty else {
            return GalleryScanSnapshot(
                scanSchemaVersion: GalleryScanSnapshot.currentSchemaVersion,
                lastScannedAt: Date(),
                scannedAssetCount: 0
            )
        }

        var cameraFeatures: [FeatureRecord] = []
        var screenshotFeatures: [FeatureRecord] = []
        var sharpnessByID: [String: Double] = [:]
        var aestheticsByID: [String: Float] = [:]
        var resolutionScoreByID: [String: Double] = [:]
        var fileSizeByID: [String: Int64] = [:]

        var blurryIDs: [String] = []
        var receiptsIDs: [String] = []
        var documentsIDs: [String] = []
        var receiptMetadataByID: [String: ReceiptMetadata] = [:]

        for record in allRecords {
            autoreleasepool {
                let id = record.localIdentifier
                fileSizeByID[id] = record.fileSize
                resolutionScoreByID[id] = record.resolutionScore
                if let blur = record.blurScore {
                    sharpnessByID[id] = blur
                } else if record.isScreenshot {
                    sharpnessByID[id] = 100.0
                }
                if let aesthetics = record.aestheticsScore {
                    aestheticsByID[id] = aesthetics
                }

                let isProtected = record.isSensitive || protectedAssetIDs.contains(id)
                if record.isBlurry && !isProtected && !record.isScreenshot {
                    blurryIDs.append(id)
                }
                if record.isReceipt {
                    receiptsIDs.append(id)
                    if let meta = record.receiptMetadata {
                        receiptMetadataByID[id] = meta
                    }
                } else if record.isDocument {
                    documentsIDs.append(id)
                }

                if let compressed = record.compressedFeaturePrint,
                   let observation = ScanIndexDatabase.decompressFeaturePrint(compressed) {
                    let featureRecord = FeatureRecord(
                        id: id,
                        print: observation,
                        dHash: record.dHash,
                        creationDate: record.creationDate,
                        aspectRatio: record.aspectRatio,
                        isScreenshot: record.isScreenshot,
                        ocrTokens: Set(record.ocrTokens)
                    )
                    if record.isScreenshot {
                        screenshotFeatures.append(featureRecord)
                    } else {
                        cameraFeatures.append(featureRecord)
                    }
                }
            }
        }

        let cameraDupes = buildDuplicateGroups(
            records: cameraFeatures,
            sharpnessByID: sharpnessByID,
            aestheticsByID: aestheticsByID,
            resolutionScoreByID: resolutionScoreByID,
            fileSizeByID: fileSizeByID
        )
        let ssDupes = buildDuplicateGroups(
            records: screenshotFeatures,
            sharpnessByID: sharpnessByID,
            aestheticsByID: aestheticsByID,
            resolutionScoreByID: resolutionScoreByID,
            fileSizeByID: fileSizeByID
        )

        let rawDuplicateGroups = (cameraDupes + ssDupes).sorted { lhs, rhs in
            if lhs.isExact != rhs.isExact { return lhs.isExact && !rhs.isExact }
            return lhs.recoverableBytes > rhs.recoverableBytes
        }

        // Zero-overhead Eye-Open / Blink ranking: run VNDetectFaceLandmarksRequest ONLY on
        // the small subset of burst/similar group members (capped at first 40 burst groups).
        let burstGroups = rawDuplicateGroups.filter { !$0.isExact }.prefix(40)
        let burstCandidateIDs = Array(Set(burstGroups.flatMap(\.assetIDs)).prefix(140))
        let eyeOpennessByID = evaluateBurstFaceOpenness(forAssetIDs: burstCandidateIDs)

        let duplicateGroups: [DuplicateGroup] = rawDuplicateGroups.map { group in
            guard !group.isExact, !eyeOpennessByID.isEmpty else { return group }
            let hasEyesData = group.assetIDs.contains { eyeOpennessByID[$0] != nil }
            guard hasEyesData else { return group }

            let ranking = rankBestShot(
                assetIDs: group.assetIDs,
                isExact: false,
                sharpnessByID: sharpnessByID,
                aestheticsByID: aestheticsByID,
                resolutionScoreByID: resolutionScoreByID,
                eyeOpennessByID: eyeOpennessByID
            )
            let orderedIDs = [ranking.bestAssetID] + group.assetIDs.filter { $0 != ranking.bestAssetID }
            let recoverableBytes = orderedIDs
                .dropFirst()
                .reduce(Int64(0)) { partial, id in
                    partial + (fileSizeByID[id] ?? 0)
                }
            return DuplicateGroup(
                id: group.id,
                isExact: false,
                bestAssetID: ranking.bestAssetID,
                bestShotReason: ranking.reason,
                assetIDs: orderedIDs,
                recoverableBytes: recoverableBytes
            )
        }

        var flaggedIDs = Set<String>(blurryIDs)
        for group in duplicateGroups {
            for id in group.duplicateAssetIDs where !protectedAssetIDs.contains(id) {
                flaggedIDs.insert(id)
            }
        }
        let cleanableBytes = flaggedIDs.reduce(Int64(0)) { partial, id in
            partial + (fileSizeByID[id] ?? 0)
        }

        return GalleryScanSnapshot(
            scanSchemaVersion: GalleryScanSnapshot.currentSchemaVersion,
            lastScannedAt: Date(),
            scannedAssetCount: allRecords.count,
            duplicateGroups: duplicateGroups,
            blurryAssetIDs: blurryIDs,
            receiptsAssetIDs: receiptsIDs,
            documentsAssetIDs: documentsIDs,
            portraitsAssetIDs: [],
            personClusters: [],
            cleanableBytesEstimate: cleanableBytes,
            receiptMetadataByID: receiptMetadataByID.isEmpty ? nil : receiptMetadataByID
        )
    }

    // MARK: - Stratified Asset Selection

    private nonisolated static func selectStratifiedAssets(
        from result: PHFetchResult<PHAsset>,
        limit: Int,
        excluding existingIDs: inout Set<String>,
        newestRatio: Double = 0.60
    ) -> [PHAsset] {
        let total = result.count
        guard limit > 0, total > 0 else { return [] }

        var selected: [PHAsset] = []
        selected.reserveCapacity(min(limit, total))

        let newestQuota = min(limit, max(1, Int((Double(limit) * newestRatio).rounded())))
        var cursor = 0
        while cursor < total && selected.count < newestQuota {
            let asset = result.object(at: cursor)
            cursor += 1
            if existingIDs.insert(asset.localIdentifier).inserted {
                selected.append(asset)
            }
        }

        let remainingSlots = limit - selected.count
        let tailCount = total - cursor
        if remainingSlots > 0 && tailCount > 0 {
            if tailCount <= remainingSlots {
                for idx in cursor..<total where selected.count < limit {
                    let asset = result.object(at: idx)
                    if existingIDs.insert(asset.localIdentifier).inserted {
                        selected.append(asset)
                    }
                }
            } else {
                let strideSpan = Double(tailCount) / Double(remainingSlots)
                for step in 0..<remainingSlots {
                    let bucketStart = cursor + Int((Double(step) * strideSpan).rounded(.down))
                    let nextBucketStart = cursor + Int((Double(step + 1) * strideSpan).rounded(.down))
                    let probeEnd = min(total, max(bucketStart + 1, min(nextBucketStart, bucketStart + 5)))
                    for idx in bucketStart..<probeEnd {
                        let asset = result.object(at: idx)
                        if existingIDs.insert(asset.localIdentifier).inserted {
                            selected.append(asset)
                            break
                        }
                    }
                }
            }
        }

        return selected
    }

    private nonisolated static func sortAssetsByCreationDateDescending(_ assets: inout [PHAsset]) {
        assets.sort { lhs, rhs in
            switch (lhs.creationDate, rhs.creationDate) {
            case let (l?, r?):
                if l != r { return l > r }
                return lhs.localIdentifier < rhs.localIdentifier
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.localIdentifier < rhs.localIdentifier
            }
        }
    }

    // MARK: - Perceptual dHash & Duplicate Grouping (With Aesthetics + Sharpness Ranking)

    /// Computes a fast 64-bit horizontal-gradient difference hash (`9×8` grayscale):
    /// bit `y * 8 + x` is set when `leftPixel > rightPixel`.
    nonisolated static func computeDHash(for cgImage: CGImage) -> UInt64 {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bitIndex: UInt64 = 0
        for y in 0..<height {
            let row = y * width
            for x in 0..<(width - 1) {
                if pixels[row + x] > pixels[row + x + 1] {
                    hash |= (UInt64(1) << bitIndex)
                }
                bitIndex += 1
            }
        }
        return hash
    }

    nonisolated static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    private nonisolated static func computeOrientedDHash(
        for image: UIImage,
        rawCGImage: CGImage
    ) -> UInt64 {
        if image.imageOrientation == .up {
            return computeDHash(for: rawCGImage)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 9, height: 8), format: format)
        let tinyUpright = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 9, height: 8))
        }
        guard let tinyCG = tinyUpright.cgImage else {
            return computeDHash(for: rawCGImage)
        }
        return computeDHash(for: tinyCG)
    }

    /// Keeps up to 96 deterministic OCR tokens, preserving header/brand lines first so
    /// merchant names (e.g. Birbank, Total, Bravo, Wolt) are never randomly dropped.
    private nonisolated static func prioritizedOCRTokens(from lines: [String], maxCount: Int = 96) -> [String] {
        guard !lines.isEmpty else { return [] }
        var seen = Set<String>()
        var ordered: [String] = []
        ordered.reserveCapacity(min(maxCount, 64))

        for line in lines {
            let normalized = normalizeOCRText(line)
            var current = ""
            for scalar in normalized.unicodeScalars {
                if CharacterSet.alphanumerics.contains(scalar) {
                    current.unicodeScalars.append(scalar)
                } else {
                    if current.count >= 3 && seen.insert(current).inserted {
                        ordered.append(current)
                        if ordered.count >= maxCount { return ordered }
                    }
                    current.removeAll(keepingCapacity: true)
                }
            }
            if current.count >= 3 && seen.insert(current).inserted {
                ordered.append(current)
                if ordered.count >= maxCount { return ordered }
            }
        }
        return ordered
    }

    private nonisolated static func extractOCRTokens(from lines: [String]) -> Set<String> {
        guard !lines.isEmpty else { return [] }
        let normalized = normalizeOCRText(lines.joined(separator: " "))
        var tokens = Set<String>()
        var current = ""
        for scalar in normalized.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else {
                if current.count >= 3 {
                    tokens.insert(current)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if current.count >= 3 {
            tokens.insert(current)
        }
        return tokens
    }

    /// Zero-allocation Jaccard similarity over OCR token sets.
    private nonisolated static func ocrJaccardSimilarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        let countA = a.count
        let countB = b.count
        guard countA > 0 || countB > 0 else { return 1.0 }
        let (small, large) = countA <= countB ? (a, b) : (b, a)
        var intersection = 0
        for token in small where large.contains(token) {
            intersection += 1
        }
        let union = countA + countB - intersection
        guard union > 0 else { return 1.0 }
        return Double(intersection) / Double(union)
    }

    private nonisolated static func pairKey(_ a: Int, _ b: Int) -> UInt64 {
        let lo = UInt64(min(a, b))
        let hi = UInt64(max(a, b))
        return (lo << 32) | hi
    }

    private nonisolated static func buildDuplicateGroups(
        records: [FeatureRecord],
        sharpnessByID: [String: Double],
        aestheticsByID: [String: Float],
        resolutionScoreByID: [String: Double],
        fileSizeByID: [String: Int64]
    ) -> [DuplicateGroup] {
        let count = records.count
        guard count >= 2 else { return [] }

        let isScreenshotBatch = records[0].isScreenshot
        var exactUF = DisjointSet(count: count)
        var closeVisionDistances: [UInt64: Float] = [:]
        let windowSize = 40

        for i in 0..<(count - 1) {
            if Task.isCancelled { return [] }
            let recA = records[i]
            let upper = min(count, i + 1 + windowSize)
            for j in (i + 1)..<upper {
                let recB = records[j]
                let aspectDiff = abs(recA.aspectRatio - recB.aspectRatio)
                if isScreenshotBatch {
                    guard aspectDiff <= 0.03 else { continue }
                } else {
                    guard aspectDiff <= 0.05 else { continue }
                }

                var visionDistance: Float = .greatestFiniteMagnitude
                do {
                    try recA.print.computeDistance(&visionDistance, to: recB.print)
                } catch {
                    continue
                }

                if !isScreenshotBatch && visionDistance <= 0.25 {
                    closeVisionDistances[pairKey(i, j)] = visionDistance
                }

                let dHashDist = hammingDistance(recA.dHash, recB.dHash)

                if isScreenshotBatch {
                    let passesVisual = (dHashDist <= 4 && visionDistance <= 0.13) || visionDistance <= 0.08
                    guard passesVisual else { continue }

                    if recA.ocrTokens.count >= 3 || recB.ocrTokens.count >= 3 {
                        let jaccard = ocrJaccardSimilarity(recA.ocrTokens, recB.ocrTokens)
                        guard jaccard >= 0.72 else { continue }
                    }
                    exactUF.union(i, j)
                } else {
                    if aspectDiff <= 0.03 && ((dHashDist <= 5 && visionDistance <= 0.17) || visionDistance <= 0.10) {
                        exactUF.union(i, j)
                    }
                }
            }
        }

        var groups: [DuplicateGroup] = []
        var claimedIndices = Set<Int>()

        for members in exactUF.components() where members.count >= 2 {
            for idx in members { claimedIndices.insert(idx) }
            if let group = makeDuplicateGroup(
                indices: members,
                isExact: true,
                records: records,
                sharpnessByID: sharpnessByID,
                aestheticsByID: aestheticsByID,
                resolutionScoreByID: resolutionScoreByID,
                fileSizeByID: fileSizeByID
            ) {
                groups.append(group)
            }
        }

        if !isScreenshotBatch {
            var burstClaimed = claimedIndices
            for i in 0..<(count - 1) {
                if Task.isCancelled { return [] }
                if burstClaimed.contains(i) { continue }
                let anchor = records[i]
                guard !anchor.isScreenshot, let anchorDate = anchor.creationDate else { continue }

                var groupMembers: [Int] = [i]
                let upper = min(count, i + 1 + windowSize)

                for j in (i + 1)..<upper {
                    if burstClaimed.contains(j) { continue }
                    let candidate = records[j]
                    guard !candidate.isScreenshot, let candidateDate = candidate.creationDate else { continue }

                    let anchorTimeDiff = abs(anchorDate.timeIntervalSince(candidateDate))
                    if anchorTimeDiff > 60.0 {
                        break
                    }

                    var matchesAllMembers = true
                    var satisfiesBurstTrigger = false

                    for memberIdx in groupMembers {
                        let member = records[memberIdx]
                        guard abs(member.aspectRatio - candidate.aspectRatio) <= 0.05,
                              let dist = closeVisionDistances[pairKey(memberIdx, j)],
                              dist <= 0.25 else {
                            matchesAllMembers = false
                            break
                        }

                        if let memberDate = member.creationDate,
                           abs(memberDate.timeIntervalSince(candidateDate)) <= 45.0 {
                            let dHashDist = hammingDistance(member.dHash, candidate.dHash)
                            if dist <= 0.22 || (dHashDist <= 10 && dist <= 0.24) {
                                satisfiesBurstTrigger = true
                            }
                        }
                    }

                    if matchesAllMembers && satisfiesBurstTrigger {
                        groupMembers.append(j)
                    }
                }

                if groupMembers.count >= 2 {
                    for memberIdx in groupMembers {
                        burstClaimed.insert(memberIdx)
                    }
                    if let group = makeDuplicateGroup(
                        indices: groupMembers,
                        isExact: false,
                        records: records,
                        sharpnessByID: sharpnessByID,
                        aestheticsByID: aestheticsByID,
                        resolutionScoreByID: resolutionScoreByID,
                        fileSizeByID: fileSizeByID
                    ) {
                        groups.append(group)
                    }
                }
            }
        }

        return groups.sorted { lhs, rhs in
            if lhs.isExact != rhs.isExact { return lhs.isExact && !rhs.isExact }
            return lhs.recoverableBytes > rhs.recoverableBytes
        }
    }

    private nonisolated static func makeDuplicateGroup(
        indices: [Int],
        isExact: Bool,
        records: [FeatureRecord],
        sharpnessByID: [String: Double],
        aestheticsByID: [String: Float],
        resolutionScoreByID: [String: Double],
        fileSizeByID: [String: Int64]
    ) -> DuplicateGroup? {
        let assetIDs = indices.map { records[$0].id }
        guard assetIDs.count >= 2 else { return nil }

        let ranking = rankBestShot(
            assetIDs: assetIDs,
            isExact: isExact,
            sharpnessByID: sharpnessByID,
            aestheticsByID: aestheticsByID,
            resolutionScoreByID: resolutionScoreByID
        )

        let orderedIDs = [ranking.bestAssetID] + assetIDs.filter { $0 != ranking.bestAssetID }
        let recoverableBytes = orderedIDs
            .dropFirst()
            .reduce(Int64(0)) { partial, id in
                partial + (fileSizeByID[id] ?? 0)
            }

        return DuplicateGroup(
            id: "\(isExact ? "exact" : "similar")-\(ranking.bestAssetID)",
            isExact: isExact,
            bestAssetID: ranking.bestAssetID,
            bestShotReason: ranking.reason,
            assetIDs: orderedIDs,
            recoverableBytes: recoverableBytes
        )
    }

    /// Computes a normalized `[0.0, 1.0]` eye-openness score from eye contour landmark points
    /// using Eye Aspect Ratio (`vertical height / horizontal width`).
    /// Closed/blinking eyes (~0.10 EAR) score near `0.0`; wide-open eyes (~0.32+ EAR) score `1.0`.
    nonisolated static func computeEyeOpennessScore(
        leftEyePoints: [CGPoint],
        rightEyePoints: [CGPoint]
    ) -> Double {
        func aspectRatio(of points: [CGPoint]) -> Double? {
            guard points.count >= 4 else { return nil }
            var minX = Double.greatestFiniteMagnitude
            var maxX = -Double.greatestFiniteMagnitude
            var minY = Double.greatestFiniteMagnitude
            var maxY = -Double.greatestFiniteMagnitude
            for pt in points {
                minX = min(minX, Double(pt.x))
                maxX = max(maxX, Double(pt.x))
                minY = min(minY, Double(pt.y))
                maxY = max(maxY, Double(pt.y))
            }
            let width = maxX - minX
            guard width > 0.0001 else { return nil }
            let height = maxY - minY
            return height / width
        }

        let ratios = [aspectRatio(of: leftEyePoints), aspectRatio(of: rightEyePoints)].compactMap { $0 }
        guard !ratios.isEmpty else { return 0.5 }
        let avgEAR = ratios.reduce(0, +) / Double(ratios.count)
        let normalized = (avgEAR - 0.10) / 0.22
        return min(1.0, max(0.0, normalized))
    }

    /// Evaluates eye-openness & frontal gaze ONLY for burst/similar group members using
    /// `VNDetectFaceLandmarksRequest` inside `autoreleasepool` at low 384×384 decode resolution.
    private nonisolated static func evaluateBurstFaceOpenness(
        forAssetIDs ids: [String]
    ) -> [String: Double] {
        guard !ids.isEmpty else { return [:] }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var scores: [String: Double] = [:]
        scores.reserveCapacity(fetch.count)

        fetch.enumerateObjects { asset, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            autoreleasepool {
                guard let uiImage = fetchSyncImage(asset: asset, targetSize: CGSize(width: 384, height: 384)),
                      let rawCG = uiImage.cgImage else {
                    return
                }
                let orientation = cgImagePropertyOrientation(from: uiImage.imageOrientation)
                let handler = VNImageRequestHandler(cgImage: rawCG, orientation: orientation, options: [:])
                let landmarksReq = VNDetectFaceLandmarksRequest()
                do {
                    try handler.perform([landmarksReq])
                    guard let faces = landmarksReq.results, !faces.isEmpty else { return }
                    // Evaluate primary/largest faces (up to 3 people in a group shot).
                    let mainFaces = faces.sorted {
                        ($0.boundingBox.width * $0.boundingBox.height) > ($1.boundingBox.width * $1.boundingBox.height)
                    }.prefix(3)

                    var faceScores: [Double] = []
                    for face in mainFaces {
                        guard let landmarks = face.landmarks else { continue }
                        let leftPts = landmarks.leftEye?.normalizedPoints ?? []
                        let rightPts = landmarks.rightEye?.normalizedPoints ?? []
                        guard !leftPts.isEmpty || !rightPts.isEmpty else { continue }
                        let earScore = computeEyeOpennessScore(leftEyePoints: leftPts, rightEyePoints: rightPts)
                        let yawMagnitude = abs(face.yaw?.doubleValue ?? 0)
                        let facingBonus = max(0.0, 1.0 - (yawMagnitude / 1.0))
                        faceScores.append(earScore * 0.85 + facingBonus * 0.15)
                    }
                    if !faceScores.isEmpty {
                        // Use minimum eye score across main faces so a group photo where someone blinked is penalized.
                        scores[asset.localIdentifier] = faceScores.min() ?? 0.5
                    }
                } catch {
                    // Skip gracefully on background GPU denial or transient failure.
                }
            }
        }
        return scores
    }

    /// Ranks the best shot in a duplicate/burst group combining eye-openness (for bursts with faces),
    /// iOS 18+ aesthetics score (`overallScore`), fixed-width sharpness, and resolution score.
    nonisolated static func rankBestShot(
        assetIDs: [String],
        isExact: Bool,
        sharpnessByID: [String: Double],
        aestheticsByID: [String: Float],
        resolutionScoreByID: [String: Double],
        eyeOpennessByID: [String: Double] = [:]
    ) -> (bestAssetID: String, reason: String) {
        guard assetIDs.count >= 2 else {
            return (assetIDs.first ?? "", "Highest Score")
        }

        func compositeScore(for id: String) -> Double {
            let sharpness = min(250.0, sharpnessByID[id] ?? 0)
            let aesthetics = Double(aestheticsByID[id] ?? 0) * 100.0
            let resolution = resolutionScoreByID[id] ?? 0
            let eyeBoost = (!isExact ? (eyeOpennessByID[id] ?? 0) : 0) * 45.0
            return sharpness * 0.45 + aesthetics * 0.45 + resolution * 0.35 + eyeBoost
        }

        let sorted = assetIDs.sorted { compositeScore(for: $0) > compositeScore(for: $1) }
        let bestID = sorted[0]
        let runnerUpID = sorted[1]

        let bestEyes = eyeOpennessByID[bestID] ?? 0
        let runnerEyes = eyeOpennessByID[runnerUpID] ?? 0
        let bestAesthetics = aestheticsByID[bestID] ?? 0
        let runnerAesthetics = aestheticsByID[runnerUpID] ?? 0
        let bestSharpness = sharpnessByID[bestID] ?? 0
        let runnerSharpness = sharpnessByID[runnerUpID] ?? 0
        let bestRes = resolutionScoreByID[bestID] ?? 0
        let runnerRes = resolutionScoreByID[runnerUpID] ?? 0

        let reason: String
        if !isExact && bestEyes >= 0.45 && bestEyes > runnerEyes + 0.18 {
            reason = "Eyes Open"
        } else if !isExact && bestAesthetics > runnerAesthetics + 0.12 {
            reason = "Best Aesthetics"
        } else if !isExact && bestSharpness > runnerSharpness + 12.0 {
            reason = "Sharpest"
        } else if bestRes > runnerRes + 2.0 {
            reason = "Highest Res"
        } else {
            reason = "Highest Score"
        }

        return (bestID, reason)
    }

    // MARK: - Multilingual Receipt OCR Request & Classification (AZ/TR/RU/EN)

    nonisolated static let receiptCustomWords: [String] = [
        // Azerbaijani banks, payment terminals & fiscal terms
        "Birbank", "Kapital Bank", "Pasha Bank", "Leobank", "ABB Mobile",
        "Unibank", "Rabitabank", "Yelo", "Expressbank", "eManat", "MilliÖn",
        "m10", "ePul", "Hesab.az", "ASAN Ödəniş", "Qəbz", "VÖEN", "ƏDV",
        "ƏDV geri al", "Ödəniş", "Məbləğ", "Komissiya", "Köçürmə", "Cəmi", "AZN",
        // Turkish banking & receipt terms
        "Dekont", "Fatura", "Fiş", "Havale", "EFT", "KDV", "Toplam", "Tutar", "İşlem",
        // Russian receipt & bank terms
        "Чек", "Квитанция", "Касса", "Итого", "Сумма", "Оплата", "НДС", "Перевод", "Статус платежа",
        // English & international apps
        "Receipt", "Invoice", "Subtotal", "Total", "Amount Charged", "Payment Reference",
        "Subscription ID", "Wolt", "Bolt Food", "Apple Pay"
    ]

    private nonisolated static let cachedSupportedOCRLanguages: [String] = {
        let probe = VNRecognizeTextRequest()
        probe.recognitionLevel = .fast
        let preferredLanguages = ["en-US", "tr-TR", "ru-RU", "az-AZ", "en-GB"]
        guard let supported = try? probe.supportedRecognitionLanguages() else { return [] }
        let supportedSet = Set(supported)
        return preferredLanguages.filter { supportedSet.contains($0) }
    }()

    /// Builds a configured multilingual `VNRecognizeTextRequest` with cached dynamic supported-language inspection,
    /// automatic language detection, AZ/TR/RU/EN receipt custom words, and configurable `.fast`/`.accurate` mode.
    nonisolated static func makeReceiptTextRequest(
        mode: OCRRecognitionMode = .fast
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = mode.visionLevel
        request.usesLanguageCorrection = (mode == .accurate)
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0.011
        request.customWords = receiptCustomWords
        if !cachedSupportedOCRLanguages.isEmpty {
            request.recognitionLanguages = cachedSupportedOCRLanguages
        }
        return request
    }

    private nonisolated static let negativeReceiptTerms: [String] = [
        "buy limit", "sell limit", "stop loss", "take profit",
        "lucidpro", "tradingview", "metatrader", "mt5",
        "signal kanal", "heart rate", "average pace", "active cal",
        "candlestick", "prop firm", "pashabuttrader", "lyrica ultra",
        "followers", "following", "subscribers", "retweet", "repost",
        "last seen", "typing...", "whatsapp", "instagram", "tiktok",
        "youtube", "comments", "likes"
    ]

    private nonisolated static let strongReceiptTerms: [String] = [
        "qebz", "qabz", "cek", "kassa", "ekassa", "voen", "edv", "edv geri al", "fiskal", "fiscal",
        "receipt", "invoice", "fatura", "faktura", "fis", "dekont",
        "birbank", "kapital bank", "kapitalbank", "pasha bank", "pashabank",
        "leobank", "abb mobile", "unibank", "ubank", "rabitabank", "yelo", "expressbank",
        "emanat", "m10", "epul", "hesab.az", "asan odenis",
        "wolt", "bolt food",
        "payment reference", "subscription id", "amount charged", "order summary",
        "чек", "квитанция", "касса", "статус платежа"
    ]

    private nonisolated static let paymentTerms: [String] = [
        "odenis", "kocurme", "kartdan karta", "medaxil", "mexaric",
        "mebleg", "komissiya", "cemi", "yekun", "nagd", "satis",
        "havale", "eft", "toplam", "total", "subtotal", "amount",
        "payment", "transfer", "transaction", "billing", "card ending",
        "paid", "visa", "mastercard", "apple pay", "cash", "change", "tax", "vat", "kdv",
        "azn", "manat",
        "итого", "сумма", "оплата", "ндс", "перевод"
    ]

    /// Short/ambiguous terms that MUST match whole words to prevent false substring hits
    /// (e.g. "cek" inside "gələcək"/"edəcək", "fis" inside "ofis", "eft" inside "left").
    private nonisolated static let exactTokenTerms: Set<String> = [
        "cek", "fis", "eft", "m10", "edv", "voen", "yelo", "tax", "vat", "kdv",
        "azn", "cash", "paid", "card", "kart", "rrn", "iban", "total", "order",
        "change", "qebz", "qabz", "чек", "ндс"
    ]

    private nonisolated static let statusTerms: [String] = [
        "ugurlu", "tesdiq", "successful", "completed", "order",
        "rrn", "terminal", "iban", "card", "kart", "balans"
    ]

    private nonisolated static let currencyAmountRegex = try? NSRegularExpression(
        pattern: #"([\$€₼₺₽]\s*\d+[.,]\d{2})|(\d+[.,]\d{2}\s*(azn|manat|usd|eur|try|rub|[\$€₼₺₽]))"#
    )

    private nonisolated static let decimalPriceRegex = try? NSRegularExpression(
        pattern: #"(?<!\d)\d{1,5}[.,]\d{2}(?!\d)"#
    )

    /// Folds Azerbaijani, Turkish, and accented Latin characters so OCR variants always match.
    nonisolated static func normalizeOCRText(_ text: String) -> String {
        var mapped = text.lowercased()
        let replacements: [(String, String)] = [
            ("ə", "e"), ("ı", "i"), ("ş", "s"), ("ç", "c"),
            ("ğ", "g"), ("ö", "o"), ("ü", "u")
        ]
        for (source, target) in replacements {
            mapped = mapped.replacingOccurrences(of: source, with: target)
        }
        return mapped.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    nonisolated static func classifyText(
        lines: [String],
        isScreenshot: Bool
    ) -> (isReceipt: Bool, isDocument: Bool) {
        let result = classifyTextWithScore(lines: lines, isScreenshot: isScreenshot)
        return (result.isReceipt, result.isDocument)
    }

    nonisolated static func classifyTextWithScore(
        lines: [String],
        isScreenshot: Bool
    ) -> (isReceipt: Bool, isDocument: Bool, receiptScore: Int) {
        let joinedRaw = lines.joined(separator: "\n")
        let normalized = normalizeOCRText(joinedRaw)

        var wordTokens = Set<String>()
        var currentWord = ""
        for scalar in normalized.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                currentWord.unicodeScalars.append(scalar)
            } else if !currentWord.isEmpty {
                wordTokens.insert(currentWord)
                currentWord.removeAll(keepingCapacity: true)
            }
        }
        if !currentWord.isEmpty {
            wordTokens.insert(currentWord)
        }

        func matchesTerm(_ term: String) -> Bool {
            if exactTokenTerms.contains(term) {
                return wordTokens.contains(term)
            }
            return normalized.contains(term)
        }

        var negativeHits = 0
        for term in negativeReceiptTerms where normalized.contains(term) {
            negativeHits += 1
        }

        var score = 0
        var strongHits = 0
        for term in strongReceiptTerms where matchesTerm(term) {
            strongHits += 1
            score += 3
        }

        var paymentHits = 0
        for term in paymentTerms where matchesTerm(term) {
            paymentHits += 1
            score += 2
        }

        var statusHits = 0
        for term in statusTerms where matchesTerm(term) {
            statusHits += 1
        }
        score += min(2, statusHits)

        var hasCurrencyAmount = false
        if let currencyAmountRegex {
            let fullRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            if currencyAmountRegex.firstMatch(in: normalized, range: fullRange) != nil {
                hasCurrencyAmount = true
                score += 2
            }
        }

        // Count MilliÖn ("million" after folding) only when paired with financial evidence.
        if wordTokens.contains("million") && (hasCurrencyAmount || paymentHits >= 1) {
            strongHits += 1
            score += 3
        }

        var priceLineCount = 0
        if let decimalPriceRegex {
            for line in lines {
                let normLine = normalizeOCRText(line)
                let nsRange = NSRange(normLine.startIndex..<normLine.endIndex, in: normLine)
                if decimalPriceRegex.firstMatch(in: normLine, range: nsRange) != nil {
                    priceLineCount += 1
                }
            }
        }

        if priceLineCount >= 3 {
            score += 2
        } else if priceLineCount >= 2 {
            score += 1
        }

        let hasMoneyEvidence = hasCurrencyAmount || priceLineCount >= 1
        let hasFiscalStructure = strongHits >= 2 && (paymentHits >= 1 || statusHits >= 1)
        let hasStrongPaymentProof = (strongHits >= 2 || (strongHits >= 1 && paymentHits >= 1) || paymentHits >= 3) && hasMoneyEvidence

        if negativeHits > 0 {
            if hasStrongPaymentProof {
                score -= min(3, 6 * negativeHits)
            } else {
                score -= 6 * negativeHits
            }
        }

        let isReceipt = score >= 5
            && (hasMoneyEvidence || hasFiscalStructure)
            && (negativeHits == 0 || (hasStrongPaymentProof && score >= 8))
        if isReceipt {
            return (true, false, max(0, score))
        }

        let nonWhitespaceCount = joinedRaw.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }.count

        let isDocument: Bool
        if isScreenshot {
            let proseLineCount = lines.reduce(into: 0) { count, line in
                let letterCount = line.reduce(into: 0) { letters, ch in
                    if ch.isLetter { letters += 1 }
                }
                if letterCount >= 24 {
                    count += 1
                }
            }
            isDocument = negativeHits == 0 && proseLineCount >= 4 && nonWhitespaceCount >= 160
        } else {
            isDocument = negativeHits == 0 && (nonWhitespaceCount >= 85 || (lines.count >= 5 && nonWhitespaceCount >= 48))
        }

        return (false, isDocument, max(0, score))
    }

    // MARK: - Fixed-640px & Bokeh-Aware Laplacian Sharpness Helpers

    /// Computes scale-consistent Laplacian variance by resizing the image to a fixed `analysisWidth`
    /// (default `640px`, preserving aspect ratio). When `normalizedROI` is provided (Vision bottom-left
    /// normalized coordinates, e.g. face or salient subject box on `.photoDepthEffect` Portrait photos),
    /// variance is evaluated strictly inside that subject region so bokeh background never triggers false blur.
    nonisolated static func computeLaplacianVariance(
        for cgImage: CGImage,
        analysisWidth: Int = GalleryScannerService.blurAnalysisWidth,
        normalizedROI: CGRect? = nil
    ) -> Double {
        let srcW = max(1, cgImage.width)
        let srcH = max(1, cgImage.height)
        let width = max(8, analysisWidth)
        let height = max(8, Int((Double(srcH) * (Double(width) / Double(srcW))).rounded()))

        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 100.0
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = 1
        var maxX = width - 2
        var minY = 1
        var maxY = height - 2

        if let roi = normalizedROI {
            let clampedX = max(0.0, min(1.0, roi.origin.x))
            let clampedY = max(0.0, min(1.0, roi.origin.y))
            let clampedW = max(0.0, min(1.0 - clampedX, roi.size.width))
            let clampedH = max(0.0, min(1.0 - clampedY, roi.size.height))

            if clampedW > 0.02 && clampedH > 0.02 {
                // Vision normalized ROI has origin at bottom-left; CGContext memory buffer row 0 is top.
                let topLeftY = 1.0 - clampedY - clampedH
                let roiMinX = max(1, Int((clampedX * Double(width)).rounded(.down)))
                let roiMaxX = min(width - 2, Int(((clampedX + clampedW) * Double(width)).rounded(.up)))
                let roiMinY = max(1, Int((topLeftY * Double(height)).rounded(.down)))
                let roiMaxY = min(height - 2, Int(((topLeftY + clampedH) * Double(height)).rounded(.up)))

                if roiMaxX - roiMinX >= 4 && roiMaxY - roiMinY >= 4 {
                    minX = roiMinX
                    maxX = roiMaxX
                    minY = roiMinY
                    maxY = roiMaxY
                }
            }
        }

        var sum: Double = 0
        var sumSq: Double = 0
        var count: Double = 0

        for y in minY...maxY {
            let row = y * width
            let rowUp = (y - 1) * width
            let rowDown = (y + 1) * width
            for x in minX...maxX {
                let center = Double(pixels[row + x])
                let lap = 4.0 * center
                    - Double(pixels[row + x - 1])
                    - Double(pixels[row + x + 1])
                    - Double(pixels[rowUp + x])
                    - Double(pixels[rowDown + x])
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }

        guard count > 0 else { return 100.0 }
        let mean = sum / count
        return max(0, (sumSq / count) - (mean * mean))
    }

    private nonisolated static func cgImagePropertyOrientation(
        from orientation: UIImage.Orientation
    ) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    private nonisolated static func makeUprightCGImage(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cgImage = image.cgImage {
            return cgImage
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return rendered.cgImage
    }
}

/// Lightweight disjoint-set union structure for clustering exact duplicate components.
private struct DisjointSet {
    private var parent: [Int]

    init(count: Int) {
        self.parent = Array(0..<count)
    }

    mutating func find(_ x: Int) -> Int {
        var root = x
        while parent[root] != root {
            root = parent[root]
        }
        var current = x
        while parent[current] != root {
            let next = parent[current]
            parent[current] = root
            current = next
        }
        return root
    }

    mutating func union(_ a: Int, _ b: Int) {
        let rootA = find(a)
        let rootB = find(b)
        if rootA != rootB {
            parent[rootB] = rootA
        }
    }

    mutating func components() -> [[Int]] {
        var grouped: [Int: [Int]] = [:]
        for index in parent.indices {
            let root = find(index)
            grouped[root, default: []].append(index)
        }
        return Array(grouped.values)
    }
}
