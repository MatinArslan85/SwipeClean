import Foundation
import Observation
import Photos

/// Coordinates category summaries, On This Day habit card, Live Photo savings card,
/// preview assets, month buckets, and device storage for the Clean Hub.
@Observable
@MainActor
final class HomeViewModel {
    private(set) var summaries: [CategorySummary] = CleaningCategory.allCases.map {
        CategorySummary(category: $0)
    }
    private(set) var previewAssets: [CleaningCategory: PHAsset] = [:]
    private(set) var monthGroups: [MonthGroup] = []
    private(set) var deviceStorage: (usedBytes: Int64, totalBytes: Int64) = (0, 0)
    private(set) var duplicatePreviewAsset: PHAsset?
    private(set) var blurryPreviewAsset: PHAsset?

    // Mərhələ 6 — On This Day habit loop
    private(set) var onThisDayAssetIDs: [String] = []
    private(set) var onThisDayPreviewAsset: PHAsset?

    // Mərhələ 7 — Batch Live Photo → Still converter summary
    private(set) var livePhotosCount = 0
    private(set) var livePhotosEstimatedSavingsBytes: Int64 = 0
    private(set) var livePhotosPreviewAsset: PHAsset?

    private(set) var isLoading = false

    func summary(for category: CleaningCategory) -> CategorySummary {
        summaries.first(where: { $0.category == category }) ?? CategorySummary(category: category)
    }

    var storageFraction: Double {
        guard deviceStorage.totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(deviceStorage.usedBytes) / Double(deviceStorage.totalBytes)))
    }

    func load(
        using manager: PhotoLibraryManager,
        smartListsStore: SmartListsStore,
        statsStore: StatsStore? = nil
    ) async {
        guard manager.isAuthorized else { return }
        isLoading = true

        deviceStorage = manager.fetchDeviceStorageInfo()

        async let fetchedSummaries = manager.fetchCategorySummaries()
        async let fetchedMonths = manager.fetchMonthGroups()
        async let fetchedOnThisDay = manager.fetchStrictOnThisDaySummary()
        async let fetchedLiveSavings = LivePhotoConverterService.fetchLivePhotosSavingsSummary()

        let (summaryResults, monthResults, onThisDayResult, liveSavingsResult) = await (
            fetchedSummaries,
            fetchedMonths,
            fetchedOnThisDay,
            fetchedLiveSavings
        )

        summaries = summaryResults
        monthGroups = monthResults
        onThisDayAssetIDs = onThisDayResult.assetIDs
        livePhotosCount = liveSavingsResult.count
        livePhotosEstimatedSavingsBytes = liveSavingsResult.estimatedSavingsBytes

        if let statsStore {
            SharedWidgetStatsBridge.save(
                WidgetSummaryStats(
                    onThisDayCount: onThisDayResult.count,
                    currentStreakDays: statsStore.stats.currentStreakDays,
                    totalBytesFreed: statsStore.stats.totalBytesFreed,
                    updatedAt: Date()
                )
            )
        }

        var uniqueIDs = Set<String>()
        let categoryPairs: [(CleaningCategory, String)] = summaryResults.compactMap { summary in
            guard let id = summary.previewAssetID else { return nil }
            uniqueIDs.insert(id)
            return (summary.category, id)
        }

        let dupID = smartListsStore.scanSnapshot.duplicateGroups.first?.bestAssetID
        if let dupID { uniqueIDs.insert(dupID) }

        let blurryID = smartListsStore.scanSnapshot.blurryAssetIDs.first
        if let blurryID { uniqueIDs.insert(blurryID) }

        if let otdID = onThisDayResult.previewAssetID { uniqueIDs.insert(otdID) }
        if let liveID = liveSavingsResult.previewAssetID { uniqueIDs.insert(liveID) }

        if !uniqueIDs.isEmpty {
            let resolvedByID = await manager.fetchPHAssets(withIDs: Array(uniqueIDs))
            var resolvedByCategory: [CleaningCategory: PHAsset] = [:]
            for (category, id) in categoryPairs {
                if let asset = resolvedByID[id] {
                    resolvedByCategory[category] = asset
                }
            }
            previewAssets = resolvedByCategory
            duplicatePreviewAsset = dupID.flatMap { resolvedByID[$0] }
            blurryPreviewAsset = blurryID.flatMap { resolvedByID[$0] }
            onThisDayPreviewAsset = onThisDayResult.previewAssetID.flatMap { resolvedByID[$0] }
            livePhotosPreviewAsset = liveSavingsResult.previewAssetID.flatMap { resolvedByID[$0] }
        } else {
            previewAssets = [:]
            duplicatePreviewAsset = nil
            blurryPreviewAsset = nil
            onThisDayPreviewAsset = nil
            livePhotosPreviewAsset = nil
        }

        isLoading = false
    }

    func refreshScanPreviews(
        using manager: PhotoLibraryManager,
        smartListsStore: SmartListsStore
    ) async {
        let dupID = smartListsStore.scanSnapshot.duplicateGroups.first?.bestAssetID
        let blurryID = smartListsStore.scanSnapshot.blurryAssetIDs.first
        let ids = [dupID, blurryID].compactMap { $0 }
        guard !ids.isEmpty else {
            duplicatePreviewAsset = nil
            blurryPreviewAsset = nil
            return
        }
        let resolved = await manager.fetchPHAssets(withIDs: ids)
        duplicatePreviewAsset = dupID.flatMap { resolved[$0] }
        blurryPreviewAsset = blurryID.flatMap { resolved[$0] }
    }
}
