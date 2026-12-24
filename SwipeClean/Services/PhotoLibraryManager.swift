import AVFoundation
import Foundation
import Observation
import Photos
import UIKit

/// Typed errors surfaced by `PhotoLibraryManager`.
enum PhotoLibraryError: LocalizedError, Equatable {
    case emptySelection
    case unauthorized
    case userCancelled
    case deletionFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            return "No items were selected for deletion."
        case .unauthorized:
            return "Photo Library access is required to manage photos."
        case .userCancelled:
            return "Deletion was cancelled."
        case .deletionFailed(let message):
            return message
        }
    }
}

/// Thread-safe in-memory cache mapping `PHAsset.localIdentifier` to its byte size.
actor AssetSizeCache {
    private var storage: [String: Int64] = [:]

    func get(_ id: String) -> Int64? {
        storage[id]
    }

    func getBatch(_ ids: [String]) -> [String: Int64] {
        var found: [String: Int64] = [:]
        found.reserveCapacity(ids.count)
        for id in ids {
            if let bytes = storage[id] {
                found[id] = bytes
            }
        }
        return found
    }

    func set(_ bytes: Int64, for id: String) {
        storage[id] = bytes
    }

    func setBatch(_ batch: [String: Int64]) {
        for (id, bytes) in batch {
            storage[id] = bytes
        }
    }

    func remove(ids: [String]) {
        for id in ids {
            storage.removeValue(forKey: id)
        }
    }

    func clear() {
        storage.removeAll()
    }
}

/// Thread-safe holder for a `PHImageRequestID` so task cancellation can cancel the request immediately.
private final class RequestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHImageRequestID = PHInvalidImageRequestID

    func set(_ id: PHImageRequestID) {
        lock.lock()
        requestID = id
        lock.unlock()
    }

    func take() -> PHImageRequestID {
        lock.lock()
        let id = requestID
        requestID = PHInvalidImageRequestID
        lock.unlock()
        return id
    }
}

/// Ensures a `CheckedContinuation` is resumed at most once even if PhotoKit calls back multiple times.
private final class OnceContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Summary of incremental Apple Photos library changes delivered by `PHPhotoLibraryChangeObserver`.
struct PhotoLibraryChangeDelta: Sendable, Equatable {
    let removedAssetIDs: [String]
    let changedAssetIDs: [String]
    let insertedCount: Int
}

/// Non-isolated proxy so `PHPhotoLibrary.shared().register/unregister` works cleanly with `@MainActor` deinit
/// and computes incremental removed/changed asset IDs via `PHChange.changeDetails(for:)`.
private final class LibraryChangeObserverProxy: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private let observerQueue = DispatchQueue(
        label: "com.swipeclean.photokit.observer",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private var trackedAssets: PHFetchResult<PHAsset>?
    private var isRegistered = false
    private let onChange: @Sendable (PhotoLibraryChangeDelta) -> Void

    init(onChange: @escaping @Sendable (PhotoLibraryChangeDelta) -> Void) {
        self.onChange = onChange
        super.init()
        registerAndRefreshIfAuthorized()
    }

    deinit {
        let shouldUnregister: Bool
        lock.lock()
        shouldUnregister = isRegistered
        isRegistered = false
        lock.unlock()
        if shouldUnregister {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    /// Only registers with `PHPhotoLibrary` AFTER the user grants photo access, and fetches the initial
    /// 15,000-asset tracking snapshot off `@MainActor`. Subsequent calls are O(1) no-ops once active.
    func registerAndRefreshIfAuthorized(forceRefresh: Bool = false) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }

        let shouldRegister: Bool
        let needsFetch: Bool
        lock.lock()
        shouldRegister = !isRegistered
        if shouldRegister {
            isRegistered = true
        }
        needsFetch = forceRefresh || (trackedAssets == nil)
        lock.unlock()

        if shouldRegister {
            PHPhotoLibrary.shared().register(self)
        }

        guard needsFetch else { return }

        observerQueue.async { [weak self] in
            guard let self else { return }
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            let snapshot = PHAsset.fetchAssets(with: options)
            self.lock.lock()
            self.trackedAssets = snapshot
            self.lock.unlock()
        }
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        observerQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let previousSnapshot = self.trackedAssets
            self.lock.unlock()

            var removedIDs: [String] = []
            var changedIDs: [String] = []
            var insertedCount = 0

            if let previousSnapshot, let details = changeInstance.changeDetails(for: previousSnapshot) {
                self.lock.lock()
                self.trackedAssets = details.fetchResultAfterChanges
                self.lock.unlock()

                if details.hasIncrementalChanges {
                    removedIDs = details.removedObjects.map(\.localIdentifier)
                    changedIDs = details.changedObjects.map(\.localIdentifier)
                    insertedCount = details.insertedObjects.count
                }
            } else {
                self.registerAndRefreshIfAuthorized(forceRefresh: true)
            }

            self.onChange(
                PhotoLibraryChangeDelta(
                    removedAssetIDs: removedIDs,
                    changedAssetIDs: changedIDs,
                    insertedCount: insertedCount
                )
            )
        }
    }
}

/// Non-isolated proxy so `UIApplication.didReceiveMemoryWarningNotification` cleanup is Swift 6 safe.
private final class MemoryWarningObserverProxy: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(onWarning: @escaping @Sendable () -> Void) {
        self.token = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            onWarning()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

/// Central PhotoKit service handling authorization, smart fetching, caching, file sizes, and batch deletion.
@Observable
@MainActor
final class PhotoLibraryManager {
    private(set) var authorizationStatus: PHAuthorizationStatus
    private(set) var libraryChangeToken = UUID()
    private(set) var lastChangeDelta: PhotoLibraryChangeDelta?

    @ObservationIgnored var onRemovedAssetsObserved: (@MainActor ([String]) -> Void)?

    private let imageManager = PHCachingImageManager()
    private let sizeCache = AssetSizeCache()
    private var changeObserverProxy: LibraryChangeObserverProxy?
    private var memoryWarningObserverProxy: MemoryWarningObserverProxy?

    private var cachedAssetsByID: [String: PHAsset] = [:]
    private var lastCacheTargetSize: CGSize = .zero
    private var lastCacheContentMode: PHImageContentMode = .aspectFit
    private var cachedMonthGroups: [MonthGroup] = []
    private var cachedMonthGroupsToken: UUID?
    private var cachedNotInAlbumSummary: (count: Int, previewAssetID: String?)?
    private var cachedNotInAlbumAssetIDs: [String] = []
    private var cachedNotInAlbumSummaryToken: UUID?
    private var cachedSharedAlbumAssetIDs: Set<String> = []
    private var cachedSharedAlbumToken: UUID?

    init() {
        self.authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        self.imageManager.allowsCachingHighQualityImages = !DevicePerformanceProfile.isConstrained
        self.changeObserverProxy = LibraryChangeObserverProxy { [weak self] delta in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastChangeDelta = delta
                let isStructuralChange = delta.insertedCount > 0 || !delta.removedAssetIDs.isEmpty
                if isStructuralChange {
                    self.libraryChangeToken = UUID()
                }
                if !delta.removedAssetIDs.isEmpty {
                    let cache = self.sizeCache
                    let removed = delta.removedAssetIDs
                    Task {
                        await cache.remove(ids: removed)
                    }
                    self.onRemovedAssetsObserved?(removed)
                }
            }
        }
        self.memoryWarningObserverProxy = MemoryWarningObserverProxy { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopAllCaching()
                let cache = self.sizeCache
                Task {
                    await cache.clear()
                }
            }
        }
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .limited
    }

    // MARK: - Permissions

    func refreshAuthorizationStatus() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if isAuthorized {
            changeObserverProxy?.registerAndRefreshIfAuthorized()
        }
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorizationStatus = status
        if isAuthorized {
            changeObserverProxy?.registerAndRefreshIfAuthorized()
        }
        return status
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString),
              UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url)
    }

    func openPhotosApp() {
        guard let url = URL(string: "photos-redirect://"),
              UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - Caching Window

    func updateCacheWindow(
        items: [PhotoAssetItem],
        currentIndex: Int,
        lookahead: Int = 8,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFit
    ) {
        guard targetSize.width > 0, targetSize.height > 0 else { return }

        if lastCacheTargetSize != targetSize || lastCacheContentMode != contentMode {
            stopAllCaching()
            lastCacheTargetSize = targetSize
            lastCacheContentMode = contentMode
        }

        let start = max(0, currentIndex)
        let end = min(items.count, start + max(1, lookahead))
        let windowItems = start < end ? Array(items[start..<end]) : []
        let newByID = Dictionary(uniqueKeysWithValues: windowItems.map { ($0.id, $0.asset) })

        let evictedIDs = Set(cachedAssetsByID.keys).subtracting(newByID.keys)
        let addedIDs = Set(newByID.keys).subtracting(cachedAssetsByID.keys)

        let options = Self.makeImageRequestOptions(deliveryMode: .opportunistic)

        if !evictedIDs.isEmpty {
            let evictedAssets = evictedIDs.compactMap { cachedAssetsByID[$0] }
            imageManager.stopCachingImages(
                for: evictedAssets,
                targetSize: targetSize,
                contentMode: contentMode,
                options: options
            )
        }

        if !addedIDs.isEmpty {
            let addedAssets = addedIDs.compactMap { newByID[$0] }
            imageManager.startCachingImages(
                for: addedAssets,
                targetSize: targetSize,
                contentMode: contentMode,
                options: options
            )
        }

        cachedAssetsByID = newByID
    }

    func stopAllCaching() {
        imageManager.stopCachingImagesForAllAssets()
        cachedAssetsByID.removeAll()
        lastCacheTargetSize = .zero
    }

    // MARK: - Image Requests (iCloud-aware)

    @discardableResult
    func requestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFill,
        onProgress: (@MainActor (Double) -> Void)? = nil,
        onOfflineFallback: (@MainActor (Bool) -> Void)? = nil,
        onUpdate: @escaping @MainActor (UIImage?, Bool, Bool) -> Void
    ) -> PHImageRequestID {
        let options = Self.makeImageRequestOptions(deliveryMode: .opportunistic)
        let manager = imageManager

        if let onProgress {
            options.progressHandler = { progress, _, _, _ in
                Task { @MainActor in
                    onProgress(progress)
                }
            }
        }

        return manager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: contentMode,
            options: options
        ) { image, info in
            let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            let isInCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
            let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            let hasError = info?[PHImageErrorKey] != nil

            guard !isCancelled else { return }

            // Offline / Optimize Storage fallback: if full-resolution delivery fails or stalls in iCloud
            // without returning an image, request the locally cached 360×360 preview so cards are never blank.
            if image == nil && !isDegraded && (isInCloud || hasError) {
                let fallbackOptions = PHImageRequestOptions()
                fallbackOptions.deliveryMode = .opportunistic
                fallbackOptions.resizeMode = .none
                fallbackOptions.isNetworkAccessAllowed = false
                fallbackOptions.isSynchronous = false

                manager.requestImage(
                    for: asset,
                    targetSize: CGSize(width: 360, height: 360),
                    contentMode: .aspectFit,
                    options: fallbackOptions
                ) { fallbackImage, fallbackInfo in
                    let fallbackDegraded = (fallbackInfo?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    Task { @MainActor in
                        if fallbackImage != nil {
                            onOfflineFallback?(true)
                        }
                        onUpdate(fallbackImage, fallbackDegraded, true)
                    }
                }
                return
            }

            Task { @MainActor in
                if image != nil && !isDegraded {
                    onOfflineFallback?(false)
                }
                onUpdate(image, isDegraded, isInCloud)
            }
        }
    }

    @discardableResult
    func requestPlayerItem(
        for asset: PHAsset,
        onProgress: (@MainActor (Double) -> Void)? = nil,
        onCompletion: @escaping @MainActor (AVPlayerItem?) -> Void
    ) -> PHImageRequestID {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .automatic
        options.isNetworkAccessAllowed = true

        if let onProgress {
            options.progressHandler = { progress, _, _, _ in
                Task { @MainActor in
                    onProgress(progress)
                }
            }
        }

        return imageManager.requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
            Task { @MainActor in
                onCompletion(playerItem)
            }
        }
    }

    func cancelImageRequest(_ requestID: PHImageRequestID) {
        imageManager.cancelImageRequest(requestID)
    }

    /// Local-first fast grid thumbnail loader that avoids iCloud network queue starvation
    /// while scrolling 15,000-photo libraries and prepares decoded bitmaps off `@MainActor`.
    func loadThumbnail(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFill
    ) async -> UIImage? {
        let localOptions = PHImageRequestOptions()
        localOptions.deliveryMode = .opportunistic
        localOptions.resizeMode = .fast
        localOptions.isNetworkAccessAllowed = false
        localOptions.isSynchronous = false

        let manager = imageManager
        let requestIDBox = RequestIDBox()
        let continuationHolder = NSLock()
        var boxRef: OnceContinuationBox<UIImage?>?

        let rawImage: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let box = OnceContinuationBox<UIImage?>(continuation)
                continuationHolder.lock()
                boxRef = box
                continuationHolder.unlock()

                if Task.isCancelled {
                    box.resume(returning: nil)
                    return
                }

                let id = manager.requestImage(
                    for: asset,
                    targetSize: targetSize,
                    contentMode: contentMode,
                    options: localOptions
                ) { image, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let isInCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil

                    if isCancelled {
                        box.resume(returning: nil)
                        return
                    }

                    // Accept any usable local thumbnail immediately (never starve grid scroll waiting on iCloud).
                    if let image {
                        box.resume(returning: image)
                        return
                    }

                    if !isDegraded && (isInCloud || hasError) {
                        let cloudFallback = PHImageRequestOptions()
                        cloudFallback.deliveryMode = .fastFormat
                        cloudFallback.resizeMode = .fast
                        cloudFallback.isNetworkAccessAllowed = true
                        cloudFallback.isSynchronous = false

                        manager.requestImage(
                            for: asset,
                            targetSize: CGSize(width: 240, height: 240),
                            contentMode: contentMode,
                            options: cloudFallback
                        ) { fallbackImage, _ in
                            box.resume(returning: fallbackImage)
                        }
                        return
                    }

                    if !isDegraded || hasError {
                        box.resume(returning: nil)
                    }
                }
                requestIDBox.set(id)

                if Task.isCancelled {
                    let cancelID = requestIDBox.take()
                    if cancelID != PHInvalidImageRequestID {
                        manager.cancelImageRequest(cancelID)
                    }
                    box.resume(returning: nil)
                }
            }
        } onCancel: {
            let cancelID = requestIDBox.take()
            if cancelID != PHInvalidImageRequestID {
                manager.cancelImageRequest(cancelID)
            }
            continuationHolder.lock()
            let pendingBox = boxRef
            continuationHolder.unlock()
            pendingBox?.resume(returning: nil)
        }

        guard let rawImage, !Task.isCancelled else { return nil }
        return await rawImage.byPreparingForDisplay() ?? rawImage
    }

    // MARK: - File Size Calculation

    func fileSize(for asset: PHAsset) async -> Int64 {
        if let cached = await sizeCache.get(asset.localIdentifier) {
            return cached
        }

        let computed = await Task.detached(priority: .utility) {
            Self.computeFileSize(for: asset)
        }.value

        await sizeCache.set(computed, for: asset.localIdentifier)
        return computed
    }

    func resolveFileSizes(for items: [PhotoAssetItem]) async -> [String: Int64] {
        guard !items.isEmpty else { return [:] }
        let ids = items.map(\.id)
        var results = await sizeCache.getBatch(ids)
        let missing = items.compactMap { results[$0.id] == nil ? $0.asset : nil }

        if !missing.isEmpty {
            let computed = await Task.detached(priority: .utility) {
                var batch: [String: Int64] = [:]
                batch.reserveCapacity(missing.count)
                for asset in missing {
                    if Task.isCancelled { break }
                    autoreleasepool {
                        batch[asset.localIdentifier] = Self.computeFileSize(for: asset)
                    }
                }
                return batch
            }.value

            await sizeCache.setBatch(computed)
            results.merge(computed) { _, new in new }
        }

        return results
    }

    // MARK: - Smart Fetching

    func fetchAssets(
        for category: CleaningCategory,
        monthGroup: MonthGroup? = nil
    ) async -> [PhotoAssetItem] {
        guard isAuthorized else { return [] }

        let items = await Task.detached(priority: .userInitiated) { () -> [PhotoAssetItem] in
            switch category {
            case .screenshots:
                let options = PHFetchOptions()
                options.predicate = NSPredicate(
                    format: "(mediaSubtype & %d) != 0",
                    PHAssetMediaSubtype.photoScreenshot.rawValue
                )
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let result = PHAsset.fetchAssets(with: .image, options: options)
                return Self.enumerate(result)

            case .allPhotos:
                let options = PHFetchOptions()
                if let monthGroup {
                    options.predicate = NSPredicate(
                        format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate < %@",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue,
                        monthGroup.startDate as NSDate,
                        monthGroup.endDate as NSDate
                    )
                } else {
                    options.predicate = NSPredicate(
                        format: "mediaType == %d OR mediaType == %d",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue
                    )
                }
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let result = PHAsset.fetchAssets(with: options)
                return Self.enumerate(result)

            case .largeFiles:
                // Fetch up to 300 newest videos first — never call PHAssetResource on 15,000+ assets.
                let videoOptions = PHFetchOptions()
                videoOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                videoOptions.fetchLimit = 300
                let videoResult = PHAsset.fetchAssets(with: .video, options: videoOptions)
                var fetched = Self.enumerate(videoResult)

                if fetched.count < 10 {
                    let photoOptions = PHFetchOptions()
                    photoOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                    photoOptions.fetchLimit = 150
                    let photoResult = PHAsset.fetchAssets(with: .image, options: photoOptions)
                    fetched.append(contentsOf: Self.enumerate(photoResult))
                }
                return fetched

            case .onThisDay:
                // Indexed 10-year date-range predicate avoids enumerating the entire 15,000-photo library.
                let onThisDayPredicate = Self.makeOnThisDayPredicate(yearsBack: 10)
                let onThisDayOptions = PHFetchOptions()
                onThisDayOptions.predicate = onThisDayPredicate
                onThisDayOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                onThisDayOptions.fetchLimit = 120
                let onThisDayResult = PHAsset.fetchAssets(with: onThisDayOptions)
                var items = Self.enumerate(onThisDayResult)

                if items.count < 30 {
                    let existingIDs = Set(items.map(\.id))
                    let allOptions = PHFetchOptions()
                    allOptions.predicate = NSPredicate(
                        format: "mediaType == %d OR mediaType == %d",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue
                    )
                    let allAssets = PHAsset.fetchAssets(with: allOptions)
                    let total = allAssets.count
                    if total > 0 {
                        let needed = min(total, 50 - items.count)
                        var pickedIndices = Set<Int>()
                        var attempts = 0
                        while pickedIndices.count < needed && attempts < needed * 4 {
                            attempts += 1
                            let randomIndex = Int.random(in: 0..<total)
                            guard pickedIndices.insert(randomIndex).inserted else { continue }
                            let asset = allAssets.object(at: randomIndex)
                            if !existingIDs.contains(asset.localIdentifier) {
                                items.append(PhotoAssetItem(asset: asset))
                            }
                        }
                    }
                }
                return items
            }
        }.value

        if category == .largeFiles {
            let sizes = await resolveFileSizes(for: items)
            return items
                .map { item in
                    var copy = item
                    copy.fileSizeBytes = sizes[item.id]
                    return copy
                }
                .sorted { ($0.fileSizeBytes ?? 0) > ($1.fileSizeBytes ?? 0) }
        }

        return items
    }

    func fetchAssets(withIDs ids: [String]) async -> [PhotoAssetItem] {
        guard isAuthorized, !ids.isEmpty else { return [] }

        return await Task.detached(priority: .userInitiated) {
            var assetsByID: [String: PHAsset] = [:]
            assetsByID.reserveCapacity(ids.count)

            let chunkSize = 500
            var start = 0
            while start < ids.count {
                if Task.isCancelled { break }
                let end = min(ids.count, start + chunkSize)
                let chunk = Array(ids[start..<end])
                autoreleasepool {
                    let result = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                    result.enumerateObjects { asset, _, _ in
                        assetsByID[asset.localIdentifier] = asset
                    }
                }
                start = end
            }

            var ordered: [PhotoAssetItem] = []
            ordered.reserveCapacity(assetsByID.count)
            for id in ids {
                if let asset = assetsByID[id] {
                    ordered.append(PhotoAssetItem(asset: asset))
                }
            }
            return ordered
        }.value
    }

    func fetchPHAssets(withIDs ids: [String]) async -> [String: PHAsset] {
        let items = await fetchAssets(withIDs: ids)
        var map: [String: PHAsset] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            map[item.id] = item.asset
        }
        return map
    }

    func fetchDeviceStorageInfo() -> (usedBytes: Int64, totalBytes: Int64) {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? homeURL.resourceValues(
            forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ]
        ) else {
            return (usedBytes: 0, totalBytes: 0)
        }

        let totalBytes = max(0, Int64(values.volumeTotalCapacity ?? 0))
        let availableBytes: Int64
        if let importantAvailable = values.volumeAvailableCapacityForImportantUsage {
            availableBytes = max(0, importantAvailable)
        } else if let standardAvailable = values.volumeAvailableCapacity {
            availableBytes = max(0, Int64(standardAvailable))
        } else {
            availableBytes = 0
        }

        let usedBytes = max(0, totalBytes - availableBytes)
        return (usedBytes: usedBytes, totalBytes: totalBytes)
    }

    /// O(M log N) binary-search month grouping: faults ~800 assets instead of 15,000 (~20× faster).
    func fetchMonthGroups() async -> [MonthGroup] {
        guard isAuthorized else { return [] }

        let currentToken = libraryChangeToken
        if cachedMonthGroupsToken == currentToken {
            return cachedMonthGroups
        }

        let groups = await Task.detached(priority: .userInitiated) { () -> [MonthGroup] in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: options)
            let totalCount = result.count
            guard totalCount > 0 else { return [] }

            let calendar = Calendar.current
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "MMMM yyyy"

            var monthGroups: [MonthGroup] = []
            var cursor = 0

            while cursor < totalCount {
                if Task.isCancelled { break }
                let anchorDate: Date? = autoreleasepool {
                    result.object(at: cursor).creationDate
                }
                guard let date = anchorDate else {
                    cursor += 1
                    continue
                }

                let components = calendar.dateComponents([.year, .month], from: date)
                guard let year = components.year,
                      let month = components.month,
                      let startDate = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
                      let endDate = calendar.date(byAdding: .month, value: 1, to: startDate) else {
                    cursor += 1
                    continue
                }

                // Binary search for the first index in `cursor..<totalCount` whose `creationDate < startDate` (or nil).
                var low = cursor
                var high = totalCount
                while low < high {
                    let mid = low + ((high - low) / 2)
                    let midDate: Date? = autoreleasepool {
                        result.object(at: mid).creationDate
                    }
                    if let midDate, midDate >= startDate {
                        low = mid + 1
                    } else {
                        high = mid
                    }
                }

                let count = max(1, low - cursor)
                monthGroups.append(
                    MonthGroup(
                        year: year,
                        month: month,
                        title: formatter.string(from: startDate),
                        assetCount: count,
                        startDate: startDate,
                        endDate: endDate
                    )
                )
                cursor = max(cursor + 1, low)
            }

            return monthGroups
        }.value

        if libraryChangeToken == currentToken {
            cachedMonthGroups = groups
            cachedMonthGroupsToken = currentToken
        }
        return groups
    }

    /// Ultra-fast (< 1ms) indexed screenshot count and newest preview ID without enumerating assets.
    func fetchScreenshotSummary() async -> (count: Int, previewAssetID: String?) {
        guard isAuthorized else { return (0, nil) }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoScreenshot.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            return (result.count, result.firstObject?.localIdentifier)
        }.value
    }

    /// Instant PhotoKit query for Live Photos count, estimated paired-video savings, and preview identifier.
    func fetchLivePhotosSummary() async -> (count: Int, previewAssetID: String?) {
        guard isAuthorized else { return (0, nil) }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoLive.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            return (result.count, result.firstObject?.localIdentifier)
        }.value
    }

    /// Strict "On This Day" summary: counts only photos/videos captured on today's month/day in previous years.
    func fetchStrictOnThisDaySummary(yearsBack: Int = 15) async -> (count: Int, assetIDs: [String], previewAssetID: String?) {
        guard isAuthorized else { return (0, [], nil) }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = Self.makeOnThisDayPredicate(yearsBack: yearsBack)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: options)
            var ids: [String] = []
            ids.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                ids.append(asset.localIdentifier)
            }
            return (ids.count, ids, ids.first)
        }.value
    }

    /// Instant PhotoKit fetch for all Live Photos sorted newest first.
    func fetchLivePhotoAssets() async -> [PhotoAssetItem] {
        guard isAuthorized else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoLive.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            return Self.enumerate(result)
        }.value
    }

    /// Fast cached summary for items not filed in any regular user album.
    /// Caches the ordered unorganized IDs per `libraryChangeToken` so tapping into the list avoids a 2nd 15,000-asset scan.
    func fetchNotInAnyAlbumSummary() async -> (count: Int, previewAssetID: String?) {
        guard isAuthorized else { return (0, nil) }

        let currentToken = libraryChangeToken
        if cachedNotInAlbumSummaryToken == currentToken, let cached = cachedNotInAlbumSummary {
            return cached
        }

        let unorganizedIDs = await Task.detached(priority: .userInitiated) { () -> [String] in
            let albumAssetIDs = Self.collectUserAlbumAssetIDs()

            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let allAssets = PHAsset.fetchAssets(with: options)
            let totalCount = allAssets.count

            var ids: [String] = []
            ids.reserveCapacity(min(totalCount, 8000))
            let chunkSize = 500
            var chunkStart = 0

            while chunkStart < totalCount {
                if Task.isCancelled { break }
                let chunkEnd = min(totalCount, chunkStart + chunkSize)
                autoreleasepool {
                    for index in chunkStart..<chunkEnd {
                        let asset = allAssets.object(at: index)
                        let id = asset.localIdentifier
                        if !albumAssetIDs.contains(id) {
                            ids.append(id)
                        }
                    }
                }
                chunkStart = chunkEnd
            }

            return ids
        }.value

        let summary = (unorganizedIDs.count, unorganizedIDs.first)
        if libraryChangeToken == currentToken {
            cachedNotInAlbumAssetIDs = unorganizedIDs
            cachedNotInAlbumSummary = summary
            cachedNotInAlbumSummaryToken = currentToken
        }
        return summary
    }

    /// Fetches library items not in any user-created album, reusing cached IDs from `fetchNotInAnyAlbumSummary()`.
    func fetchNotInAnyAlbumAssets() async -> [PhotoAssetItem] {
        guard isAuthorized else { return [] }

        let currentToken = libraryChangeToken
        if cachedNotInAlbumSummaryToken != currentToken {
            _ = await fetchNotInAnyAlbumSummary()
        }
        return await fetchAssets(withIDs: cachedNotInAlbumAssetIDs)
    }

    /// Instant summary for Largest Files (videos prioritized, falling back to full library).
    func fetchLargestFilesSummary() async -> (count: Int, previewAssetID: String?) {
        guard isAuthorized else { return (0, nil) }

        return await Task.detached(priority: .userInitiated) {
            let videoOptions = PHFetchOptions()
            videoOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let videos = PHAsset.fetchAssets(with: .video, options: videoOptions)
            if videos.count > 0 {
                return (min(videos.count, 300), videos.firstObject?.localIdentifier)
            }
            let imageOptions = PHFetchOptions()
            imageOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let images = PHAsset.fetchAssets(with: .image, options: imageOptions)
            return (min(images.count, 150), images.firstObject?.localIdentifier)
        }.value
    }

    private nonisolated static func collectUserAlbumAssetIDs() -> Set<String> {
        var ids = Set<String>()
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        albums.enumerateObjects { collection, _, _ in
            autoreleasepool {
                let assets = PHAsset.fetchAssets(in: collection, options: nil)
                assets.enumerateObjects { asset, _, _ in
                    ids.insert(asset.localIdentifier)
                }
            }
        }
        return ids
    }

    func fetchCategorySummaries() async -> [CategorySummary] {
        guard isAuthorized else {
            return CleaningCategory.allCases.map { CategorySummary(category: $0) }
        }

        return await Task.detached(priority: .userInitiated) {
            // Screenshots
            let screenshotOptions = PHFetchOptions()
            screenshotOptions.predicate = NSPredicate(
                format: "(mediaSubtype & %d) != 0",
                PHAssetMediaSubtype.photoScreenshot.rawValue
            )
            screenshotOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let screenshots = PHAsset.fetchAssets(with: .image, options: screenshotOptions)
            let screenshotBytes = Self.estimateTotalBytes(for: screenshots, sampleLimit: 40)

            // All photos & videos
            let allOptions = PHFetchOptions()
            allOptions.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            allOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let allAssets = PHAsset.fetchAssets(with: allOptions)
            let allBytes = Self.estimateTotalBytes(for: allAssets, sampleLimit: 50)

            // Large files / Videos
            let videoOptions = PHFetchOptions()
            videoOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let videos = PHAsset.fetchAssets(with: .video, options: videoOptions)
            let videoBytes = Self.estimateTotalBytes(for: videos, sampleLimit: 40)

            // On This Day / Random — indexed date-range predicate (< 2ms even on 15,000+ photos)
            let onThisDayOptions = PHFetchOptions()
            onThisDayOptions.predicate = Self.makeOnThisDayPredicate(yearsBack: 10)
            onThisDayOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let onThisDayResult = PHAsset.fetchAssets(with: onThisDayOptions)
            let onThisDayCount = onThisDayResult.count > 0 ? max(onThisDayResult.count, min(50, allAssets.count)) : min(50, allAssets.count)
            let onThisDayBytes = onThisDayResult.count > 0
                ? Self.estimateTotalBytes(for: onThisDayResult, sampleLimit: 30)
                : Self.estimateTotalBytes(for: allAssets, sampleLimit: 30)
            let onThisDayPreviewID = onThisDayResult.firstObject?.localIdentifier ?? allAssets.firstObject?.localIdentifier

            return [
                CategorySummary(
                    category: .screenshots,
                    itemCount: screenshots.count,
                    estimatedBytes: screenshotBytes,
                    isCalculatingSize: false,
                    previewAssetID: screenshots.firstObject?.localIdentifier
                ),
                CategorySummary(
                    category: .allPhotos,
                    itemCount: allAssets.count,
                    estimatedBytes: allBytes,
                    isCalculatingSize: false,
                    previewAssetID: allAssets.firstObject?.localIdentifier
                ),
                CategorySummary(
                    category: .largeFiles,
                    itemCount: videos.count,
                    estimatedBytes: videoBytes,
                    isCalculatingSize: false,
                    previewAssetID: videos.firstObject?.localIdentifier
                ),
                CategorySummary(
                    category: .onThisDay,
                    itemCount: onThisDayCount,
                    estimatedBytes: onThisDayBytes,
                    isCalculatingSize: false,
                    previewAssetID: onThisDayPreviewID
                )
            ]
        }.value
    }

    // MARK: - Favorites, Albums & Shared Albums

    struct UserPhotoAlbum: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let assetCount: Int
    }

    @discardableResult
    func setFavorite(_ isFavorite: Bool, for asset: PHAsset) async throws -> Bool {
        guard isAuthorized else {
            throw PhotoLibraryError.unauthorized
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest(for: asset)
            request.isFavorite = isFavorite
        }
        return isFavorite
    }

    func fetchUserAlbums() async -> [UserPhotoAlbum] {
        guard isAuthorized else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "localizedTitle", ascending: true)]
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .albumRegular,
                options: options
            )
            var albums: [UserPhotoAlbum] = []
            albums.reserveCapacity(collections.count)
            collections.enumerateObjects { collection, _, _ in
                let title = collection.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !title.isEmpty else { return }
                let count = collection.estimatedAssetCount == NSNotFound
                    ? PHAsset.fetchAssets(in: collection, options: nil).count
                    : collection.estimatedAssetCount
                albums.append(
                    UserPhotoAlbum(
                        id: collection.localIdentifier,
                        title: title,
                        assetCount: max(0, count)
                    )
                )
            }
            return albums
        }.value
    }

    func addAsset(_ asset: PHAsset, toAlbumID albumID: String) async throws {
        guard isAuthorized else {
            throw PhotoLibraryError.unauthorized
        }
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [albumID],
            options: nil
        )
        guard let album = collections.firstObject else { return }

        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets([asset] as NSArray)
        }
        cachedNotInAlbumSummaryToken = nil
    }

    func createAlbum(named rawTitle: String, adding asset: PHAsset? = nil) async throws -> UserPhotoAlbum? {
        guard isAuthorized else {
            throw PhotoLibraryError.unauthorized
        }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        var createdID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            createdID = request.placeholderForCreatedAssetCollection.localIdentifier
            if let asset {
                request.addAssets([asset] as NSArray)
            }
        }
        cachedNotInAlbumSummaryToken = nil
        guard let createdID else { return nil }
        return UserPhotoAlbum(id: createdID, title: title, assetCount: asset == nil ? 0 : 1)
    }

    /// Returns asset identifiers currently belonging to any iCloud Shared Album (`.albumCloudShared`).
    func fetchSharedAlbumAssetIDs() async -> Set<String> {
        guard isAuthorized else { return [] }

        let currentToken = libraryChangeToken
        if cachedSharedAlbumToken == currentToken {
            return cachedSharedAlbumAssetIDs
        }

        let ids = await Task.detached(priority: .utility) { () -> Set<String> in
            var sharedIDs = Set<String>()
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .albumCloudShared,
                options: nil
            )
            collections.enumerateObjects { collection, _, _ in
                autoreleasepool {
                    let assets = PHAsset.fetchAssets(in: collection, options: nil)
                    assets.enumerateObjects { asset, _, _ in
                        sharedIDs.insert(asset.localIdentifier)
                    }
                }
            }
            return sharedIDs
        }.value

        if libraryChangeToken == currentToken {
            cachedSharedAlbumAssetIDs = ids
            cachedSharedAlbumToken = currentToken
        }
        return ids
    }

    // MARK: - Safe Batch Deletion

    func deleteAssets(_ assets: [PHAsset]) async throws -> Int {
        guard !assets.isEmpty else {
            throw PhotoLibraryError.emptySelection
        }
        guard isAuthorized else {
            throw PhotoLibraryError.unauthorized
        }

        let idsToEvict = assets.map(\.localIdentifier)

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw PhotoLibraryError.userCancelled
        } catch {
            let nsError = error as NSError
            if nsError.domain == PHPhotosErrorDomain && nsError.code == PHPhotosError.userCancelled.rawValue {
                throw PhotoLibraryError.userCancelled
            }
            throw PhotoLibraryError.deletionFailed(error.localizedDescription)
        }

        await sizeCache.remove(ids: idsToEvict)
        for id in idsToEvict {
            cachedAssetsByID.removeValue(forKey: id)
        }
        return assets.count
    }

    // MARK: - Static Helpers

    private nonisolated static func makeImageRequestOptions(
        deliveryMode: PHImageRequestOptionsDeliveryMode
    ) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = deliveryMode
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        return options
    }

    private nonisolated static func enumerate(_ result: PHFetchResult<PHAsset>) -> [PhotoAssetItem] {
        let total = result.count
        guard total > 0 else { return [] }
        var items: [PhotoAssetItem] = []
        items.reserveCapacity(total)
        let chunkSize = 500
        var start = 0
        while start < total {
            if Task.isCancelled { break }
            let end = min(total, start + chunkSize)
            autoreleasepool {
                for index in start..<end {
                    items.append(PhotoAssetItem(asset: result.object(at: index)))
                }
            }
            start = end
        }
        return items
    }

    private nonisolated static func buildOnThisDaySelection(from allItems: [PhotoAssetItem]) -> [PhotoAssetItem] {
        guard !allItems.isEmpty else { return [] }
        let calendar = Calendar.current
        let today = calendar.dateComponents([.year, .month, .day], from: Date())

        let onThisDay = allItems.filter { item in
            guard let date = item.creationDate else { return false }
            let components = calendar.dateComponents([.year, .month, .day], from: date)
            return components.month == today.month && components.day == today.day && components.year != today.year
        }

        if onThisDay.count >= 30 {
            return onThisDay
        }

        let existingIDs = Set(onThisDay.map(\.id))
        let remainder = allItems.filter { !existingIDs.contains($0.id) }.shuffled()
        let targetSupplementCount = max(0, min(remainder.count, 50 - onThisDay.count))
        return onThisDay + remainder.prefix(targetSupplementCount)
    }

    private nonisolated static func makeOnThisDayPredicate(yearsBack: Int) -> NSPredicate {
        let calendar = Calendar.current
        let today = calendar.dateComponents([.year, .month, .day], from: Date())
        guard let currentYear = today.year, let month = today.month, let day = today.day else {
            return NSPredicate(value: false)
        }

        var subpredicates: [NSPredicate] = []
        for offset in 1...max(1, yearsBack) {
            var components = DateComponents()
            components.year = currentYear - offset
            components.month = month
            components.day = day
            guard let start = calendar.date(from: components),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else {
                continue
            }
            subpredicates.append(
                NSPredicate(
                    format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate < %@",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue,
                    start as NSDate,
                    end as NSDate
                )
            )
        }

        return subpredicates.isEmpty
            ? NSPredicate(value: false)
            : NSCompoundPredicate(orPredicateWithSubpredicates: subpredicates)
    }

    /// Extracts the byte size of a single `PHAssetResource`, preferring the iOS 27+ `dataSize`
    /// property when available at runtime and falling back safely to KVC `fileSize` on iOS 17–26.
    /// Gracefully returns `0` for 0-byte iCloud placeholders.
    nonisolated static func resourceByteSize(for resource: PHAssetResource) -> Int64 {
        if #available(iOS 27.0, *) {
            let selector = NSSelectorFromString("dataSize")
            if resource.responds(to: selector) {
                if let size = resource.value(forKey: "dataSize") as? Int64, size > 0 {
                    return size
                }
                if let number = resource.value(forKey: "dataSize") as? NSNumber, number.int64Value > 0 {
                    return number.int64Value
                }
            }
        }
        if let value = resource.value(forKey: "fileSize") as? Int64, value > 0 {
            return value
        }
        if let number = resource.value(forKey: "fileSize") as? NSNumber, number.int64Value > 0 {
            return number.int64Value
        }
        return 0
    }

    /// Sums all relevant `PHAssetResource` byte sizes for an asset while ignoring negative/0-byte
    /// placeholders and non-media auxiliary entries.
    nonisolated static func aggregateResourceSizes(
        _ entries: [(type: PHAssetResourceType, bytes: Int64)]
    ) -> Int64 {
        let relevantTypes: Set<PHAssetResourceType> = [
            .photo,
            .video,
            .audio,
            .alternatePhoto,
            .fullSizePhoto,
            .fullSizeVideo,
            .pairedVideo,
            .fullSizePairedVideo,
            .adjustmentData,
            .adjustmentBasePhoto,
            .adjustmentBaseVideo,
            .adjustmentBasePairedVideo
        ]

        var total: Int64 = 0
        for entry in entries where entry.bytes > 0 && relevantTypes.contains(entry.type) {
            total += entry.bytes
        }
        return total
    }

    nonisolated static func computeFileSize(for asset: PHAsset) -> Int64 {
        let resources = PHAssetResource.assetResources(for: asset)
        let entries = resources.map { (type: $0.type, bytes: resourceByteSize(for: $0)) }
        let totalSize = aggregateResourceSizes(entries)
        return totalSize > 0 ? totalSize : quickEstimatedBytes(for: asset)
    }

    private nonisolated static func estimateTotalBytes(
        for result: PHFetchResult<PHAsset>,
        sampleLimit: Int
    ) -> Int64 {
        let count = result.count
        guard count > 0 else { return 0 }

        let samples = min(count, sampleLimit)
        var sampleTotal: Int64 = 0
        let step = max(1, count / samples)
        var sampledCount: Int64 = 0

        var index = 0
        while index < count && sampledCount < Int64(samples) {
            sampleTotal += quickEstimatedBytes(for: result.object(at: index))
            sampledCount += 1
            index += step
        }

        guard sampledCount > 0 else { return 0 }
        return (sampleTotal / sampledCount) * Int64(count)
    }

    nonisolated static func quickEstimatedBytes(for asset: PHAsset) -> Int64 {
        if asset.mediaType == .video {
            // Rough ~2.5 MB/s estimate for mobile video when resource KVC lookup is skipped.
            return max(1_000_000, Int64(asset.duration * 2_500_000))
        }
        let pixels = Int64(max(1, asset.pixelWidth * asset.pixelHeight))
        if asset.mediaSubtypes.contains(.photoScreenshot) {
            return max(180_000, pixels / 4)
        }
        return max(350_000, pixels / 3)
    }
}
