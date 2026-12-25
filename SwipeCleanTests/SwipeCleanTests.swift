import CoreGraphics
import CoreLocation
import Photos
import SwiftUI
import XCTest
@testable import SwipeClean

@MainActor
final class SwipeCleanTests: XCTestCase {
    private var testSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        testSuiteName = "com.swipeclean.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: testSuiteName)
    }

    override func tearDown() {
        if let testSuiteName {
            testDefaults?.removePersistentDomain(forName: testSuiteName)
        }
        testDefaults = nil
        testSuiteName = nil
        super.tearDown()
    }

    // MARK: - Existing Core Tests

    func testByteFormatterFormatsZeroKilobytesMegabytesAndGigabytes() {
        XCTAssertEqual(ByteFormatter.string(from: 0), "0 MB")
        XCTAssertEqual(ByteFormatter.string(from: 0, zeroAsMB: false), "0 B")

        let kbString = ByteFormatter.string(from: 15_000)
        XCTAssertTrue(kbString.contains("KB"), "Expected KB formatting, got: \(kbString)")

        let mbString = ByteFormatter.string(from: 12_500_000)
        XCTAssertTrue(mbString.contains("MB"), "Expected MB formatting, got: \(mbString)")

        let gbString = ByteFormatter.string(from: 2_500_000_000)
        XCTAssertTrue(gbString.contains("GB"), "Expected GB formatting, got: \(gbString)")
    }

    func testStatsStorePersistsAcrossInstances() {
        let storageKey = "com.swipeclean.test.stats"
        let fixedDate = Date(timeIntervalSince1970: 1_766_500_000)

        let storeA = StatsStore(
            userDefaults: testDefaults,
            storageKey: storageKey,
            now: { fixedDate }
        )
        storeA.recordReviewed(count: 14)
        storeA.recordDeletion(count: 6, bytesFreed: 42_500_000)
        storeA.recordSessionCompleted()

        let storeB = StatsStore(
            userDefaults: testDefaults,
            storageKey: storageKey,
            now: { fixedDate }
        )

        XCTAssertEqual(storeB.stats.totalPhotosReviewed, 14)
        XCTAssertEqual(storeB.stats.totalPhotosDeleted, 6)
        XCTAssertEqual(storeB.stats.totalBytesFreed, 42_500_000)
        XCTAssertEqual(storeB.stats.sessionsCompleted, 1)
        XCTAssertEqual(storeB.stats.currentStreakDays, 1)
        XCTAssertEqual(storeB.stats.longestStreakDays, 1)
    }

    func testStatsStoreStreakIncrementsOnConsecutiveDaysAndResetsAfterGap() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 10))!
        let store = StatsStore(
            userDefaults: testDefaults,
            storageKey: "com.swipeclean.test.streak",
            calendar: calendar,
            now: { currentDate }
        )

        // Day 1
        store.recordReviewed(count: 1)
        XCTAssertEqual(store.stats.currentStreakDays, 1)
        XCTAssertEqual(store.stats.longestStreakDays, 1)

        // Same day should not increment streak
        currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 21))!
        store.recordDeletion(count: 2, bytesFreed: 1_000_000)
        XCTAssertEqual(store.stats.currentStreakDays, 1)

        // Consecutive day 2
        currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 9))!
        store.recordReviewed(count: 3)
        XCTAssertEqual(store.stats.currentStreakDays, 2)
        XCTAssertEqual(store.stats.longestStreakDays, 2)

        // Consecutive day 3
        currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 14))!
        store.recordSessionCompleted()
        XCTAssertEqual(store.stats.currentStreakDays, 3)
        XCTAssertEqual(store.stats.longestStreakDays, 3)

        // Gap of 2 days resets currentStreakDays while preserving longestStreakDays
        currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 10))!
        store.recordReviewed(count: 1)
        XCTAssertEqual(store.stats.currentStreakDays, 1)
        XCTAssertEqual(store.stats.longestStreakDays, 3)
    }

    func testCleaningCategoryMetadataAndOrder() {
        let categories = CleaningCategory.allCases
        XCTAssertEqual(categories, [.screenshots, .allPhotos, .largeFiles, .onThisDay])

        for category in categories {
            XCTAssertFalse(category.title.isEmpty)
            XCTAssertFalse(category.subtitle.isEmpty)
            XCTAssertFalse(category.systemImageName.isEmpty)
            XCTAssertEqual(category.id, category.rawValue)
        }
    }

    func testPhotoLibraryManagerRejectsEmptyDeletion() async {
        let manager = PhotoLibraryManager()

        do {
            _ = try await manager.deleteAssets([])
            XCTFail("Expected PhotoLibraryError.emptySelection to be thrown.")
        } catch let error as PhotoLibraryError {
            XCTAssertEqual(error, .emptySelection)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - DeckSessionState Tests

    private struct StubDeckItem: Identifiable, Equatable {
        let id: String
    }

    func testDeckSessionStateSwipeDeleteAndKeepUpdatesQueueAndBytes() {
        let items = [
            StubDeckItem(id: "a"),
            StubDeckItem(id: "b"),
            StubDeckItem(id: "c")
        ]
        var state = DeckSessionState(
            items: items,
            itemSizes: ["a": 2_000_000, "b": 5_000_000, "c": 3_500_000]
        )

        XCTAssertEqual(state.currentItem?.id, "a")
        XCTAssertEqual(state.nextItem?.id, "b")
        XCTAssertEqual(state.queuedCount, 0)
        XCTAssertEqual(state.queuedBytes, 0)
        XCTAssertFalse(state.canUndo)

        // Swipe left (delete) on "a"
        let first = state.commit(.delete)
        XCTAssertEqual(first?.id, "a")
        XCTAssertEqual(state.queuedCount, 1)
        XCTAssertEqual(state.queuedBytes, 2_000_000)
        XCTAssertEqual(state.currentItem?.id, "b")
        XCTAssertEqual(state.reviewedCount, 1)
        XCTAssertTrue(state.canUndo)

        // Swipe right (keep) on "b"
        let second = state.commit(.keep)
        XCTAssertEqual(second?.id, "b")
        XCTAssertEqual(state.queuedCount, 1)
        XCTAssertEqual(state.queuedBytes, 2_000_000)
        XCTAssertEqual(state.currentItem?.id, "c")

        // Swipe left (delete) on "c"
        let third = state.commit(.delete)
        XCTAssertEqual(third?.id, "c")
        XCTAssertEqual(state.queuedCount, 2)
        XCTAssertEqual(state.queuedBytes, 5_500_000)
        XCTAssertNil(state.currentItem)
        XCTAssertTrue(state.isFinished)
        XCTAssertEqual(state.progress, 1.0, accuracy: 0.0001)
    }

    func testDeckSessionStateUndoRevertsDeleteAndKeepAccurately() {
        let items = [
            StubDeckItem(id: "1"),
            StubDeckItem(id: "2")
        ]
        var state = DeckSessionState(
            items: items,
            itemSizes: ["1": 1_500_000, "2": 4_000_000]
        )

        state.commit(.delete)
        state.commit(.keep)
        XCTAssertTrue(state.isFinished)
        XCTAssertEqual(state.queuedCount, 1)
        XCTAssertEqual(state.queuedBytes, 1_500_000)

        // Undo keep ("2") -> trash queue should remain unchanged
        let undoneKeep = state.undo()
        XCTAssertEqual(undoneKeep?.item.id, "2")
        XCTAssertEqual(undoneKeep?.decision, .keep)
        XCTAssertEqual(state.currentItem?.id, "2")
        XCTAssertFalse(state.isFinished)
        XCTAssertEqual(state.queuedCount, 1)

        // Undo delete ("1") -> removed from trash queue
        let undoneDelete = state.undo()
        XCTAssertEqual(undoneDelete?.item.id, "1")
        XCTAssertEqual(undoneDelete?.decision, .delete)
        XCTAssertEqual(state.currentItem?.id, "1")
        XCTAssertEqual(state.queuedCount, 0)
        XCTAssertEqual(state.queuedBytes, 0)
        XCTAssertFalse(state.canUndo)
        XCTAssertNil(state.undo())
    }

    func testDeckSessionStateRestoreFromTrashRemovesOnlyTargetItem() {
        let items = [
            StubDeckItem(id: "x"),
            StubDeckItem(id: "y"),
            StubDeckItem(id: "z")
        ]
        var state = DeckSessionState(
            items: items,
            itemSizes: ["x": 1_000_000, "y": 2_000_000, "z": 3_000_000]
        )

        state.commit(.delete)
        state.commit(.delete)
        state.commit(.delete)
        XCTAssertEqual(state.queuedCount, 3)
        XCTAssertEqual(state.queuedBytes, 6_000_000)

        XCTAssertTrue(state.restoreFromTrash(id: "y"))
        XCTAssertFalse(state.restoreFromTrash(id: "missing"))
        XCTAssertEqual(state.trashQueue.map(\.id), ["x", "z"])
        XCTAssertEqual(state.queuedBytes, 4_000_000)

        state.removeDeleted(ids: ["x"])
        XCTAssertEqual(state.trashQueue.map(\.id), ["z"])
        XCTAssertEqual(state.queuedBytes, 3_000_000)
    }

    // MARK: - AppAppearance & AppearanceManager Tests

    func testAppAppearancePropertiesAndManagerPersistence() {
        XCTAssertEqual(AppAppearance.system.title, "System")
        XCTAssertNil(AppAppearance.system.colorScheme)
        XCTAssertEqual(AppAppearance.light.title, "Light")
        XCTAssertEqual(AppAppearance.light.colorScheme, .light)
        XCTAssertEqual(AppAppearance.dark.title, "Dark")
        XCTAssertEqual(AppAppearance.dark.colorScheme, .dark)

        let key = "com.swipeclean.test.appearance"
        let managerA = AppearanceManager(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(managerA.appearance, .system)

        managerA.appearance = .dark
        let managerB = AppearanceManager(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(managerB.appearance, .dark)

        managerB.appearance = .light
        let managerC = AppearanceManager(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(managerC.appearance, .light)
    }

    // MARK: - SmartCategoryModels & DuplicateGroup Tests

    func testDuplicateGroupDuplicateAssetIDsExcludesBestAsset() {
        let group = DuplicateGroup(
            id: "exact-best",
            isExact: true,
            bestAssetID: "asset-best",
            assetIDs: ["asset-best", "asset-dup-1", "asset-dup-2"],
            recoverableBytes: 8_400_000
        )

        XCTAssertEqual(group.duplicateAssetIDs, ["asset-dup-1", "asset-dup-2"])
        XCTAssertEqual(group.recoverableBytes, 8_400_000)
        XCTAssertTrue(group.isExact)
    }

    func testSmartListKindMetadata() {
        XCTAssertEqual(
            SmartListKind.allCases,
            [.receiptsAndChecks, .notInAnyAlbum, .largestFiles, .livePhotos, .blurryPhotos]
        )
        for kind in SmartListKind.allCases {
            XCTAssertEqual(kind.id, kind.rawValue)
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertFalse(kind.subtitle.isEmpty)
            XCTAssertFalse(kind.icon.isEmpty)
        }
        XCTAssertEqual(SmartListKind.receiptsAndChecks.title, "Receipts & Checks")
        XCTAssertEqual(SmartListKind.notInAnyAlbum.title, "Not in Any Album")
        XCTAssertEqual(SmartListKind.largestFiles.title, "Largest Files")
        XCTAssertEqual(SmartListKind.livePhotos.title, "Live Photos")
        XCTAssertEqual(SmartListKind.blurryPhotos.title, "Blurry Photos")
    }

    // MARK: - SmartListsStore Tests

    func testSmartListsStoreCustomListsCRUDAndPersistence() {
        let key = "com.swipeclean.test.smartlists.custom"
        let storeA = SmartListsStore(userDefaults: testDefaults, storageKey: key)

        let list = storeA.createCustomList(
            name: "  Travel Receipts  ",
            iconName: "airplane",
            initialAssetIDs: ["a1", "a2", "a1"]
        )
        XCTAssertEqual(list.name, "Travel Receipts")
        XCTAssertEqual(list.iconName, "airplane")
        XCTAssertEqual(list.assetIDs, ["a1", "a2"])

        storeA.addAsset("a2", toList: list.id)
        storeA.addAsset("a3", toList: list.id)
        XCTAssertEqual(storeA.customLists.first?.assetIDs, ["a1", "a2", "a3"])

        storeA.renameCustomList(id: list.id, newName: "Europe Trip")
        XCTAssertEqual(storeA.customLists.first?.name, "Europe Trip")

        storeA.removeAsset("a2", fromList: list.id)
        XCTAssertEqual(storeA.customLists.first?.assetIDs, ["a1", "a3"])

        // Verify persistence across instances
        let storeB = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(storeB.customLists.count, 1)
        XCTAssertEqual(storeB.customLists.first?.name, "Europe Trip")
        XCTAssertEqual(storeB.customLists.first?.assetIDs, ["a1", "a3"])

        storeB.deleteCustomList(id: list.id)
        XCTAssertTrue(storeB.customLists.isEmpty)
    }

    func testSmartListsStorePersonClusterRenameAndMonthProgress() {
        let key = "com.swipeclean.test.smartlists.people"
        let store = SmartListsStore(userDefaults: testDefaults, storageKey: key)

        let initialSnapshot = GalleryScanSnapshot(
            lastScannedAt: Date(),
            scannedAssetCount: 12,
            blurryAssetIDs: ["b1"],
            receiptsAssetIDs: ["r1", "r2"],
            documentsAssetIDs: ["d1"],
            portraitsAssetIDs: ["p1"],
            personClusters: [
                PersonCluster(id: "person-1", name: "Person 1", assetIDs: ["p1", "p2"]),
                PersonCluster(id: "special-selfies", name: "Selfies", assetIDs: ["p1"], isSpecialGroup: true)
            ],
            cleanableBytesEstimate: 4_000_000
        )

        store.updateScanSnapshot(initialSnapshot)
        XCTAssertEqual(store.assetIDs(for: .receiptsAndChecks), ["r1", "r2"])
        XCTAssertEqual(store.assetIDs(for: .notInAnyAlbum), [])
        XCTAssertEqual(store.assetIDs(for: .largestFiles), [])
        XCTAssertEqual(store.assetIDs(for: .livePhotos), [])
        XCTAssertEqual(store.assetIDs(for: .blurryPhotos), ["b1"])

        store.renamePersonCluster(id: "person-1", newName: "Leyla")
        XCTAssertEqual(store.scanSnapshot.personClusters.first?.name, "Leyla")

        // Subsequent re-scan preserves user-renamed cluster name
        store.updateScanSnapshot(initialSnapshot)
        XCTAssertEqual(store.scanSnapshot.personClusters.first?.name, "Leyla")

        // Month completion progress
        XCTAssertEqual(store.monthCompletionProgress(monthID: "2026-12", totalCount: 0), 0)
        store.markReviewed(assetID: "m1", monthID: "2026-12")
        store.markReviewed(assetID: "m1", monthID: "2026-12") // duplicate ignored
        store.markReviewed(assetID: "m2", monthID: "2026-12")
        XCTAssertEqual(store.monthCompletionProgress(monthID: "2026-12", totalCount: 4), 0.5, accuracy: 0.0001)
        XCTAssertEqual(store.monthCompletionProgress(monthID: "2026-12", totalCount: 1), 1.0, accuracy: 0.0001)
    }

    func testReceiptClassifierDetectsAzerbaijaniAndInternationalReceipts() {
        let birbankLines = [
            "Birbank",
            "Ödəniş uğurlu oldu",
            "Məbləğ: 45.50 AZN",
            "Komissiya: 0.00 AZN",
            "Qəbz № 847291"
        ]
        XCTAssertTrue(GalleryScannerService.classifyText(lines: birbankLines, isScreenshot: true).isReceipt)

        let posReceiptLines = [
            "BRAVO SUPERMARKET",
            "VÖEN: 1234567891",
            "Cəmi: 28,40 ₼",
            "ƏDV 18%: 4.33",
            "Nağdsız Visa"
        ]
        XCTAssertTrue(GalleryScannerService.classifyText(lines: posReceiptLines, isScreenshot: false).isReceipt)

        let woltLines = [
            "Wolt Order #44821",
            "Subtotal $18.50",
            "Delivery $2.00",
            "Total $20.50"
        ]
        XCTAssertTrue(GalleryScannerService.classifyText(lines: woltLines, isScreenshot: true).isReceipt)
    }

    func testReceiptClassifierRejectsTradingAndFitnessScreenshotsAndDetectsDocuments() {
        let tradingChartLines = [
            "LucidPro 25K",
            "BUY LIMIT 0.2",
            "28,252.00",
            "28,200.00",
            "Funded Account"
        ]
        let tradingResult = GalleryScannerService.classifyText(lines: tradingChartLines, isScreenshot: true)
        XCTAssertFalse(tradingResult.isReceipt)

        let fitnessLines = [
            "16'45\"",
            "Average Pace",
            "147",
            "Heart Rate",
            "128 Active Cal"
        ]
        XCTAssertFalse(GalleryScannerService.classifyText(lines: fitnessLines, isScreenshot: true).isReceipt)

        let docLines = [
            "Project Architecture Specification Document",
            "Section 1: Overview of system components and data flow",
            "Section 2: Authentication policies and device storage",
            "Section 3: Synchronization strategy across local clients",
            "Section 4: Error handling and retry semantics for queues",
            "Section 5: Release checklist and verification metrics"
        ]
        let docResult = GalleryScannerService.classifyText(lines: docLines, isScreenshot: false)
        XCTAssertFalse(docResult.isReceipt)
        XCTAssertTrue(docResult.isDocument)
    }

    func testSmartListsStoreMergePersonClustersCombinesAssetsAndRemovesSource() {
        let key = "com.swipeclean.test.smartlists.merge"
        let storeA = SmartListsStore(userDefaults: testDefaults, storageKey: key)

        let snapshot = GalleryScanSnapshot(
            lastScannedAt: Date(),
            scannedAssetCount: 20,
            personClusters: [
                PersonCluster(id: "special-all-people", name: "All People", assetIDs: ["a1", "a2", "a3"], isSpecialGroup: true),
                PersonCluster(id: "person-1", name: "Person 1", assetIDs: ["a1", "a2"]),
                PersonCluster(id: "person-2", name: "Person 2", assetIDs: ["a2", "a3", "a4"])
            ]
        )
        storeA.updateScanSnapshot(snapshot)
        storeA.renamePersonCluster(id: "person-1", newName: "Elvin")
        storeA.renamePersonCluster(id: "person-2", newName: "Elvin Alt")

        storeA.mergePersonClusters(sourceID: "person-2", into: "person-1")

        let remainingIDs = storeA.scanSnapshot.personClusters.map(\.id)
        XCTAssertEqual(remainingIDs, ["special-all-people", "person-1"])
        XCTAssertEqual(storeA.scanSnapshot.personClusters.last?.name, "Elvin")
        XCTAssertEqual(storeA.scanSnapshot.personClusters.last?.assetIDs, ["a1", "a2", "a3", "a4"])

        // Verify persistence across re-instantiation
        let storeB = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(storeB.scanSnapshot.personClusters.map(\.id), ["special-all-people", "person-1"])
        XCTAssertEqual(storeB.scanSnapshot.personClusters.last?.assetIDs, ["a1", "a2", "a3", "a4"])
    }

    func testSmartListsStoreRemoveDeletedAssetsPrunesAllCollections() {
        let key = "com.swipeclean.test.smartlists.prune"
        let store = SmartListsStore(userDefaults: testDefaults, storageKey: key)

        let snapshot = GalleryScanSnapshot(
            lastScannedAt: Date(),
            scannedAssetCount: 10,
            duplicateGroups: [
                DuplicateGroup(
                    id: "g1",
                    isExact: true,
                    bestAssetID: "a1",
                    assetIDs: ["a1", "a2", "a3"],
                    recoverableBytes: 6_000_000
                ),
                DuplicateGroup(
                    id: "g2",
                    isExact: false,
                    bestAssetID: "b1",
                    assetIDs: ["b1", "b2"],
                    recoverableBytes: 2_000_000
                )
            ],
            blurryAssetIDs: ["a2", "blur-keep"],
            receiptsAssetIDs: ["a1", "r-keep"],
            documentsAssetIDs: ["b2"],
            portraitsAssetIDs: ["p1", "a1"],
            personClusters: [
                PersonCluster(id: "person-1", name: "Person 1", assetIDs: ["a1", "p1"], coverAssetID: "a1"),
                PersonCluster(id: "person-2", name: "Person 2", assetIDs: ["b2"], coverAssetID: "b2")
            ],
            cleanableBytesEstimate: 9_000_000
        )

        store.updateScanSnapshot(snapshot)
        let custom = store.createCustomList(name: "Favorites", initialAssetIDs: ["a1", "keep-1"])
        store.markReviewed(assetID: "a1", monthID: "2026-11")
        store.markReviewed(assetID: "keep-1", monthID: "2026-11")

        store.removeDeletedAssets(ids: ["a1", "b2"])

        // g1 lost bestAssetID "a1", remaining ["a2", "a3"] -> bestAssetID promotes to "a2", recoverable scaled
        XCTAssertEqual(store.scanSnapshot.duplicateGroups.count, 1)
        XCTAssertEqual(store.scanSnapshot.duplicateGroups[0].id, "g1")
        XCTAssertEqual(store.scanSnapshot.duplicateGroups[0].assetIDs, ["a2", "a3"])
        XCTAssertEqual(store.scanSnapshot.duplicateGroups[0].bestAssetID, "a2")
        XCTAssertEqual(store.scanSnapshot.duplicateGroups[0].recoverableBytes, 3_000_000)

        // Receipts, documents, portraits, blurry pruned
        XCTAssertEqual(store.scanSnapshot.receiptsAssetIDs, ["r-keep"])
        XCTAssertEqual(store.scanSnapshot.documentsAssetIDs, [])
        XCTAssertEqual(store.scanSnapshot.portraitsAssetIDs, ["p1"])
        XCTAssertEqual(store.scanSnapshot.blurryAssetIDs, ["a2", "blur-keep"])

        // person-1 updated coverAssetID to "p1"; person-2 dropped because empty
        XCTAssertEqual(store.scanSnapshot.personClusters.count, 1)
        XCTAssertEqual(store.scanSnapshot.personClusters[0].id, "person-1")
        XCTAssertEqual(store.scanSnapshot.personClusters[0].coverAssetID, "p1")

        // Custom list and reviewed month map pruned
        XCTAssertEqual(store.customLists.first(where: { $0.id == custom.id })?.assetIDs, ["keep-1"])
        XCTAssertEqual(store.reviewedAssetIDsByMonth["2026-11"], ["keep-1"])
    }

    // MARK: - TrashQueueStore Tests

    private final class StubPHAsset: PHAsset, @unchecked Sendable {
        private let stubIdentifier: String

        init(identifier: String) {
            self.stubIdentifier = identifier
            super.init()
        }

        override var localIdentifier: String { stubIdentifier }
        override var creationDate: Date? { Date(timeIntervalSince1970: 1_760_000_000) }
        override var pixelWidth: Int { 1200 }
        override var pixelHeight: Int { 1600 }
        override var mediaType: PHAssetMediaType { .image }
        override var mediaSubtypes: PHAssetMediaSubtype { [] }
        override var duration: TimeInterval { 0 }
    }

    private final class StubHapticManager: HapticFeedbackProviding {
        var errorCalls = 0
        var batchDeleteSuccessCalls = 0

        func prepareForSwipe() {}
        func thresholdCrossed(for decision: SwipeDecision) {}
        func swipeCommitted(decision: SwipeDecision) {}
        func undo() {}
        func restoreItem() {}
        func batchDeleteSuccess() { batchDeleteSuccessCalls += 1 }
        func error() { errorCalls += 1 }
        func selectionChanged() {}
    }

    func testTrashQueueStoreEnqueueDeduplicationRestoreAndBytes() {
        let queue = TrashQueueStore()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(queue.totalBytes, 0)

        let itemA = PhotoAssetItem(asset: StubPHAsset(identifier: "id-a"), fileSizeBytes: 2_000_000)
        let itemB = PhotoAssetItem(asset: StubPHAsset(identifier: "id-b"))
        let itemC = PhotoAssetItem(asset: StubPHAsset(identifier: "id-c"), fileSizeBytes: 5_000_000)

        queue.enqueue(itemA)
        queue.enqueue(itemA, sizeBytes: 2_500_000) // deduplicates and updates size
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.size(for: "id-a"), 2_500_000)
        XCTAssertTrue(queue.contains("id-a"))

        queue.enqueue(items: [itemB, itemC], sizes: ["id-b": 1_500_000])
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.totalBytes, 9_000_000)

        queue.updateSize(3_000_000, for: "id-b")
        XCTAssertEqual(queue.totalBytes, 10_500_000)

        queue.restore(id: "id-a")
        XCTAssertFalse(queue.contains("id-a"))
        XCTAssertNil(queue.size(for: "id-a"))
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.totalBytes, 8_000_000)

        queue.restoreAll()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(queue.totalBytes, 0)
    }

    func testTrashQueueStoreDeleteAllGuardsEmptyQueue() async {
        let queue = TrashQueueStore()
        let photoManager = PhotoLibraryManager()
        let statsStore = StatsStore(userDefaults: testDefaults, storageKey: "com.swipeclean.test.emptydelete.stats")
        let smartStore = SmartListsStore(userDefaults: testDefaults, storageKey: "com.swipeclean.test.emptydelete.smart")
        let haptics = StubHapticManager()

        let summary = await queue.deleteAll(
            using: photoManager,
            statsStore: statsStore,
            smartListsStore: smartStore,
            hapticManager: haptics
        )

        XCTAssertNil(summary)
        XCTAssertFalse(queue.isDeleting)
        XCTAssertNil(queue.lastErrorMessage)
        XCTAssertEqual(haptics.errorCalls, 0)
        XCTAssertEqual(haptics.batchDeleteSuccessCalls, 0)
    }

    // MARK: - Vision & Classifier Overhaul Tests

    func testScanSnapshotSchemaVersionIsFive() {
        XCTAssertEqual(GalleryScanSnapshot.currentSchemaVersion, 5)
    }

    func testScreenshotDocumentDetectionAndUIMusicChartRejection() {
        let noteScreenshotLines = [
            "Quarterly Architecture Review and Migration Checklist",
            "Ensure every offline queue synchronizes cleanly after reconnect.",
            "Verify that local photo indexing never exceeds thermal budgets.",
            "Document all breaking schema migrations before the release build.",
            "Confirm automated unit tests validate OCR and hashing pipelines."
        ]
        let noteResult = GalleryScannerService.classifyText(lines: noteScreenshotLines, isScreenshot: true)
        XCTAssertFalse(noteResult.isReceipt)
        XCTAssertTrue(noteResult.isDocument)

        let uiSettingsLines = [
            "Settings",
            "Airplane Mode",
            "Wi-Fi",
            "Bluetooth",
            "Cellular",
            "Personal Hotspot",
            "Notifications",
            "Sounds & Haptics",
            "Focus",
            "Screen Time"
        ]
        let uiResult = GalleryScannerService.classifyText(lines: uiSettingsLines, isScreenshot: true)
        XCTAssertFalse(uiResult.isReceipt)
        XCTAssertFalse(uiResult.isDocument)

        let musicPlayerLines = [
            "Lyrica Ultra",
            "Midnight Echoes (Remastered Edition)",
            "The Horizon Collective & Studio Orchestra",
            "02:14 / 04:38",
            "Up Next: Acoustic Sessions Live in Studio Recording"
        ]
        let musicResult = GalleryScannerService.classifyText(lines: musicPlayerLines, isScreenshot: true)
        XCTAssertFalse(musicResult.isReceipt)
        XCTAssertFalse(musicResult.isDocument)

        let chartLines = [
            "TradingView BTCUSDT 15m Chart Overview",
            "Candlestick breakout above resistance zone confirmed",
            "Entry triggered near support with stop loss below swing",
            "Take profit target positioned at previous weekly high",
            "Buy limit order queued for retest of demand structure"
        ]
        let chartResult = GalleryScannerService.classifyText(lines: chartLines, isScreenshot: true)
        XCTAssertFalse(chartResult.isReceipt)
        XCTAssertFalse(chartResult.isDocument)
    }

    func testReceiptClassifierDetectsSubscriptionAndRegionalBankChecksEvenWithFundedMention() {
        let subscriptionReceiptLines = [
            "Express Funded Account",
            "Subscription ID: SUB-948201",
            "Payment Reference ID: PAY-772819",
            "Amount charged: $149.00",
            "Card ending in 4242"
        ]
        let subscriptionResult = GalleryScannerService.classifyText(lines: subscriptionReceiptLines, isScreenshot: true)
        XCTAssertTrue(subscriptionResult.isReceipt)
        XCTAssertFalse(subscriptionResult.isDocument)

        let propFirmReceiptLines = [
            "LucidPro Express Funded Account",
            "Payment Reference ID: REF-551902",
            "Amount charged: $99.00",
            "Billing status: Completed"
        ]
        let propFirmReceiptResult = GalleryScannerService.classifyText(lines: propFirmReceiptLines, isScreenshot: true)
        XCTAssertTrue(propFirmReceiptResult.isReceipt)
        XCTAssertFalse(propFirmReceiptResult.isDocument)

        let azTransferLines = [
            "Pasha Bank",
            "Kartdan karta köçürmə",
            "Məbləğ: 120.00 AZN",
            "Status: Uğurlu"
        ]
        let azTransferResult = GalleryScannerService.classifyText(lines: azTransferLines, isScreenshot: true)
        XCTAssertTrue(azTransferResult.isReceipt)
        XCTAssertFalse(azTransferResult.isDocument)

        let trTransferLines = [
            "İşlem Dekontu",
            "Havale / EFT",
            "Tutar: 2450.00 TRY",
            "İşlem başarılı"
        ]
        let trTransferResult = GalleryScannerService.classifyText(lines: trTransferLines, isScreenshot: true)
        XCTAssertTrue(trTransferResult.isReceipt)
        XCTAssertFalse(trTransferResult.isDocument)
    }

    func testComputeDHashAndHammingDistanceOnSyntheticImages() throws {
        func makeSyntheticGrayImage(
            width: Int = 36,
            height: Int = 32,
            pixelValue: (Int, Int) -> UInt8
        ) throws -> CGImage {
            var buffer = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    buffer[y * width + x] = pixelValue(x, y)
                }
            }
            let colorSpace = CGColorSpaceCreateDeviceGray()
            let context = try XCTUnwrap(
                CGContext(
                    data: &buffer,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            )
            return try XCTUnwrap(context.makeImage())
        }

        let descendingGradient = try makeSyntheticGrayImage { x, _ in
            UInt8(max(10, 250 - x * 6))
        }
        let descendingGradientSlightlyBrighter = try makeSyntheticGrayImage { x, _ in
            UInt8(min(255, max(10, 250 - x * 6) + 4))
        }
        let ascendingGradient = try makeSyntheticGrayImage { x, _ in
            UInt8(min(250, 10 + x * 6))
        }
        let alternatingBands = try makeSyntheticGrayImage { x, y in
            ((x / 4) + (y / 4)).isMultiple(of: 2) ? 235 : 20
        }

        let hashDesc = GalleryScannerService.computeDHash(for: descendingGradient)
        let hashDescBright = GalleryScannerService.computeDHash(for: descendingGradientSlightlyBrighter)
        let hashAsc = GalleryScannerService.computeDHash(for: ascendingGradient)
        let hashBands = GalleryScannerService.computeDHash(for: alternatingBands)

        XCTAssertEqual(GalleryScannerService.hammingDistance(hashDesc, hashDesc), 0)
        XCTAssertLessThanOrEqual(GalleryScannerService.hammingDistance(hashDesc, hashDescBright), 4)
        XCTAssertGreaterThanOrEqual(GalleryScannerService.hammingDistance(hashDesc, hashAsc), 56)
        XCTAssertGreaterThanOrEqual(GalleryScannerService.hammingDistance(hashDesc, hashBands), 16)
        XCTAssertEqual(GalleryScannerService.hammingDistance(0b1010_1100, 0b1010_0011), 4)
    }

    // MARK: - Streamlined Smart Scan, Receipts PDF & Performance Tests

    func testFaceClusteringIsDisabledByDefaultInStandardScan() {
        XCTAssertFalse(GalleryScannerService.isFaceClusteringEnabled)
    }

    func testReceiptOlderThan90DaysFilterAndPDFGeneration() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let reference = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24))!
        let days89Ago = calendar.date(byAdding: .day, value: -89, to: reference)!
        let days91Ago = calendar.date(byAdding: .day, value: -91, to: reference)!

        XCTAssertFalse(ReceiptPDFExporter.isOlderThan(days: 90, date: days89Ago, referenceDate: reference))
        XCTAssertTrue(ReceiptPDFExporter.isOlderThan(days: 90, date: days91Ago, referenceDate: reference))
        XCTAssertFalse(ReceiptPDFExporter.isOlderThan(days: 90, date: nil, referenceDate: reference))

        XCTAssertNil(ReceiptPDFExporter.makePDFData(from: []))

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 180))
        let receiptImage = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 180))
        }
        let pdfData = try XCTUnwrap(ReceiptPDFExporter.makePDFData(from: [receiptImage, receiptImage]))
        XCTAssertGreaterThan(pdfData.count, 100)
        XCTAssertEqual(String(decoding: pdfData.prefix(5), as: UTF8.self), "%PDF-")
    }

    func testSmartListsStoreInMemorySnapshotUpdateSkipsDiskWrite() {
        let key = "com.swipeclean.test.smartlists.inmemory"
        let storeA = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        let snapshot = GalleryScanSnapshot(
            scanSchemaVersion: GalleryScanSnapshot.currentSchemaVersion,
            lastScannedAt: Date(),
            scannedAssetCount: 42,
            receiptsAssetIDs: ["r1"]
        )

        storeA.updateScanSnapshot(snapshot, persistToDisk: false)
        XCTAssertEqual(storeA.scanSnapshot.scannedAssetCount, 42)

        // Fresh store should not see unpersisted in-memory snapshot.
        let storeB = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(storeB.scanSnapshot.scannedAssetCount, 0)

        // Explicit persist writes it out.
        storeA.updateScanSnapshot(snapshot, persistToDisk: true)
        let storeC = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        XCTAssertEqual(storeC.scanSnapshot.scannedAssetCount, 42)
    }

    func testDevicePerformanceProfileTierResolution() {
        XCTAssertEqual(
            DevicePerformanceProfile.resolveTier(
                physicalMemory: 3_000_000_000,
                activeCores: 6,
                isLowPowerMode: false,
                thermalState: .nominal
            ),
            .constrained
        )
        XCTAssertEqual(
            DevicePerformanceProfile.resolveTier(
                physicalMemory: 5_000_000_000,
                activeCores: 6,
                isLowPowerMode: false,
                thermalState: .nominal
            ),
            .balanced
        )
        XCTAssertEqual(
            DevicePerformanceProfile.resolveTier(
                physicalMemory: 6_000_000_000,
                activeCores: 6,
                isLowPowerMode: false,
                thermalState: .nominal
            ),
            .high
        )
        XCTAssertEqual(
            DevicePerformanceProfile.resolveTier(
                physicalMemory: 8_000_000_000,
                activeCores: 6,
                isLowPowerMode: true,
                thermalState: .nominal
            ),
            .constrained
        )
    }

    // MARK: - Trash Reconciliation, Bookmark & Protect Tests

    func testTrashQueueStoreReconcilePrunesStaleExternalDeletions() async {
        let queue = TrashQueueStore()
        let itemA = PhotoAssetItem(asset: StubPHAsset(identifier: "alive-a"), fileSizeBytes: 2_000_000)
        let itemB = PhotoAssetItem(asset: StubPHAsset(identifier: "stale-b"), fileSizeBytes: 3_500_000)
        let itemC = PhotoAssetItem(asset: StubPHAsset(identifier: "alive-c"), fileSizeBytes: 1_500_000)
        queue.enqueue(items: [itemA, itemB, itemC])

        let result = await queue.reconcile { _ in
            ["alive-a", "alive-c"]
        }

        XCTAssertEqual(result.prunedCount, 1)
        XCTAssertEqual(result.remainingCount, 2)
        XCTAssertEqual(result.prunedBytes, 3_500_000)
        XCTAssertEqual(queue.items.map(\.id), ["alive-a", "alive-c"])
        XCTAssertNil(queue.size(for: "stale-b"))
        XCTAssertEqual(queue.totalBytes, 3_500_000)
    }

    func testTrashQueueStoreDeleteAllTreatsAllAlreadyDeletedItemsAsSuccess() async {
        let queue = TrashQueueStore()
        let itemA = PhotoAssetItem(asset: StubPHAsset(identifier: "gone-1"), fileSizeBytes: 4_000_000)
        let itemB = PhotoAssetItem(asset: StubPHAsset(identifier: "gone-2"), fileSizeBytes: 6_000_000)
        queue.enqueue(items: [itemA, itemB])

        let photoManager = PhotoLibraryManager()
        let statsStore = StatsStore(userDefaults: testDefaults, storageKey: "com.swipeclean.test.reconcile.stats")
        let smartStore = SmartListsStore(userDefaults: testDefaults, storageKey: "com.swipeclean.test.reconcile.smart")
        let haptics = StubHapticManager()

        let summary = await queue.deleteAll(
            using: photoManager,
            statsStore: statsStore,
            smartListsStore: smartStore,
            hapticManager: haptics,
            existingIDsResolver: { _ in [] }
        )

        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.deletedCount, 2)
        XCTAssertEqual(summary?.bytesFreedThisSession, 10_000_000)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.lastErrorMessage)
        XCTAssertEqual(haptics.batchDeleteSuccessCalls, 1)
        XCTAssertEqual(haptics.errorCalls, 0)
    }

    func testDeckSessionStateBookmarkDoesNotEnterTrashAndRewindsCleanly() {
        let items = [StubDeckItem(id: "b1"), StubDeckItem(id: "b2")]
        var state = DeckSessionState(items: items, itemSizes: ["b1": 1_000_000, "b2": 2_000_000])

        let swiped = state.commit(.bookmark)
        XCTAssertEqual(swiped?.id, "b1")
        XCTAssertEqual(state.queuedCount, 0)
        XCTAssertEqual(state.currentItem?.id, "b2")
        XCTAssertTrue(state.canUndo)

        let undone = state.undo()
        XCTAssertEqual(undone?.decision, .bookmark)
        XCTAssertEqual(undone?.item.id, "b1")
        XCTAssertEqual(state.currentItem?.id, "b1")
        XCTAssertEqual(state.queuedCount, 0)
    }

    func testSmartListsStoreProtectionExcludesBlurrySuggestionsAndPersistsBookmarks() {
        let key = "com.swipeclean.test.smartlists.protect"
        let storeA = SmartListsStore(userDefaults: testDefaults, storageKey: key)

        storeA.setProtected(true, for: "secret-1")
        storeA.bookmarkAsset("later-1")
        storeA.bookmarkAsset("later-1") // deduplicates

        let snapshot = GalleryScanSnapshot(
            lastScannedAt: Date(),
            scannedAssetCount: 5,
            blurryAssetIDs: ["secret-1", "blurry-2"]
        )
        storeA.updateScanSnapshot(snapshot)

        XCTAssertTrue(storeA.isProtected("secret-1"))
        XCTAssertEqual(storeA.scanSnapshot.blurryAssetIDs, ["blurry-2"])
        XCTAssertEqual(storeA.bookmarkedAssetIDs, ["later-1"])

        let storeB = SmartListsStore(userDefaults: testDefaults, storageKey: key)
        XCTAssertTrue(storeB.isProtected("secret-1"))
        XCTAssertEqual(storeB.bookmarkedAssetIDs, ["later-1"])

        storeB.unbookmarkAsset("later-1")
        XCTAssertTrue(storeB.bookmarkedAssetIDs.isEmpty)
    }

    func testDuplicateGroupBestShotReasonDecodesLegacyPayloads() throws {
        let group = DuplicateGroup(
            id: "burst-1",
            isExact: false,
            bestAssetID: "a1",
            bestShotReason: "Sharpest",
            assetIDs: ["a1", "a2"],
            recoverableBytes: 3_000_000
        )
        XCTAssertEqual(group.bestShotReason, "Sharpest")

        let legacyJSON = #"{"id":"old-1","isExact":true,"bestAssetID":"x1","assetIDs":["x1","x2"],"recoverableBytes":1000}"#
        let decoded = try JSONDecoder().decode(DuplicateGroup.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.bestShotReason)
        XCTAssertEqual(decoded.bestAssetID, "x1")
    }

    // MARK: - Paket 3: Bokeh Blur, Aesthetics, Multilingual OCR, Multi-Resource Size & SQLite WAL Tests

    func testFixedWidth640BlurConsistencyAndBokehAwareSubjectROI() throws {
        func makeGrayImage(
            width: Int,
            height: Int,
            pixel: (Int, Int) -> UInt8
        ) throws -> CGImage {
            var buffer = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    buffer[y * width + x] = pixel(x, y)
                }
            }
            let cs = CGColorSpaceCreateDeviceGray()
            let ctx = try XCTUnwrap(
                CGContext(
                    data: &buffer,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            )
            return try XCTUnwrap(ctx.makeImage())
        }

        // Same high-frequency checkerboard pattern at 640px and 1280px must normalize to scale-consistent variance.
        let sharp640 = try makeGrayImage(width: 640, height: 480) { x, y in
            ((x / 4) + (y / 4)).isMultiple(of: 2) ? 230 : 25
        }
        let sharp1280 = try makeGrayImage(width: 1280, height: 960) { x, y in
            ((x / 8) + (y / 8)).isMultiple(of: 2) ? 230 : 25
        }
        let uniformBlurry = try makeGrayImage(width: 640, height: 480) { x, _ in
            UInt8(120 + (x / 64))
        }

        let var640 = GalleryScannerService.computeLaplacianVariance(for: sharp640)
        let var1280 = GalleryScannerService.computeLaplacianVariance(for: sharp1280)
        let varBlurry = GalleryScannerService.computeLaplacianVariance(for: uniformBlurry)

        XCTAssertGreaterThan(var640, GalleryScannerService.blurVarianceThreshold)
        XCTAssertGreaterThan(var1280, GalleryScannerService.blurVarianceThreshold)
        XCTAssertLessThan(varBlurry, GalleryScannerService.blurVarianceThreshold)

        // Simulated Portrait bokeh photo: 90% smooth blurred background, sharp subject in center 20%×20% ROI.
        let bokehPortrait = try makeGrayImage(width: 640, height: 640) { x, y in
            let inSubject = (x >= 256 && x < 384 && y >= 256 && y < 384)
            if inSubject {
                return ((x / 3) + (y / 3)).isMultiple(of: 2) ? 240 : 15
            }
            return 128
        }

        let globalVariance = GalleryScannerService.computeLaplacianVariance(for: bokehPortrait, normalizedROI: nil)
        let subjectROI = CGRect(x: 0.40, y: 0.40, width: 0.20, height: 0.20)
        let subjectVariance = GalleryScannerService.computeLaplacianVariance(for: bokehPortrait, normalizedROI: subjectROI)

        XCTAssertGreaterThan(subjectVariance, globalVariance * 5.0)
        XCTAssertGreaterThan(subjectVariance, GalleryScannerService.blurVarianceThreshold)
    }

    func testBestShotRankingUsesAestheticsAndSharpness() {
        let aestheticsWin = GalleryScannerService.rankBestShot(
            assetIDs: ["a", "b"],
            isExact: false,
            sharpnessByID: ["a": 120, "b": 122],
            aestheticsByID: ["a": 0.82, "b": 0.25],
            resolutionScoreByID: ["a": 170, "b": 170]
        )
        XCTAssertEqual(aestheticsWin.bestAssetID, "a")
        XCTAssertEqual(aestheticsWin.reason, "Best Aesthetics")

        let sharpnessWin = GalleryScannerService.rankBestShot(
            assetIDs: ["a", "b"],
            isExact: false,
            sharpnessByID: ["a": 60, "b": 190],
            aestheticsByID: ["a": 0.40, "b": 0.42],
            resolutionScoreByID: ["a": 170, "b": 170]
        )
        XCTAssertEqual(sharpnessWin.bestAssetID, "b")
        XCTAssertEqual(sharpnessWin.reason, "Sharpest")
    }

    func testMultilingualReceiptOCRRequestSafeguardAndCustomWords() {
        let fastReq = GalleryScannerService.makeReceiptTextRequest(mode: .fast)
        XCTAssertEqual(fastReq.recognitionLevel, .fast)
        XCTAssertTrue(fastReq.automaticallyDetectsLanguage)
        XCTAssertTrue(fastReq.customWords.contains("Birbank"))
        XCTAssertTrue(fastReq.customWords.contains("Dekont"))
        XCTAssertTrue(fastReq.customWords.contains("Квитанция"))
        XCTAssertTrue(fastReq.customWords.contains("Receipt"))

        let accurateReq = GalleryScannerService.makeReceiptTextRequest(mode: .accurate)
        XCTAssertEqual(accurateReq.recognitionLevel, .accurate)
        XCTAssertTrue(accurateReq.usesLanguageCorrection)
    }

    func testMultiResourceFileSizeAggregationAndICloudPlaceholderHandling() {
        // Live Photo with still + paired video + adjustment data
        let livePhotoBytes = PhotoLibraryManager.aggregateResourceSizes([
            (.photo, 2_400_000),
            (.pairedVideo, 3_600_000),
            (.adjustmentData, 12_000)
        ])
        XCTAssertEqual(livePhotoBytes, 6_012_000)

        // 0-byte iCloud placeholders return 0 cleanly without crashing or negative sums
        let placeholderBytes = PhotoLibraryManager.aggregateResourceSizes([
            (.photo, 0),
            (.pairedVideo, 0)
        ])
        XCTAssertEqual(placeholderBytes, 0)
    }

    func testAdaptiveRAMConcurrencyAndMemoryPressureThrottle() {
        // <= 4 GB RAM capped at 1-2 workers
        XCTAssertEqual(
            DevicePerformanceProfile.adaptiveScannerConcurrency(
                physicalMemory: 3_000_000_000,
                availableMemoryBytes: 800_000_000,
                thermalState: .nominal,
                isLowPowerMode: false,
                memoryWarningActive: false
            ),
            1
        )
        XCTAssertEqual(
            DevicePerformanceProfile.adaptiveScannerConcurrency(
                physicalMemory: 4_000_000_000,
                availableMemoryBytes: 900_000_000,
                thermalState: .nominal,
                isLowPowerMode: false,
                memoryWarningActive: false
            ),
            2
        )
        // >= 6 GB RAM allows 3 workers when healthy
        XCTAssertEqual(
            DevicePerformanceProfile.adaptiveScannerConcurrency(
                physicalMemory: 6_000_000_000,
                availableMemoryBytes: 1_500_000_000,
                thermalState: .nominal,
                isLowPowerMode: false,
                memoryWarningActive: false
            ),
            3
        )
        // < 250 MB available memory or memory warning throttles to 1 worker even on flagship
        XCTAssertEqual(
            DevicePerformanceProfile.adaptiveScannerConcurrency(
                physicalMemory: 8_000_000_000,
                availableMemoryBytes: 180_000_000,
                thermalState: .nominal,
                isLowPowerMode: false,
                memoryWarningActive: false
            ),
            1
        )
        XCTAssertEqual(
            DevicePerformanceProfile.adaptiveScannerConcurrency(
                physicalMemory: 8_000_000_000,
                availableMemoryBytes: 2_000_000_000,
                thermalState: .nominal,
                isLowPowerMode: false,
                memoryWarningActive: true
            ),
            1
        )
    }

    func testScanIndexDatabaseCheckpointingDeltaUpdatesAndPurge() {
        let db = ScanIndexDatabase(url: nil) // in-memory SQLite
        let modDate1 = Date(timeIntervalSince1970: 1_760_000_000)
        let modDate2 = Date(timeIntervalSince1970: 1_760_005_000)

        let recA = IndexedAssetRecord(
            localIdentifier: "asset-a",
            creationDate: modDate1,
            modificationDate: modDate1,
            fileSize: 4_200_000,
            dHash: 0x1234_5678_9ABC_DEF0,
            blurScore: 180.5,
            isBlurry: false,
            aestheticsScore: 0.72,
            isUtility: false,
            receiptScore: 0,
            isReceipt: false,
            isScreenshot: false,
            isSensitive: false,
            scanVersion: 5
        )
        let recB = IndexedAssetRecord(
            localIdentifier: "asset-b",
            creationDate: modDate2,
            modificationDate: modDate2,
            fileSize: 950_000,
            dHash: 0x0FED_CBA9_8765_4321,
            isUtility: true,
            receiptScore: 9,
            isReceipt: true,
            isScreenshot: true,
            ocrTokens: ["birbank", "azn", "qebz"],
            scanVersion: 5
        )

        db.upsertRecords([recA, recB])
        XCTAssertEqual(db.totalIndexedCount(), 2)

        let meta = db.fetchIndexMetadata()
        XCTAssertFalse(
            ScanIndexDatabase.needsIndexing(
                existing: meta["asset-a"],
                assetModificationDate: modDate1,
                targetScanVersion: 5
            )
        )
        // Modified photo or newer scanVersion triggers delta re-index
        XCTAssertTrue(
            ScanIndexDatabase.needsIndexing(
                existing: meta["asset-a"],
                assetModificationDate: modDate2,
                targetScanVersion: 5
            )
        )
        XCTAssertTrue(
            ScanIndexDatabase.needsIndexing(
                existing: meta["asset-a"],
                assetModificationDate: modDate1,
                targetScanVersion: 6
            )
        )

        // Checkpoint persistence
        let cp = ScanCheckpoint(
            scanVersion: 5,
            phase: "camera",
            processedCount: 120,
            totalCount: 500,
            lastAssetID: "asset-b",
            isIncomplete: true,
            pauseReason: "Paused in background"
        )
        db.saveCheckpoint(cp)
        let loadedCP = db.loadCheckpoint()
        XCTAssertEqual(loadedCP?.processedCount, 120)
        XCTAssertEqual(loadedCP?.lastAssetID, "asset-b")
        XCTAssertTrue(loadedCP?.isIncomplete == true)

        db.clearCheckpoint()
        XCTAssertNil(db.loadCheckpoint())

        // Purge deleted asset
        let purged = db.purgeDeletedAssets(validIDs: ["asset-b"])
        XCTAssertEqual(purged, 1)
        XCTAssertEqual(db.totalIndexedCount(), 1)
        let remaining = db.fetchRecords()
        XCTAssertEqual(remaining.map(\.localIdentifier), ["asset-b"])
        XCTAssertEqual(remaining.first?.receiptScore, 9)
        XCTAssertEqual(remaining.first?.ocrTokens, ["birbank", "azn", "qebz"])

        // LZFSE compression round-trip
        let rawBlob = Data(repeating: 0xAB, count: 4096)
        let compressed = ScanIndexDatabase.compressLZFSE(rawBlob)
        XCTAssertNotNil(compressed)
        XCTAssertLessThan(compressed?.count ?? 4096, rawBlob.count)
        XCTAssertEqual(ScanIndexDatabase.decompressLZFSE(compressed ?? Data()), rawBlob)
    }

    func testLegacyJSONMigrationIntoSQLiteAndCorruptFileRecovery() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwipeCleanMigrationTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyURL = tempDir.appendingPathComponent("smartlists.json")
        let dbURL = tempDir.appendingPathComponent("scan_index.sqlite")

        let legacyPayload = LegacyJSONMigrationPayload(
            scanSnapshot: GalleryScanSnapshot(
                scanSchemaVersion: 4,
                lastScannedAt: Date(timeIntervalSince1970: 1_765_000_000),
                scannedAssetCount: 77,
                receiptsAssetIDs: ["legacy-r1"]
            ),
            customLists: [CustomPhotoList(name: "Taxes", iconName: "doc.text.fill", assetIDs: ["legacy-r1"])],
            reviewedAssetIDsByMonth: ["2026-12": ["m1"]],
            customPersonNames: ["person-1": "Aysel"],
            protectedAssetIDs: ["secret-9"],
            bookmarkedAssetIDs: ["later-9"]
        )
        let encoded = try JSONEncoder().encode(legacyPayload)
        try encoded.write(to: legacyURL)

        let db = ScanIndexDatabase(url: dbURL)
        let store = SmartListsStore(
            userDefaults: testDefaults,
            database: db,
            legacyJSONURL: legacyURL
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path), "Legacy JSON should be cleaned up after migration")
        XCTAssertEqual(store.scanSnapshot.scannedAssetCount, 77)
        XCTAssertEqual(store.scanSnapshot.receiptsAssetIDs, ["legacy-r1"])
        XCTAssertEqual(store.customLists.first?.name, "Taxes")
        XCTAssertTrue(store.isProtected("secret-9"))
        XCTAssertEqual(store.bookmarkedAssetIDs, ["later-9"])

        // Corrupt JSON file must never crash and should be safely reset/removed.
        let corruptURL = tempDir.appendingPathComponent("corrupt.json")
        try Data("{{{not valid json".utf8).write(to: corruptURL)
        let db2 = ScanIndexDatabase(url: nil)
        let store2 = SmartListsStore(
            userDefaults: testDefaults,
            database: db2,
            legacyJSONURL: corruptURL
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path))
        XCTAssertEqual(store2.scanSnapshot.scannedAssetCount, 0)
    }

    // MARK: - Paket 4: On This Day, Widget Bridge & Live Photo Converter Tests

    func testLivePhotoMetadataSnapshotPreservesDateGPSFavoriteAndAlbums() {
        let captureDate = Date(timeIntervalSince1970: 1_750_123_456)
        let bakuLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.4093, longitude: 49.8671),
            altitude: 28.0,
            horizontalAccuracy: 5.0,
            verticalAccuracy: 4.0,
            timestamp: captureDate
        )

        let snapshot = LivePhotoMetadataSnapshot(
            creationDate: captureDate,
            location: bakuLocation,
            isFavorite: true,
            albumIDs: ["album-vacation", "album-family"],
            uniformTypeIdentifier: "public.heic",
            originalFilename: "IMG_4021.HEIC"
        )

        XCTAssertEqual(snapshot.creationDate, captureDate)
        XCTAssertTrue(snapshot.isFavorite)
        XCTAssertEqual(snapshot.albumIDs, ["album-vacation", "album-family"])
        XCTAssertEqual(snapshot.uniformTypeIdentifier, "public.heic")
        XCTAssertEqual(snapshot.originalFilename, "IMG_4021.HEIC")

        let restoredLocation = snapshot.makeLocation()
        XCTAssertNotNil(restoredLocation)
        XCTAssertEqual(restoredLocation?.coordinate.latitude ?? 0, 40.4093, accuracy: 0.0001)
        XCTAssertEqual(restoredLocation?.coordinate.longitude ?? 0, 49.8671, accuracy: 0.0001)
        XCTAssertEqual(restoredLocation?.altitude ?? 0, 28.0, accuracy: 0.01)
    }

    func testLivePhotoSavingsEstimationExactAndFallback() {
        // Exact paired video bytes known locally
        XCTAssertEqual(
            LivePhotoConverterService.estimateSavingsBytes(
                photoBytes: 2_200_000,
                pairedVideoBytes: 3_400_000
            ),
            3_400_000
        )

        // Paired video is 0-byte iCloud placeholder -> estimates ~55% of photo size
        XCTAssertEqual(
            LivePhotoConverterService.estimateSavingsBytes(
                photoBytes: 2_000_000,
                pairedVideoBytes: 0
            ),
            1_100_000
        )

        // Both resources 0-byte iCloud placeholders -> uses ~55% of fallback estimate
        XCTAssertEqual(
            LivePhotoConverterService.estimateSavingsBytes(
                photoBytes: 0,
                pairedVideoBytes: 0,
                fallbackTotalBytes: 4_000_000
            ),
            2_200_000
        )

        XCTAssertEqual(
            LivePhotoConverterService.estimateSavingsBytes(photoBytes: 0, pairedVideoBytes: 0, fallbackTotalBytes: 0),
            0
        )
    }

    func testSharedWidgetStatsBridgeRoundTripAndDeepLinkParsing() {
        let stats = WidgetSummaryStats(
            onThisDayCount: 19,
            currentStreakDays: 7,
            totalBytesFreed: 420_000_000,
            updatedAt: Date(timeIntervalSince1970: 1_766_500_000)
        )
        SharedWidgetStatsBridge.save(stats, userDefaults: testDefaults, reloadWidget: false)
        let loaded = SharedWidgetStatsBridge.load(userDefaults: testDefaults)
        XCTAssertEqual(loaded, stats)

        XCTAssertTrue(SharedWidgetStatsBridge.isOnThisDayDeepLink(SharedWidgetStatsBridge.onThisDayDeepLinkURL))
        XCTAssertTrue(SharedWidgetStatsBridge.isOnThisDayDeepLink(URL(string: "swipeclean://open/on-this-day")!))
        XCTAssertFalse(SharedWidgetStatsBridge.isOnThisDayDeepLink(URL(string: "https://example.com/on-this-day")!))
        XCTAssertFalse(SharedWidgetStatsBridge.isOnThisDayDeepLink(URL(string: "swipeclean://trash")!))
    }

    func testMainAppPrivacyManifestIncludesAppGroupReason1C8F1() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("CA92.1"))
        XCTAssertTrue(text.contains("1C8F.1"))
    }

    // MARK: - Paket 5: HEVC Video Compression, Safety Guard & Queue Pause/Resume Tests

    func testVideoCompressionPresetSizeEstimationAndOrdering() {
        let originalBytes: Int64 = 180_000_000 // ~180 MB 60s 4K clip
        let highQuality = VideoCompressionPreset.highQualityOriginal.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: 60,
            pixelWidth: 3840,
            pixelHeight: 2160
        )
        let balanced = VideoCompressionPreset.balanced1080p.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: 60,
            pixelWidth: 3840,
            pixelHeight: 2160
        )
        let spaceSaver = VideoCompressionPreset.spaceSaver.estimateOutputBytes(
            originalBytes: originalBytes,
            durationSeconds: 60,
            pixelWidth: 3840,
            pixelHeight: 2160
        )

        XCTAssertGreaterThan(spaceSaver, 0)
        XCTAssertLessThan(spaceSaver, balanced)
        XCTAssertLessThan(balanced, highQuality)
        XCTAssertLessThan(highQuality, originalBytes)
        XCTAssertEqual(
            VideoCompressionPreset.balanced1080p.estimateOutputBytes(
                originalBytes: 0,
                durationSeconds: 30,
                pixelWidth: 1920,
                pixelHeight: 1080
            ),
            0
        )
    }

    func testVideoCompressionOutputLargerThanOriginalGuard() {
        XCTAssertTrue(
            VideoCompressionService.shouldAcceptCompressedOutput(
                originalBytes: 50_000_000,
                compressedBytes: 22_000_000
            )
        )
        XCTAssertFalse(
            VideoCompressionService.shouldAcceptCompressedOutput(
                originalBytes: 50_000_000,
                compressedBytes: 50_000_000
            )
        )
        XCTAssertFalse(
            VideoCompressionService.shouldAcceptCompressedOutput(
                originalBytes: 50_000_000,
                compressedBytes: 54_000_000
            )
        )
        XCTAssertFalse(
            VideoCompressionService.shouldAcceptCompressedOutput(
                originalBytes: 50_000_000,
                compressedBytes: 0
            )
        )
    }

    func testVideoCompressionSampleClipRangeClampsCleanly() {
        let shortClip = VideoCompressionService.sampleClipRange(totalDurationSeconds: 4.0)
        XCTAssertEqual(shortClip.start, 0, accuracy: 0.01)
        XCTAssertEqual(shortClip.duration, 4.0, accuracy: 0.01)

        let longClip = VideoCompressionService.sampleClipRange(totalDurationSeconds: 90.0)
        XCTAssertGreaterThanOrEqual(longClip.duration, 5.0)
        XCTAssertLessThanOrEqual(longClip.duration, 10.0)
        XCTAssertGreaterThan(longClip.start, 0)
        XCTAssertLessThanOrEqual(longClip.start + longClip.duration, 90.0)
    }

    func testVideoCompressionQueuePauseResumePreservesCompletedAndRestartsActive() throws {
        var queue = VideoCompressionQueueState(
            preset: .balanced1080p,
            orderedAssetIDs: ["v1", "v2", "v3", "v4"]
        )

        queue.beginItem("v1")
        queue.markCompleted("v1", savedBytes: 35_000_000)
        queue.beginItem("v2")
        queue.markSkipped("v2")
        queue.beginItem("v3")

        // Simulated iOS BGContinuedProcessingTask expiration mid-item v3
        queue.pauseForInterruption(reason: "Paused by iOS")

        XCTAssertTrue(queue.isPaused)
        XCTAssertNil(queue.activeAssetID)
        XCTAssertEqual(queue.completedAssetIDs, ["v1"])
        XCTAssertEqual(queue.skippedAssetIDs, ["v2"])
        XCTAssertEqual(queue.remainingAssetIDs, ["v3", "v4"])
        XCTAssertEqual(queue.reclaimableBytes, 35_000_000)
        XCTAssertEqual(queue.progressFraction, 0.5, accuracy: 0.0001)

        // Verify persistence round-trip via VideoCompressionService
        let key = "com.swipeclean.test.videoqueue"
        let encoded = try JSONEncoder().encode(queue)
        testDefaults.set(encoded, forKey: key)

        let restoredService = VideoCompressionService(userDefaults: testDefaults, queueStorageKey: key)
        XCTAssertTrue(restoredService.canResumeSavedQueue)
        XCTAssertEqual(restoredService.queueState?.remainingAssetIDs, ["v3", "v4"])
        XCTAssertEqual(restoredService.queueState?.completedAssetIDs, ["v1"])
    }

    // MARK: - Paket 6: StoreKit 2 Hybrid Monetization & Localization Tests

    func testSubscriptionManagerProductIDsContainNoWeeklyPlans() {
        XCTAssertEqual(
            SubscriptionManager.allProductIDs,
            [
                "com.matinarslan.swipeclean.pro.annual",
                "com.matinarslan.swipeclean.pro.lifetime"
            ]
        )
        for id in SubscriptionManager.allProductIDs {
            XCTAssertFalse(id.lowercased().contains("week"), "Weekly plans must never be offered.")
        }
    }

    func testSubscriptionManagerDailyFreeQuotasResetNextDayAndBypassForPro() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 12))!

        let manager = SubscriptionManager(
            userDefaults: testDefaults,
            quotaStorageKey: "com.swipeclean.test.quota",
            calendar: calendar,
            now: { currentDate },
            startStoreKitListener: false
        )

        XCTAssertFalse(manager.isPro)
        XCTAssertEqual(manager.remainingFreeUses(for: .videoCompression), 2)
        XCTAssertTrue(manager.canUse(.videoCompression, count: 2))

        manager.recordUsage(of: .videoCompression, count: 2)
        XCTAssertEqual(manager.remainingFreeUses(for: .videoCompression), 0)
        XCTAssertFalse(manager.canUse(.videoCompression, count: 1))

        // Live Photo quota is tracked independently
        XCTAssertEqual(manager.remainingFreeUses(for: .livePhotoConversion), 10)
        manager.recordUsage(of: .livePhotoConversion, count: 4)
        XCTAssertEqual(manager.remainingFreeUses(for: .livePhotoConversion), 6)

        // Next calendar day resets daily free allowances cleanly
        currentDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        XCTAssertEqual(manager.remainingFreeUses(for: .videoCompression), 2)
        XCTAssertEqual(manager.remainingFreeUses(for: .livePhotoConversion), 10)

        // Pro entitlement bypasses all daily limits
        manager.recordUsage(of: .videoCompression, count: 2)
        XCTAssertFalse(manager.canUse(.videoCompression, count: 1))
        manager.applyEntitlementForTesting(.proAnnual)
        XCTAssertTrue(manager.isPro)
        XCTAssertTrue(manager.canUse(.videoCompression, count: 50))
        XCTAssertTrue(manager.canUse(.livePhotoConversion, count: 500))
        XCTAssertTrue(manager.canUse(.batchSmartCleanup, count: 100))
    }

    func testStringCatalogBundlesEnglishAzerbaijaniTurkishAndRussian() {
        let localizations = Set(Bundle.main.localizations)
        for required in ["en", "az", "tr", "ru"] {
            XCTAssertTrue(
                localizations.contains(required),
                "Expected localization '\(required)' in Bundle.main.localizations, got: \(localizations)"
            )
        }
    }

    // MARK: - Invisible On-Device AI Tests (Receipt Metadata, Eye-Open Burst, Smart Query)

    func testReceiptMetadataParserExtractsMerchantAmountCurrencyAndTotals() {
        let birbank = ReceiptMetadataParser.parse(lines: [
            "Birbank",
            "Ödəniş uğurlu oldu",
            "Məbləğ: 45.50 AZN",
            "Komissiya: 0.00 AZN"
        ])
        XCTAssertEqual(birbank?.merchant, "Birbank")
        XCTAssertEqual(birbank?.amount ?? 0, 45.50, accuracy: 0.001)
        XCTAssertEqual(birbank?.currency, "AZN")
        XCTAssertEqual(birbank?.compactBadge, "Birbank · 45.50 AZN")

        let bravo = ReceiptMetadataParser.parse(lines: [
            "BRAVO SUPERMARKET",
            "VÖEN: 1234567890",
            "Çörək 1.20",
            "Cəmi: 18,90 ₼"
        ])
        XCTAssertEqual(bravo?.merchant, "Bravo")
        XCTAssertEqual(bravo?.amount ?? 0, 18.90, accuracy: 0.001)
        XCTAssertEqual(bravo?.currency, "AZN")

        let turkish = ReceiptMetadataParser.parse(lines: [
            "Trendyol",
            "Dekont",
            "Toplam Tutar: 640.00 TL"
        ])
        XCTAssertEqual(turkish?.merchant, "Trendyol")
        XCTAssertEqual(turkish?.amount ?? 0, 640.00, accuracy: 0.001)
        XCTAssertEqual(turkish?.currency, "TRY")

        let totals = ReceiptMetadataParser.summarizeTotals([birbank, bravo, turkish].compactMap { $0 })
        XCTAssertEqual(totals.count, 2)
        XCTAssertEqual(totals[0].currency, "AZN")
        XCTAssertEqual(totals[0].count, 2)
        XCTAssertEqual(totals[0].total, 64.40, accuracy: 0.001)
        XCTAssertEqual(totals[1].currency, "TRY")
        XCTAssertEqual(totals[1].total, 640.00, accuracy: 0.001)

        // SQLite round-trip preserves ReceiptMetadata cleanly
        let db = ScanIndexDatabase(url: nil)
        let rec = IndexedAssetRecord(
            localIdentifier: "receipt-meta-1",
            isReceipt: true,
            isScreenshot: true,
            receiptMetadata: birbank
        )
        db.upsertRecords([rec])
        let loaded = db.fetchRecords(forIDs: ["receipt-meta-1"]).first
        XCTAssertEqual(loaded?.receiptMetadata, birbank)
    }

    func testReceiptPDFExporterIncludesSummaryLedgerPageWhenMetadataProvided() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 300))
        let sampleImage = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 300))
        }

        let plainPDF = ReceiptPDFExporter.makePDFData(from: [sampleImage])
        let ledgerRows = [
            ReceiptPDFLedgerRow(
                date: Date(timeIntervalSince1970: 1_798_100_000),
                merchant: "Birbank",
                amountText: "45.50 AZN"
            )
        ]
        let ledgerPDF = ReceiptPDFExporter.makePDFData(
            from: [sampleImage],
            ledgerRows: ledgerRows,
            currencyTotals: [("AZN", 45.50, 1)]
        )

        XCTAssertNotNil(plainPDF)
        XCTAssertNotNil(ledgerPDF)
        XCTAssertGreaterThan(ledgerPDF?.count ?? 0, plainPDF?.count ?? 0)
    }

    func testEyeOpennessScoreAndBurstBestShotEyesOpenRanking() {
        // Wide-open eye contour (EAR ~ 0.35)
        let openEye: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.50),
            CGPoint(x: 0.5, y: 0.68),
            CGPoint(x: 1.0, y: 0.50),
            CGPoint(x: 0.5, y: 0.32)
        ]
        // Closed/blinking eye contour (EAR ~ 0.08)
        let closedEye: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.50),
            CGPoint(x: 0.5, y: 0.54),
            CGPoint(x: 1.0, y: 0.50),
            CGPoint(x: 0.5, y: 0.46)
        ]

        let openScore = GalleryScannerService.computeEyeOpennessScore(leftEyePoints: openEye, rightEyePoints: openEye)
        let closedScore = GalleryScannerService.computeEyeOpennessScore(leftEyePoints: closedEye, rightEyePoints: closedEye)

        XCTAssertGreaterThan(openScore, 0.85)
        XCTAssertLessThan(closedScore, 0.15)

        let burstRank = GalleryScannerService.rankBestShot(
            assetIDs: ["blinked", "awake"],
            isExact: false,
            sharpnessByID: ["blinked": 140, "awake": 138],
            aestheticsByID: ["blinked": 0.60, "awake": 0.58],
            resolutionScoreByID: ["blinked": 170, "awake": 170],
            eyeOpennessByID: ["blinked": closedScore, "awake": openScore]
        )
        XCTAssertEqual(burstRank.bestAssetID, "awake")
        XCTAssertEqual(burstRank.reason, "Eyes Open")
    }

    func testSmartQueryEngineDeterministicParsingAcrossLanguages() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let refDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24))!

        let q1 = SmartQueryEngine.parseDeterministic(query: "Birbank 90 gündən köhnə qəbzlər", referenceDate: refDate)
        XCTAssertEqual(q1.scope, .receipts)
        XCTAssertEqual(q1.merchantKeyword, "Birbank")
        XCTAssertEqual(q1.olderThanDays, 90)

        let q2 = SmartQueryEngine.parseDeterministic(query: "50 MB-dan böyük videolar", referenceDate: refDate)
        XCTAssertEqual(q2.scope, .videos)
        XCTAssertEqual(q2.minSizeMB, 50)

        let q3 = SmartQueryEngine.parseDeterministic(query: "keçən il screenshot", referenceDate: refDate)
        XCTAssertEqual(q3.scope, .screenshots)
        XCTAssertEqual(q3.year, 2025)

        let q4 = SmartQueryEngine.parseDeterministic(query: "размытые фото", referenceDate: refDate)
        XCTAssertEqual(q4.scope, .blurry)

        let q5 = SmartQueryEngine.parseDeterministic(query: "large videos over 1.5 GB from 2024", referenceDate: refDate)
        XCTAssertEqual(q5.scope, .videos)
        XCTAssertEqual(q5.minSizeMB ?? 0, 1536.0, accuracy: 0.1)
        XCTAssertEqual(q5.year, 2024)

        // Pure Azerbaijani "qəbzlər" stays strictly `.receipts` with no bogus keyword
        let q6 = SmartQueryEngine.parseDeterministic(query: "qəbzlər", referenceDate: refDate)
        XCTAssertEqual(q6.scope, .receipts)
        XCTAssertNil(q6.merchantKeyword)

        // Specific brand & arbitrary residual brand queries
        let q7 = SmartQueryEngine.parseDeterministic(query: "total qəbzlər", referenceDate: refDate)
        XCTAssertEqual(q7.scope, .receipts)
        XCTAssertEqual(q7.merchantKeyword, "Total")

        let q8 = SmartQueryEngine.parseDeterministic(query: "portbaku qəbzləri", referenceDate: refDate)
        XCTAssertEqual(q8.scope, .receipts)
        XCTAssertEqual(q8.merchantKeyword, "Portbaku")

        // Photos vs Videos size queries stay distinct
        let q9 = SmartQueryEngine.parseDeterministic(query: "50 MB-dan böyük şəkillər", referenceDate: refDate)
        XCTAssertEqual(q9.scope, .photos)
        XCTAssertEqual(q9.minSizeMB, 50)
    }

    func testReceiptClassifierRejectsAzerbaijaniChatVerbsSocialMediaAndOfficeText() {
        // Azerbaijani future-tense verbs containing "cək" ("gələcək", "edəcək") + "kart" + "balans"
        let chatLines = [
            "WhatsApp",
            "Sabah gələcək, sənə kart göndərəcək",
            "Balansına bax, sonra zəng edəcək",
            "Last seen today at 14:20"
        ]
        XCTAssertFalse(GalleryScannerService.classifyText(lines: chatLines, isScreenshot: true).isReceipt)

        // Social post mentioning "1 million" and "total" without monetary receipt proof
        let socialLines = [
            "Instagram",
            "1 million views · 42K likes",
            "Total comments today",
            "Following · Followers"
        ]
        XCTAssertFalse(GalleryScannerService.classifyText(lines: socialLines, isScreenshot: true).isReceipt)

        // Office text containing "ofis" (substring "fis") + "order"
        let officeLines = [
            "Yeni Ofis açılışı",
            "Order of agenda items",
            "Meeting completed"
        ]
        XCTAssertFalse(GalleryScannerService.classifyText(lines: officeLines, isScreenshot: true).isReceipt)
    }

    func testStatsStoreTracksPhotoVideoSplitDailyHistoryMilestonesAndLegacyDecode() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 10))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 14))!
        var current = day1

        let key = "com.swipeclean.test.impact.\(UUID().uuidString)"
        let store = StatsStore(
            userDefaults: testDefaults,
            storageKey: key,
            calendar: calendar,
            now: { current }
        )

        // Day 1: 12 photos (300 MB) + 1 video (300 MB) => crosses 500 MB milestone, next is 1 GB
        store.recordBatchDeletion(
            photosCount: 12,
            videosCount: 1,
            photoBytes: 300 * 1_048_576,
            videoBytes: 300 * 1_048_576
        )

        XCTAssertEqual(store.stats.totalPhotosDeleted, 13)
        XCTAssertEqual(store.stats.photosOnlyDeletedCount, 12)
        XCTAssertEqual(store.stats.totalVideosDeleted, 1)
        XCTAssertEqual(store.stats.totalBytesFreed, 600 * 1_048_576)
        XCTAssertEqual(store.stats.videoBytesShare, 0.5, accuracy: 0.001)
        XCTAssertEqual(store.stats.latestAchievedMilestone?.title, "500 MB")
        XCTAssertEqual(store.stats.nextMilestone.title, "1 GB")
        XCTAssertEqual(store.trackingSinceDate, day1)

        // Day 2: 2 videos (600 MB) => crosses 1 GB milestone
        current = day2
        store.recordBatchDeletion(
            photosCount: 0,
            videosCount: 2,
            photoBytes: 0,
            videoBytes: 600 * 1_048_576
        )

        XCTAssertEqual(store.stats.totalVideosDeleted, 3)
        XCTAssertEqual(store.stats.photosOnlyDeletedCount, 12)
        XCTAssertEqual(store.stats.latestAchievedMilestone?.title, "1 GB")
        XCTAssertEqual(store.stats.nextMilestone.title, "5 GB")

        let week = store.dailyHistory(lastDays: 7)
        XCTAssertEqual(week.count, 7)
        XCTAssertEqual(week.last?.bytesFreed, 600 * 1_048_576)
        XCTAssertEqual(week.reduce(0) { $0 + $1.bytesFreed }, 1_200 * 1_048_576)

        // Legacy JSON missing new fields decodes without error and preserves legacy photo bytes
        let legacyJSON = """
        {
            "totalBytesFreed": 524288000,
            "totalPhotosReviewed": 40,
            "totalPhotosDeleted": 15,
            "currentStreakDays": 3,
            "longestStreakDays": 5,
            "sessionsCompleted": 2
        }
        """
        let decoded = try JSONDecoder().decode(CleaningStats.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.totalPhotosDeleted, 15)
        XCTAssertEqual(decoded.photosOnlyDeletedCount, 15)
        XCTAssertEqual(decoded.totalVideosDeleted, 0)
        XCTAssertEqual(decoded.resolvedPhotoBytesFreed, 524_288_000)
        XCTAssertEqual(decoded.dailyFreedBytes, [:])
    }

    func testVideoCompressionBitrateAlignmentAndEvenDimensions() {
        // 4K 60s video (~240 MB, ~32 Mbps)
        let originalBytes: Int64 = 240 * 1_048_576
        let duration: TimeInterval = 60.0

        let spaceBps = VideoCompressionPreset.spaceSaver.effectiveVideoBitrate(
            originalBytes: originalBytes, durationSeconds: duration, pixelWidth: 3840, pixelHeight: 2160
        )
        let balancedBps = VideoCompressionPreset.balanced1080p.effectiveVideoBitrate(
            originalBytes: originalBytes, durationSeconds: duration, pixelWidth: 3840, pixelHeight: 2160
        )
        let highBps = VideoCompressionPreset.highQualityOriginal.effectiveVideoBitrate(
            originalBytes: originalBytes, durationSeconds: duration, pixelWidth: 3840, pixelHeight: 2160
        )

        XCTAssertLessThan(spaceBps, balancedBps)
        XCTAssertLessThan(balancedBps, highBps)

        // Estimated bytes align directly with effectiveVideoBitrate + 128 kbps audio + 4% container overhead
        let estBalanced = VideoCompressionPreset.balanced1080p.estimateOutputBytes(
            originalBytes: originalBytes, durationSeconds: duration, pixelWidth: 3840, pixelHeight: 2160
        )
        let expectedBytes = Int64((((balancedBps + VideoCompressionPreset.targetAudioBitsPerSecond) / 8.0) * duration) * 1.04)
        XCTAssertEqual(estBalanced, expectedBytes)

        // Target dimensions must always be even-aligned and respect aspect ratio
        let dims720 = VideoCompressionPreset.spaceSaver.targetDimensions(pixelWidth: 3840, pixelHeight: 2160)
        XCTAssertEqual(dims720.width, 1280)
        XCTAssertEqual(dims720.height, 720)
        XCTAssertEqual(dims720.width % 2, 0)
        XCTAssertEqual(dims720.height % 2, 0)

        let dimsOdd = VideoCompressionPreset.balanced1080p.targetDimensions(pixelWidth: 2161, pixelHeight: 3841)
        XCTAssertEqual(dimsOdd.width % 2, 0)
        XCTAssertEqual(dimsOdd.height % 2, 0)
        XCTAssertLessThanOrEqual(max(dimsOdd.width, dimsOdd.height), 1920)
    }
}
