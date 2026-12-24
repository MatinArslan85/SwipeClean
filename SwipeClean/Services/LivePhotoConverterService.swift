import CoreLocation
import Foundation
import Observation
import Photos

/// Faithful metadata snapshot captured from an original Live Photo before creating its still replacement.
struct LivePhotoMetadataSnapshot: Equatable, Sendable {
    let creationDate: Date?
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?
    let horizontalAccuracy: Double?
    let verticalAccuracy: Double?
    let locationTimestamp: Date?
    let isFavorite: Bool
    let albumIDs: [String]
    let uniformTypeIdentifier: String?
    let originalFilename: String?

    init(
        creationDate: Date?,
        location: CLLocation? = nil,
        isFavorite: Bool,
        albumIDs: [String],
        uniformTypeIdentifier: String? = nil,
        originalFilename: String? = nil
    ) {
        self.creationDate = creationDate
        if let location {
            self.latitude = location.coordinate.latitude
            self.longitude = location.coordinate.longitude
            self.altitude = location.altitude
            self.horizontalAccuracy = location.horizontalAccuracy
            self.verticalAccuracy = location.verticalAccuracy
            self.locationTimestamp = location.timestamp
        } else {
            self.latitude = nil
            self.longitude = nil
            self.altitude = nil
            self.horizontalAccuracy = nil
            self.verticalAccuracy = nil
            self.locationTimestamp = nil
        }
        self.isFavorite = isFavorite
        self.albumIDs = albumIDs
        self.uniformTypeIdentifier = uniformTypeIdentifier
        self.originalFilename = originalFilename
    }

    func makeLocation() -> CLLocation? {
        guard let latitude, let longitude else { return nil }
        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude ?? 0,
            horizontalAccuracy: horizontalAccuracy ?? kCLLocationAccuracyBest,
            verticalAccuracy: verticalAccuracy ?? kCLLocationAccuracyBest,
            timestamp: locationTimestamp ?? creationDate ?? Date()
        )
    }

    nonisolated static func capture(
        from asset: PHAsset,
        albumIDs: [String],
        stillResource: PHAssetResource?
    ) -> LivePhotoMetadataSnapshot {
        LivePhotoMetadataSnapshot(
            creationDate: asset.creationDate,
            location: asset.location,
            isFavorite: asset.isFavorite,
            albumIDs: albumIDs,
            uniformTypeIdentifier: stillResource?.uniformTypeIdentifier,
            originalFilename: stillResource?.originalFilename
        )
    }
}

/// Summary of a completed or partially completed Live Photo → Still conversion batch.
struct LivePhotoConversionBatchResult: Sendable {
    let convertedCount: Int
    let failedICloudCount: Int
    let skippedCount: Int
    let estimatedReclaimableBytes: Int64
    let errorMessages: [String]
}

/// Batch Live Photo → Still converter preserving full-quality HDR/HEIC still data,
/// original creationDate, GPS location, isFavorite flag, and user album memberships.
/// Never auto-deletes originals per item — stages originals for a single native batch confirmation.
@Observable
@MainActor
final class LivePhotoConverterService {
    private(set) var isConverting = false
    private(set) var progress: Double = 0
    private(set) var convertedCount = 0
    private(set) var totalCount = 0
    private(set) var statusText: String = ""
    private(set) var pendingOriginalAssets: [PHAsset] = []
    private(set) var pendingReclaimableBytes: Int64 = 0
    private(set) var lastBatchResult: LivePhotoConversionBatchResult?
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private var conversionTask: Task<Void, Never>?

    init() {}

    var hasPendingOriginalsToClean: Bool {
        !pendingOriginalAssets.isEmpty
    }

    // MARK: - Savings Estimation (Pure & Testable)

    /// Estimates reclaimable bytes when removing the paired motion video from a Live Photo.
    /// Uses exact paired-video byte count when local; otherwise estimates ~55% of the Live Photo size.
    nonisolated static func estimateSavingsBytes(
        photoBytes: Int64,
        pairedVideoBytes: Int64,
        fallbackTotalBytes: Int64 = 0
    ) -> Int64 {
        if pairedVideoBytes > 0 {
            return pairedVideoBytes
        }
        if photoBytes > 0 {
            // Live Photo paired MOV typically represents ~50–60% of combined Live Photo storage.
            return max(0, Int64((Double(photoBytes) * 0.55).rounded()))
        }
        if fallbackTotalBytes > 0 {
            return max(0, Int64((Double(fallbackTotalBytes) * 0.55).rounded()))
        }
        return 0
    }

    /// Selects the highest-quality still image resource (`.fullSizePhoto` if edited, otherwise `.photo`).
    nonisolated static func selectPrimaryStillResource(from resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo })
    }

    /// Selects the paired motion video resource (`.fullSizePairedVideo` if edited, otherwise `.pairedVideo`).
    nonisolated static func selectPairedVideoResource(from resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first(where: { $0.type == .fullSizePairedVideo })
            ?? resources.first(where: { $0.type == .pairedVideo })
    }

    nonisolated static func estimateSavings(for asset: PHAsset) -> Int64 {
        let resources = PHAssetResource.assetResources(for: asset)
        let photoBytes = selectPrimaryStillResource(from: resources)
            .map { PhotoLibraryManager.resourceByteSize(for: $0) } ?? 0
        let videoBytes = selectPairedVideoResource(from: resources)
            .map { PhotoLibraryManager.resourceByteSize(for: $0) } ?? 0
        let fallbackTotal = Int64(max(1, asset.pixelWidth * asset.pixelHeight)) / 2
        return estimateSavingsBytes(
            photoBytes: photoBytes,
            pairedVideoBytes: videoBytes,
            fallbackTotalBytes: fallbackTotal
        )
    }

    /// Fast sampled summary for the Clean Hub card: total Live Photos count, estimated reclaimable bytes, and preview ID.
    nonisolated static func fetchLivePhotosSavingsSummary(
        sampleLimit: Int = 36
    ) async -> (count: Int, estimatedSavingsBytes: Int64, previewAssetID: String?) {
        await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoLive.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            let total = result.count
            guard total > 0 else { return (0, 0, nil) }

            let samples = min(total, max(1, sampleLimit))
            let step = max(1, total / samples)
            var sampleSum: Int64 = 0
            var sampledCount: Int64 = 0
            var idx = 0

            while idx < total && sampledCount < Int64(samples) {
                if Task.isCancelled { break }
                autoreleasepool {
                    let asset = result.object(at: idx)
                    sampleSum += estimateSavings(for: asset)
                }
                sampledCount += 1
                idx += step
            }

            let estimatedTotal = sampledCount > 0 ? (sampleSum / sampledCount) * Int64(total) : 0
            return (total, estimatedTotal, result.firstObject?.localIdentifier)
        }.value
    }

    // MARK: - Batch Conversion (Never Auto-Deletes Originals)

    func convertBatch(assets: [PHAsset]) async {
        guard !isConverting, !assets.isEmpty else { return }

        isConverting = true
        progress = 0
        convertedCount = 0
        totalCount = assets.count
        statusText = "Preparing Live Photos…"
        lastErrorMessage = nil
        lastBatchResult = nil
        pendingOriginalAssets = []
        pendingReclaimableBytes = 0

        let sendableAssets = assets.map(SendableLiveAsset.init)

        let task = Task { [weak self] in
            guard let self else { return }

            var convertedOriginals: [PHAsset] = []
            var reclaimableBytes: Int64 = 0
            var failedICloud = 0
            var skipped = 0
            var errors: [String] = []

            for (offset, box) in sendableAssets.enumerated() {
                if Task.isCancelled { break }
                let asset = box.asset
                self.statusText = "Converting \(offset + 1) of \(sendableAssets.count)…"
                self.progress = Double(offset) / Double(max(1, sendableAssets.count))

                do {
                    let savedBytes = try await Self.convertSingleLivePhoto(asset: asset)
                    convertedOriginals.append(asset)
                    reclaimableBytes += savedBytes
                    self.convertedCount = convertedOriginals.count
                } catch is CancellationError {
                    break
                } catch let error as ConversionFailure {
                    switch error {
                    case .iCloudUnavailable(let reason):
                        failedICloud += 1
                        errors.append(reason)
                    case .missingStillResource:
                        skipped += 1
                    case .saveFailed(let reason):
                        errors.append(reason)
                    }
                } catch {
                    errors.append(error.localizedDescription)
                }
            }

            self.pendingOriginalAssets = convertedOriginals
            self.pendingReclaimableBytes = reclaimableBytes
            self.progress = convertedOriginals.isEmpty ? 0 : 1.0
            self.statusText = convertedOriginals.isEmpty
                ? "No Live Photos were converted"
                : "Created \(convertedOriginals.count) still \(convertedOriginals.count == 1 ? "photo" : "photos")"
            self.lastBatchResult = LivePhotoConversionBatchResult(
                convertedCount: convertedOriginals.count,
                failedICloudCount: failedICloud,
                skippedCount: skipped,
                estimatedReclaimableBytes: reclaimableBytes,
                errorMessages: errors
            )
            if !errors.isEmpty {
                self.lastErrorMessage = failedICloud > 0
                    ? "\(failedICloud) iCloud Live \(failedICloud == 1 ? "Photo" : "Photos") could not be downloaded."
                    : errors.first
            }
        }

        conversionTask = task
        await task.value
        conversionTask = nil
        isConverting = false
    }

    func cancelConversion() {
        conversionTask?.cancel()
        conversionTask = nil
        isConverting = false
        statusText = "Conversion cancelled"
    }

    /// Triggers a single native Apple Photos batch delete confirmation for all converted original Live Photos.
    @discardableResult
    func deletePendingOriginals(
        using photoLibraryManager: PhotoLibraryManager,
        statsStore: StatsStore,
        smartListsStore: SmartListsStore
    ) async -> Int? {
        guard !pendingOriginalAssets.isEmpty else { return nil }
        let originals = pendingOriginalAssets
        let bytesToRecord = pendingReclaimableBytes
        let deletedIDs = Set(originals.map(\.localIdentifier))

        do {
            let deletedCount = try await photoLibraryManager.deleteAssets(originals)
            statsStore.recordBatchDeletion(
                photosCount: deletedCount,
                videosCount: 0,
                photoBytes: bytesToRecord,
                videoBytes: 0
            )
            smartListsStore.removeDeletedAssets(ids: deletedIDs)
            pendingOriginalAssets = []
            pendingReclaimableBytes = 0
            statusText = "Moved \(deletedCount) original Live Photos to Recently Deleted"
            return deletedCount
        } catch PhotoLibraryError.userCancelled {
            return nil
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    func clearPendingState() {
        pendingOriginalAssets = []
        pendingReclaimableBytes = 0
        lastBatchResult = nil
        lastErrorMessage = nil
    }

    // MARK: - Private PhotoKit Worker

    private struct SendableLiveAsset: @unchecked Sendable {
        let asset: PHAsset
    }

    private enum ConversionFailure: Error {
        case missingStillResource
        case iCloudUnavailable(String)
        case saveFailed(String)
    }

    private nonisolated static func convertSingleLivePhoto(asset: PHAsset) async throws -> Int64 {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let stillResource = selectPrimaryStillResource(from: resources) else {
            throw ConversionFailure.missingStillResource
        }

        let estimatedSavings = estimateSavings(for: asset)
        let albumIDs = fetchContainingUserAlbumIDs(for: asset)
        let metadata = LivePhotoMetadataSnapshot.capture(
            from: asset,
            albumIDs: albumIDs,
            stillResource: stillResource
        )

        let stillData = try await requestResourceData(for: stillResource)
        guard !stillData.isEmpty else {
            throw ConversionFailure.iCloudUnavailable("Original still image could not be fetched from iCloud.")
        }

        try await saveStillAsset(data: stillData, metadata: metadata)
        return estimatedSavings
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

    private nonisolated static func requestResourceData(for resource: PHAssetResource) async throws -> Data {
        final class RequestHolder: @unchecked Sendable {
            private let lock = NSLock()
            var requestID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
            func set(_ id: PHAssetResourceDataRequestID) {
                lock.lock(); requestID = id; lock.unlock()
            }
            func take() -> PHAssetResourceDataRequestID {
                lock.lock()
                let id = requestID
                requestID = PHInvalidAssetResourceDataRequestID
                lock.unlock()
                return id
            }
        }

        final class DataAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()
            func append(_ chunk: Data) {
                lock.lock(); buffer.append(chunk); lock.unlock()
            }
            func finish() -> Data {
                lock.lock(); defer { lock.unlock() }
                return buffer
            }
        }

        let holder = RequestHolder()
        let accumulator = DataAccumulator()
        let manager = PHAssetResourceManager.default()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true

                let requestID = manager.requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        accumulator.append(chunk)
                    },
                    completionHandler: { error in
                        if let error {
                            let nsError = error as NSError
                            if nsError.code == NSUserCancelledError {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(
                                    throwing: ConversionFailure.iCloudUnavailable(error.localizedDescription)
                                )
                            }
                            return
                        }
                        continuation.resume(returning: accumulator.finish())
                    }
                )
                holder.set(requestID)
            }
        } onCancel: {
            let id = holder.take()
            if id != PHInvalidAssetResourceDataRequestID {
                manager.cancelDataRequest(id)
            }
        }
    }

    private nonisolated static func saveStillAsset(
        data: Data,
        metadata: LivePhotoMetadataSnapshot
    ) async throws {
        let albumCollections: [PHAssetCollection]
        if !metadata.albumIDs.isEmpty {
            let fetch = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: metadata.albumIDs,
                options: nil
            )
            var found: [PHAssetCollection] = []
            fetch.enumerateObjects { collection, _, _ in
                found.append(collection)
            }
            albumCollections = found
        } else {
            albumCollections = []
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let creationRequest = PHAssetCreationRequest.forAsset()
                let resourceOptions = PHAssetResourceCreationOptions()
                resourceOptions.uniformTypeIdentifier = metadata.uniformTypeIdentifier
                resourceOptions.originalFilename = metadata.originalFilename
                creationRequest.addResource(with: .photo, data: data, options: resourceOptions)
                creationRequest.creationDate = metadata.creationDate
                creationRequest.location = metadata.makeLocation()
                creationRequest.isFavorite = metadata.isFavorite

                if let placeholder = creationRequest.placeholderForCreatedAsset {
                    for album in albumCollections {
                        PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                    }
                }
            }
        } catch {
            throw ConversionFailure.saveFailed(error.localizedDescription)
        }
    }
}
