import Foundation
import Observation
import Photos

/// Shared review bin holding items queued for safe, single-prompt batch deletion.
/// Uses O(1) membership lookups, O(1) running `totalBytes`, and single-transaction batch mutations
/// so queueing thousands of items never stalls `@MainActor`.
@Observable
@MainActor
final class TrashQueueStore {
    private(set) var items: [PhotoAssetItem] = []
    private(set) var itemSizes: [String: Int64] = [:]
    private(set) var totalBytes: Int64 = 0
    private(set) var isDeleting = false
    var lastErrorMessage: String?
    var latestSummary: DeletionSummary?

    @ObservationIgnored private var itemIDSet: Set<String> = []

    init() {}

    var count: Int {
        items.count
    }

    var isEmpty: Bool {
        items.isEmpty
    }

    func contains(_ id: String) -> Bool {
        itemIDSet.contains(id)
    }

    func size(for id: String) -> Int64? {
        itemSizes[id]
    }

    func enqueue(_ item: PhotoAssetItem, sizeBytes: Int64? = nil) {
        let newSize = (sizeBytes ?? item.fileSizeBytes).map { max(0, $0) }
        if itemIDSet.insert(item.id).inserted {
            items.append(item)
            if let newSize {
                itemSizes[item.id] = newSize
                totalBytes += newSize
            }
        } else if let newSize {
            let previous = itemSizes[item.id] ?? item.fileSizeBytes ?? 0
            itemSizes[item.id] = newSize
            totalBytes = max(0, totalBytes - max(0, previous) + newSize)
        }
    }

    /// Single-transaction O(K) batch enqueue preventing O(N^2) `@Observable` storms.
    func enqueue(items newItems: [PhotoAssetItem], sizes: [String: Int64] = [:]) {
        guard !newItems.isEmpty else { return }

        var addedItems: [PhotoAssetItem] = []
        addedItems.reserveCapacity(newItems.count)
        var updatedSizes = itemSizes
        var runningTotal = totalBytes

        for item in newItems {
            let resolved = (sizes[item.id] ?? item.fileSizeBytes).map { max(0, $0) }
            if itemIDSet.insert(item.id).inserted {
                addedItems.append(item)
                if let resolved {
                    updatedSizes[item.id] = resolved
                    runningTotal += resolved
                }
            } else if let resolved {
                let previous = updatedSizes[item.id] ?? item.fileSizeBytes ?? 0
                updatedSizes[item.id] = resolved
                runningTotal = max(0, runningTotal - max(0, previous) + resolved)
            }
        }

        if !addedItems.isEmpty {
            items.append(contentsOf: addedItems)
        }
        itemSizes = updatedSizes
        totalBytes = runningTotal
    }

    func restore(id: String) {
        guard itemIDSet.remove(id) != nil else { return }
        if let index = items.firstIndex(where: { $0.id == id }) {
            let item = items.remove(at: index)
            let removedBytes = max(0, itemSizes.removeValue(forKey: id) ?? item.fileSizeBytes ?? 0)
            totalBytes = max(0, totalBytes - removedBytes)
        } else {
            itemSizes.removeValue(forKey: id)
        }
    }

    func restoreAll() {
        items.removeAll()
        itemIDSet.removeAll()
        itemSizes.removeAll()
        totalBytes = 0
    }

    func updateSize(_ bytes: Int64, for id: String) {
        let clamped = max(0, bytes)
        let previous = itemSizes[id] ?? 0
        itemSizes[id] = clamped
        if itemIDSet.contains(id) {
            totalBytes = max(0, totalBytes - max(0, previous) + clamped)
        }
    }

    /// Single-transaction batch size update avoiding N sequential `@Observable` invalidations.
    func updateSizes(_ resolved: [String: Int64]) {
        guard !resolved.isEmpty else { return }
        var updatedSizes = itemSizes
        var runningTotal = totalBytes

        for (id, rawBytes) in resolved {
            let clamped = max(0, rawBytes)
            let previous = updatedSizes[id] ?? 0
            updatedSizes[id] = clamped
            if itemIDSet.contains(id) {
                runningTotal = max(0, runningTotal - max(0, previous) + clamped)
            }
        }

        itemSizes = updatedSizes
        totalBytes = runningTotal
    }

    /// Result of reconciling queued identifiers against the live Photo Library.
    struct ReconciliationResult: Equatable, Sendable {
        let prunedCount: Int
        let prunedPhotosCount: Int
        let prunedVideosCount: Int
        let remainingCount: Int
        let prunedBytes: Int64
        let prunedPhotoBytes: Int64
        let prunedVideoBytes: Int64

        init(
            prunedCount: Int,
            prunedPhotosCount: Int? = nil,
            prunedVideosCount: Int = 0,
            remainingCount: Int,
            prunedBytes: Int64,
            prunedPhotoBytes: Int64? = nil,
            prunedVideoBytes: Int64 = 0
        ) {
            self.prunedCount = prunedCount
            self.prunedVideosCount = prunedVideosCount
            self.prunedPhotosCount = prunedPhotosCount ?? max(0, prunedCount - prunedVideosCount)
            self.remainingCount = remainingCount
            self.prunedBytes = prunedBytes
            self.prunedVideoBytes = prunedVideoBytes
            self.prunedPhotoBytes = prunedPhotoBytes ?? max(0, prunedBytes - prunedVideoBytes)
        }
    }

    /// Verifies queued identifiers against Apple Photos and silently prunes any items
    /// that were already deleted externally or via iCloud sync.
    @discardableResult
    func reconcile(
        existingIDsResolver: (([String]) async -> Set<String>)? = nil
    ) async -> ReconciliationResult {
        guard !items.isEmpty else {
            return ReconciliationResult(prunedCount: 0, remainingCount: 0, prunedBytes: 0)
        }

        let currentIDs = items.map(\.id)
        let survivingIDs: Set<String>
        if let existingIDsResolver {
            survivingIDs = await existingIDsResolver(currentIDs)
        } else {
            survivingIDs = await Self.fetchExistingAssetIDs(for: currentIDs)
        }

        var prunedCount = 0
        var prunedPhotos = 0
        var prunedVideos = 0
        var prunedBytes: Int64 = 0
        var prunedPhotoBytes: Int64 = 0
        var prunedVideoBytes: Int64 = 0
        var survivingItems: [PhotoAssetItem] = []
        survivingItems.reserveCapacity(items.count)
        var newIDSet = Set<String>()
        newIDSet.reserveCapacity(items.count)
        var newSizes = itemSizes
        var newTotal: Int64 = 0

        for item in items {
            if survivingIDs.contains(item.id) {
                survivingItems.append(item)
                newIDSet.insert(item.id)
                newTotal += max(0, newSizes[item.id] ?? item.fileSizeBytes ?? 0)
            } else {
                let itemBytes = max(0, newSizes.removeValue(forKey: item.id) ?? item.fileSizeBytes ?? 0)
                prunedCount += 1
                prunedBytes += itemBytes
                if item.isVideo {
                    prunedVideos += 1
                    prunedVideoBytes += itemBytes
                } else {
                    prunedPhotos += 1
                    prunedPhotoBytes += itemBytes
                }
            }
        }

        if prunedCount > 0 {
            items = survivingItems
            itemIDSet = newIDSet
            itemSizes = newSizes
            totalBytes = newTotal
        }
        return ReconciliationResult(
            prunedCount: prunedCount,
            prunedPhotosCount: prunedPhotos,
            prunedVideosCount: prunedVideos,
            remainingCount: survivingItems.count,
            prunedBytes: prunedBytes,
            prunedPhotoBytes: prunedPhotoBytes,
            prunedVideoBytes: prunedVideoBytes
        )
    }

    func deleteAll(
        using photoLibraryManager: PhotoLibraryManager,
        statsStore: StatsStore,
        smartListsStore: SmartListsStore?,
        hapticManager: HapticFeedbackProviding,
        reviewedCount: Int = 0,
        categoryTitle: String = "Trash Queue",
        existingIDsResolver: (([String]) async -> Set<String>)? = nil
    ) async -> DeletionSummary? {
        guard !items.isEmpty, !isDeleting else { return nil }

        isDeleting = true
        lastErrorMessage = nil
        defer { isDeleting = false }

        let previousLifetime = statsStore.stats.totalBytesFreed
        let initialIDs = Set(items.map(\.id))
        let reconciliation = await reconcile(existingIDsResolver: existingIDsResolver)

        if items.isEmpty {
            if reconciliation.prunedCount > 0 {
                smartListsStore?.removeDeletedAssets(ids: initialIDs)
                statsStore.recordBatchDeletion(
                    photosCount: reconciliation.prunedPhotosCount,
                    videosCount: reconciliation.prunedVideosCount,
                    photoBytes: reconciliation.prunedPhotoBytes,
                    videoBytes: reconciliation.prunedVideoBytes
                )
                statsStore.recordSessionCompleted()
                hapticManager.batchDeleteSuccess()
            }
            let summary = DeletionSummary(
                deletedCount: reconciliation.prunedCount,
                photosDeletedCount: reconciliation.prunedPhotosCount,
                videosDeletedCount: reconciliation.prunedVideosCount,
                reviewedCount: max(reviewedCount, reconciliation.prunedCount),
                bytesFreedThisSession: reconciliation.prunedBytes,
                previousLifetimeBytesFreed: previousLifetime,
                lifetimeBytesFreed: statsStore.stats.totalBytesFreed,
                currentStreakDays: statsStore.stats.currentStreakDays,
                categoryTitle: categoryTitle
            )
            latestSummary = summary
            return summary
        }

        let targetItems = items

        // For small batches resolve exact resource sizes; for huge batches (> 80 missing)
        // use instant pixel/duration estimates so the native delete confirmation appears immediately.
        let missingSizeItems = targetItems.filter { itemSizes[$0.id] == nil }
        if !missingSizeItems.isEmpty {
            if missingSizeItems.count <= 80 {
                let resolved = await photoLibraryManager.resolveFileSizes(for: missingSizeItems)
                updateSizes(resolved)
            } else {
                var estimated: [String: Int64] = [:]
                estimated.reserveCapacity(missingSizeItems.count)
                for item in missingSizeItems {
                    estimated[item.id] = PhotoLibraryManager.quickEstimatedBytes(for: item.asset)
                }
                updateSizes(estimated)
            }
        }

        var targetPhotoCount = 0
        var targetVideoCount = 0
        var targetPhotoBytes: Int64 = 0
        var targetVideoBytes: Int64 = 0
        for item in targetItems {
            let itemBytes = max(0, itemSizes[item.id] ?? item.fileSizeBytes ?? 0)
            if item.isVideo {
                targetVideoCount += 1
                targetVideoBytes += itemBytes
            } else {
                targetPhotoCount += 1
                targetPhotoBytes += itemBytes
            }
        }

        let totalPhotosRemoved = targetPhotoCount + reconciliation.prunedPhotosCount
        let totalVideosRemoved = targetVideoCount + reconciliation.prunedVideosCount
        let totalPhotoBytes = targetPhotoBytes + reconciliation.prunedPhotoBytes
        let totalVideoBytes = targetVideoBytes + reconciliation.prunedVideoBytes
        let bytesFreed = totalPhotoBytes + totalVideoBytes

        do {
            let deletedCount = try await photoLibraryManager.deleteAssets(targetItems.map(\.asset))
            let totalRemovedCount = deletedCount + reconciliation.prunedCount
            let deletedIDs = initialIDs

            statsStore.recordBatchDeletion(
                photosCount: totalPhotosRemoved,
                videosCount: totalVideosRemoved,
                photoBytes: totalPhotoBytes,
                videoBytes: totalVideoBytes
            )
            statsStore.recordSessionCompleted()
            smartListsStore?.removeDeletedAssets(ids: deletedIDs)
            hapticManager.batchDeleteSuccess()

            var remainingItems: [PhotoAssetItem] = []
            var remainingIDSet = Set<String>()
            var remainingSizes = itemSizes
            var remainingTotal: Int64 = 0
            for item in items where !deletedIDs.contains(item.id) {
                remainingItems.append(item)
                remainingIDSet.insert(item.id)
                remainingTotal += max(0, remainingSizes[item.id] ?? item.fileSizeBytes ?? 0)
            }
            for id in deletedIDs {
                remainingSizes.removeValue(forKey: id)
            }
            items = remainingItems
            itemIDSet = remainingIDSet
            itemSizes = remainingSizes
            totalBytes = remainingTotal

            let summary = DeletionSummary(
                deletedCount: totalRemovedCount,
                photosDeletedCount: totalPhotosRemoved,
                videosDeletedCount: totalVideosRemoved,
                reviewedCount: max(reviewedCount, totalRemovedCount),
                bytesFreedThisSession: bytesFreed,
                previousLifetimeBytesFreed: previousLifetime,
                lifetimeBytesFreed: statsStore.stats.totalBytesFreed,
                currentStreakDays: statsStore.stats.currentStreakDays,
                categoryTitle: categoryTitle
            )
            latestSummary = summary
            return summary
        } catch PhotoLibraryError.userCancelled {
            return nil
        } catch {
            lastErrorMessage = error.localizedDescription
            hapticManager.error()
            return nil
        }
    }

    private nonisolated static func fetchExistingAssetIDs(for ids: [String]) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            var existing = Set<String>()
            let chunkSize = 500
            var start = 0
            while start < ids.count {
                let end = min(ids.count, start + chunkSize)
                let chunk = Array(ids[start..<end])
                autoreleasepool {
                    let result = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                    result.enumerateObjects { asset, _, _ in
                        existing.insert(asset.localIdentifier)
                    }
                }
                start = end
            }
            return existing
        }.value
    }
}
