import CoreGraphics
import Foundation
import Observation
import Photos

/// Coordinates asset loading, prefetch caching, swipe progression, Undo history,
/// shared Trash Queue integration, and per-month review tracking.
@Observable
@MainActor
final class SwipeDeckViewModel {
    private(set) var category: CleaningCategory
    private(set) var monthGroup: MonthGroup?
    private(set) var customAssetIDs: [String]?
    private(set) var preloadedItems: [PhotoAssetItem]?
    private(set) var customTitle: String?

    private(set) var state = DeckSessionState<PhotoAssetItem>()
    private(set) var isLoading = true
    var pendingProgrammaticSwipe: SwipeDecision?
    var isShowingTrashPreview = false
    private(set) var hasSwipedOnce = false
    private(set) var favoriteOverrides: [String: Bool] = [:]
    private(set) var userAlbums: [PhotoLibraryManager.UserPhotoAlbum] = []

    private let photoLibraryManager: PhotoLibraryManager
    private let statsStore: StatsStore
    private let trashQueueStore: TrashQueueStore
    private let smartListsStore: SmartListsStore
    private let hapticManager: HapticFeedbackProviding

    private var hasLoaded = false
    private let gregorianCalendar = Calendar(identifier: .gregorian)

    init(
        category: CleaningCategory,
        monthGroup: MonthGroup? = nil,
        customAssetIDs: [String]? = nil,
        preloadedItems: [PhotoAssetItem]? = nil,
        customTitle: String? = nil,
        photoLibraryManager: PhotoLibraryManager,
        statsStore: StatsStore,
        trashQueueStore: TrashQueueStore,
        smartListsStore: SmartListsStore,
        hapticManager: HapticFeedbackProviding
    ) {
        self.category = category
        self.monthGroup = monthGroup
        self.customAssetIDs = customAssetIDs
        self.preloadedItems = preloadedItems
        self.customTitle = customTitle
        self.photoLibraryManager = photoLibraryManager
        self.statsStore = statsStore
        self.trashQueueStore = trashQueueStore
        self.smartListsStore = smartListsStore
        self.hapticManager = hapticManager
    }

    var displayTitle: String {
        customTitle ?? monthGroup?.title ?? category.title
    }

    var sessionTitle: String {
        displayTitle
    }

    var currentItem: PhotoAssetItem? {
        state.currentItem
    }

    var nextItem: PhotoAssetItem? {
        state.nextItem
    }

    var queuedCount: Int {
        trashQueueStore.count
    }

    var queuedBytes: Int64 {
        trashQueueStore.totalBytes
    }

    func switchSource(
        category: CleaningCategory,
        monthGroup: MonthGroup? = nil,
        customAssetIDs: [String]? = nil,
        preloadedItems: [PhotoAssetItem]? = nil,
        customTitle: String? = nil,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFit
    ) async {
        photoLibraryManager.stopAllCaching()
        self.category = category
        self.monthGroup = monthGroup
        self.customAssetIDs = customAssetIDs
        self.preloadedItems = preloadedItems
        self.customTitle = customTitle
        self.pendingProgrammaticSwipe = nil
        self.hasLoaded = false

        await loadAssets(targetSize: targetSize, contentMode: contentMode)
    }

    func loadAssets(targetSize: CGSize, contentMode: PHImageContentMode = .aspectFit) async {
        guard !hasLoaded else { return }
        hasLoaded = true
        isLoading = true

        let fetchedItems: [PhotoAssetItem]
        if let preloadedItems {
            fetchedItems = preloadedItems
        } else if let customAssetIDs {
            fetchedItems = await photoLibraryManager.fetchAssets(withIDs: customAssetIDs)
        } else {
            fetchedItems = await photoLibraryManager.fetchAssets(for: category, monthGroup: monthGroup)
        }

        let items = fetchedItems.filter { !trashQueueStore.contains($0.id) }
        var initialSizes: [String: Int64] = [:]
        for item in items {
            if let size = item.fileSizeBytes ?? trashQueueStore.size(for: item.id) {
                initialSizes[item.id] = size
            }
        }

        state = DeckSessionState(items: items, itemSizes: initialSizes)
        isLoading = false

        guard !items.isEmpty else { return }

        let lookahead = DevicePerformanceProfile.deckCacheLookahead
        photoLibraryManager.updateCacheWindow(
            items: state.items,
            currentIndex: state.currentIndex,
            lookahead: lookahead,
            targetSize: targetSize,
            contentMode: contentMode
        )

        async let upcomingSizes: Void = resolveUpcomingFileSizes(startingAt: 0, count: lookahead)
        async let loadedAlbums = photoLibraryManager.fetchUserAlbums()
        _ = await upcomingSizes
        userAlbums = await loadedAlbums
    }

    func isFavorite(_ item: PhotoAssetItem) -> Bool {
        favoriteOverrides[item.id] ?? item.asset.isFavorite
    }

    @discardableResult
    func toggleFavoriteForCurrentItem() async -> Bool? {
        guard let item = currentItem else { return nil }
        let targetState = !isFavorite(item)
        favoriteOverrides[item.id] = targetState
        do {
            let applied = try await photoLibraryManager.setFavorite(targetState, for: item.asset)
            favoriteOverrides[item.id] = applied
            hapticManager.selectionChanged()
            return applied
        } catch {
            favoriteOverrides.removeValue(forKey: item.id)
            hapticManager.error()
            return nil
        }
    }

    func fileCurrentItem(into album: PhotoLibraryManager.UserPhotoAlbum) async -> Bool {
        guard let item = currentItem else { return false }
        do {
            try await photoLibraryManager.addAsset(item.asset, toAlbumID: album.id)
            hapticManager.selectionChanged()
            return true
        } catch {
            hapticManager.error()
            return false
        }
    }

    func createAlbumAndFileCurrentItem(named title: String) async -> PhotoLibraryManager.UserPhotoAlbum? {
        guard let item = currentItem else { return nil }
        do {
            let created = try await photoLibraryManager.createAlbum(named: title, adding: item.asset)
            if let created {
                userAlbums = await photoLibraryManager.fetchUserAlbums()
                hapticManager.selectionChanged()
            }
            return created
        } catch {
            hapticManager.error()
            return nil
        }
    }

    func triggerButtonSwipe(_ decision: SwipeDecision) {
        guard currentItem != nil, pendingProgrammaticSwipe == nil else { return }
        pendingProgrammaticSwipe = decision
    }

    func handleSwipe(
        _ decision: SwipeDecision,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFit
    ) {
        guard let swiped = state.commit(decision) else {
            pendingProgrammaticSwipe = nil
            return
        }

        hasSwipedOnce = true
        pendingProgrammaticSwipe = nil
        statsStore.recordReviewed(count: 1)

        if let creationDate = swiped.creationDate {
            let components = gregorianCalendar.dateComponents([.year, .month], from: creationDate)
            if let year = components.year, let month = components.month {
                smartListsStore.markReviewed(assetID: swiped.id, monthID: "\(year)-\(month)")
            }
        }

        if decision == .delete {
            let knownSize = state.size(for: swiped.id) ?? swiped.fileSizeBytes
            trashQueueStore.enqueue(swiped, sizeBytes: knownSize)
        } else if decision == .bookmark {
            smartListsStore.bookmarkAsset(swiped.id)
        }

        hapticManager.swipeCommitted(decision: decision)

        let lookahead = DevicePerformanceProfile.deckCacheLookahead
        photoLibraryManager.updateCacheWindow(
            items: state.items,
            currentIndex: state.currentIndex,
            lookahead: lookahead,
            targetSize: targetSize,
            contentMode: contentMode
        )

        Task { [weak self] in
            guard let self else { return }
            if decision == .delete && self.state.size(for: swiped.id) == nil {
                await self.ensureFileSizeLoaded(for: swiped)
            }
            await self.resolveUpcomingFileSizes(startingAt: self.state.currentIndex, count: lookahead)
        }
    }

    func undo(targetSize: CGSize, contentMode: PHImageContentMode = .aspectFit) {
        guard let undone = state.undo() else { return }
        if undone.decision == .delete {
            trashQueueStore.restore(id: undone.item.id)
        } else if undone.decision == .bookmark {
            smartListsStore.unbookmarkAsset(undone.item.id)
        }

        pendingProgrammaticSwipe = nil
        hapticManager.undo()

        photoLibraryManager.updateCacheWindow(
            items: state.items,
            currentIndex: state.currentIndex,
            lookahead: DevicePerformanceProfile.deckCacheLookahead,
            targetSize: targetSize,
            contentMode: contentMode
        )
    }

    func ensureFileSizeLoaded(for item: PhotoAssetItem) async {
        if let existing = state.size(for: item.id) {
            if trashQueueStore.contains(item.id), trashQueueStore.size(for: item.id) == nil {
                trashQueueStore.updateSize(existing, for: item.id)
            }
            return
        }

        let bytes = await photoLibraryManager.fileSize(for: item.asset)
        state.updateSize(bytes, for: item.id)
        if trashQueueStore.contains(item.id) {
            trashQueueStore.updateSize(bytes, for: item.id)
        }
    }

    func syncWithTrashQueue() {
        let missingFromSharedQueue = state.trashQueue
            .map(\.id)
            .filter { !trashQueueStore.contains($0) }

        for id in missingFromSharedQueue {
            state.restoreFromTrash(id: id)
        }
    }

    func cleanup() {
        photoLibraryManager.stopAllCaching()
    }

    // MARK: - Private

    private func resolveUpcomingFileSizes(startingAt index: Int, count: Int) async {
        let end = min(state.items.count, index + count)
        guard index < end else { return }

        let slice = Array(state.items[index..<end]).filter { state.size(for: $0.id) == nil }
        guard !slice.isEmpty else { return }

        let resolved = await photoLibraryManager.resolveFileSizes(for: slice)
        for (id, bytes) in resolved {
            state.updateSize(bytes, for: id)
            if trashQueueStore.contains(id) {
                trashQueueStore.updateSize(bytes, for: id)
            }
        }
    }
}
