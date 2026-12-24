import Foundation
import Observation

/// Persists Vision scan snapshots, user-created custom lists, person cluster names,
/// protected/bookmarked flags, and per-month review progress.
/// Production persists selectively by dirty key into SQLite3 WAL (`ScanIndexDatabase`)
/// with O(1) month-review lookups so swiping never stalls `@MainActor`.
@Observable
@MainActor
final class SmartListsStore {
    private struct PersistedPayload: Codable {
        var scanSnapshot: GalleryScanSnapshot
        var customLists: [CustomPhotoList]
        var reviewedAssetIDsByMonth: [String: [String]]
        var customPersonNames: [String: String]?
        var protectedAssetIDs: [String]?
        var bookmarkedAssetIDs: [String]?
    }

    private enum StateKey: String, Hashable, CaseIterable {
        case latestSnapshot = "latest_snapshot"
        case customLists = "custom_lists"
        case reviewedMonths = "reviewed_months"
        case customPersonNames = "custom_person_names"
        case protectedIDs = "protected_ids"
        case bookmarkedIDs = "bookmarked_ids"
    }

    private(set) var scanSnapshot: GalleryScanSnapshot
    private(set) var customLists: [CustomPhotoList]
    private(set) var reviewedAssetIDsByMonth: [String: [String]]
    private(set) var protectedAssetIDs: Set<String>
    private(set) var bookmarkedAssetIDs: [String]

    private var customPersonNames: [String: String]
    private let userDefaults: UserDefaults
    private let storageKey: String
    private let database: ScanIndexDatabase?

    @ObservationIgnored private var reviewedAssetSetsByMonth: [String: Set<String>] = [:]
    @ObservationIgnored private var dirtyKeys: Set<StateKey> = []
    @ObservationIgnored private let ioQueue = DispatchQueue(
        label: "com.swipeclean.smartlists.io",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "com.swipeclean.smartlists.v1",
        database: ScanIndexDatabase? = nil,
        legacyJSONURL: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        let resolvedDatabase: ScanIndexDatabase?
        if let database {
            resolvedDatabase = database
        } else if userDefaults === UserDefaults.standard {
            resolvedDatabase = ScanIndexDatabase.shared
        } else {
            resolvedDatabase = nil
        }
        self.database = resolvedDatabase

        let decoder = JSONDecoder()

        if let db = resolvedDatabase {
            let legacyURL = legacyJSONURL ?? Self.makeLegacyStorageFileURL()
            db.migrateLegacyJSONIfNeeded(from: legacyURL)

            if let savedSnapshot = db.loadState(GalleryScanSnapshot.self, forKey: StateKey.latestSnapshot.rawValue) {
                self.scanSnapshot = savedSnapshot
                self.customLists = db.loadState([CustomPhotoList].self, forKey: StateKey.customLists.rawValue) ?? []
                self.reviewedAssetIDsByMonth = db.loadState([String: [String]].self, forKey: StateKey.reviewedMonths.rawValue) ?? [:]
                self.customPersonNames = db.loadState([String: String].self, forKey: StateKey.customPersonNames.rawValue) ?? [:]
                self.protectedAssetIDs = Set(db.loadState([String].self, forKey: StateKey.protectedIDs.rawValue) ?? [])
                self.bookmarkedAssetIDs = db.loadState([String].self, forKey: StateKey.bookmarkedIDs.rawValue) ?? []
            } else if userDefaults === UserDefaults.standard,
                      let legacyDefaults = Self.loadFromDefaults(userDefaults, key: storageKey, decoder: decoder) {
                self.scanSnapshot = legacyDefaults.scanSnapshot
                self.customLists = legacyDefaults.customLists
                self.reviewedAssetIDsByMonth = legacyDefaults.reviewedAssetIDsByMonth
                self.customPersonNames = legacyDefaults.customPersonNames ?? [:]
                self.protectedAssetIDs = Set(legacyDefaults.protectedAssetIDs ?? [])
                self.bookmarkedAssetIDs = legacyDefaults.bookmarkedAssetIDs ?? []
                userDefaults.removeObject(forKey: storageKey)
                persist(keys: Set(StateKey.allCases), debounced: false)
            } else {
                self.scanSnapshot = .empty
                self.customLists = db.loadState([CustomPhotoList].self, forKey: StateKey.customLists.rawValue) ?? []
                self.reviewedAssetIDsByMonth = db.loadState([String: [String]].self, forKey: StateKey.reviewedMonths.rawValue) ?? [:]
                self.customPersonNames = db.loadState([String: String].self, forKey: StateKey.customPersonNames.rawValue) ?? [:]
                self.protectedAssetIDs = Set(db.loadState([String].self, forKey: StateKey.protectedIDs.rawValue) ?? [])
                self.bookmarkedAssetIDs = db.loadState([String].self, forKey: StateKey.bookmarkedIDs.rawValue) ?? []
            }
        } else {
            if let loaded = Self.loadFromDefaults(userDefaults, key: storageKey, decoder: decoder) {
                self.scanSnapshot = loaded.scanSnapshot
                self.customLists = loaded.customLists
                self.reviewedAssetIDsByMonth = loaded.reviewedAssetIDsByMonth
                self.customPersonNames = loaded.customPersonNames ?? [:]
                self.protectedAssetIDs = Set(loaded.protectedAssetIDs ?? [])
                self.bookmarkedAssetIDs = loaded.bookmarkedAssetIDs ?? []
            } else {
                self.scanSnapshot = .empty
                self.customLists = []
                self.reviewedAssetIDsByMonth = [:]
                self.customPersonNames = [:]
                self.protectedAssetIDs = []
                self.bookmarkedAssetIDs = []
            }
        }

        rebuildReviewedSets()
    }

    var scanDatabase: ScanIndexDatabase? {
        database
    }

    // MARK: - Scan Snapshot

    func updateScanSnapshot(_ snapshot: GalleryScanSnapshot, persistToDisk: Bool = true) {
        var updated = snapshot
        if !customPersonNames.isEmpty {
            updated.personClusters = updated.personClusters.map { cluster in
                var copy = cluster
                if let customName = customPersonNames[cluster.id], !customName.isEmpty {
                    copy.name = customName
                }
                return copy
            }
        }
        if !protectedAssetIDs.isEmpty {
            updated.blurryAssetIDs.removeAll { protectedAssetIDs.contains($0) }
        }
        scanSnapshot = updated
        if persistToDisk {
            persist(keys: [.latestSnapshot], debounced: false)
        }
    }

    func mergeReceiptMetadata(_ entries: [String: ReceiptMetadata]) {
        guard !entries.isEmpty else { return }
        var map = scanSnapshot.receiptMetadataByID ?? [:]
        for (id, meta) in entries {
            map[id] = meta
        }
        scanSnapshot.receiptMetadataByID = map
        persist(keys: [.latestSnapshot], debounced: false)
    }

    func applyReceiptRevalidation(
        prunedIDs: Set<String>,
        metadataByID: [String: ReceiptMetadata]
    ) {
        if !prunedIDs.isEmpty {
            scanSnapshot.receiptsAssetIDs.removeAll { prunedIDs.contains($0) }
        }
        var map = scanSnapshot.receiptMetadataByID ?? [:]
        for id in prunedIDs {
            map.removeValue(forKey: id)
        }
        for (id, meta) in metadataByID {
            map[id] = meta
        }
        scanSnapshot.receiptMetadataByID = map.isEmpty ? nil : map
        persist(keys: [.latestSnapshot], debounced: false)
    }

    func clearScanCache() {
        scanSnapshot = .empty
        if let database {
            ioQueue.async {
                database.clearScanData()
            }
        }
        persist(keys: [.latestSnapshot], debounced: false)
    }

    func assetIDs(for smartKind: SmartListKind) -> [String] {
        switch smartKind {
        case .receiptsAndChecks:
            return scanSnapshot.receiptsAssetIDs
        case .blurryPhotos:
            return scanSnapshot.blurryAssetIDs
        case .notInAnyAlbum, .largestFiles, .livePhotos:
            return []
        }
    }

    // MARK: - Custom Lists

    @discardableResult
    func createCustomList(
        name: String,
        iconName: String = "folder.fill",
        initialAssetIDs: [String] = []
    ) -> CustomPhotoList {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "Untitled List" : trimmed

        var seen = Set<String>()
        let uniqueAssetIDs = initialAssetIDs.filter { seen.insert($0).inserted }

        let list = CustomPhotoList(
            name: resolvedName,
            iconName: iconName,
            assetIDs: uniqueAssetIDs
        )
        customLists.append(list)
        persist(keys: [.customLists], debounced: false)
        return list
    }

    func deleteCustomList(id: UUID) {
        let initialCount = customLists.count
        customLists.removeAll { $0.id == id }
        if customLists.count != initialCount {
            persist(keys: [.customLists], debounced: false)
        }
    }

    func renameCustomList(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = customLists.firstIndex(where: { $0.id == id }) else {
            return
        }
        customLists[index].name = trimmed
        persist(keys: [.customLists], debounced: false)
    }

    func addAsset(_ assetID: String, toList listID: UUID) {
        guard let index = customLists.firstIndex(where: { $0.id == listID }) else { return }
        guard !customLists[index].assetIDs.contains(assetID) else { return }
        customLists[index].assetIDs.append(assetID)
        persist(keys: [.customLists], debounced: false)
    }

    func removeAsset(_ assetID: String, fromList listID: UUID) {
        guard let index = customLists.firstIndex(where: { $0.id == listID }) else { return }
        let before = customLists[index].assetIDs.count
        customLists[index].assetIDs.removeAll { $0 == assetID }
        if customLists[index].assetIDs.count != before {
            persist(keys: [.customLists], debounced: false)
        }
    }

    // MARK: - Person Clusters

    func renamePersonCluster(id: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        customPersonNames[id] = trimmed
        if let index = scanSnapshot.personClusters.firstIndex(where: { $0.id == id }) {
            scanSnapshot.personClusters[index].name = trimmed
        }
        persist(keys: [.customPersonNames, .latestSnapshot], debounced: false)
    }

    func mergePersonClusters(sourceID: String, into targetID: String) {
        guard sourceID != targetID,
              let sourceIndex = scanSnapshot.personClusters.firstIndex(where: { $0.id == sourceID }),
              let targetIndex = scanSnapshot.personClusters.firstIndex(where: { $0.id == targetID }) else {
            return
        }

        let source = scanSnapshot.personClusters[sourceIndex]
        let target = scanSnapshot.personClusters[targetIndex]
        guard !source.isSpecialGroup, !target.isSpecialGroup else { return }

        var seen = Set(target.assetIDs)
        var mergedIDs = target.assetIDs
        for id in source.assetIDs where seen.insert(id).inserted {
            mergedIDs.append(id)
        }

        scanSnapshot.personClusters[targetIndex].assetIDs = mergedIDs
        if scanSnapshot.personClusters[targetIndex].coverAssetID == nil {
            scanSnapshot.personClusters[targetIndex].coverAssetID = mergedIDs.first
        }

        scanSnapshot.personClusters.remove(at: sourceIndex)
        customPersonNames.removeValue(forKey: sourceID)
        persist(keys: [.customPersonNames, .latestSnapshot], debounced: false)
    }

    // MARK: - Protected / Sensitive Photos & Decide Later Bookmarks

    func isProtected(_ assetID: String) -> Bool {
        protectedAssetIDs.contains(assetID)
    }

    @discardableResult
    func toggleProtected(assetID: String) -> Bool {
        let nowProtected = !protectedAssetIDs.contains(assetID)
        setProtected(nowProtected, for: assetID)
        return nowProtected
    }

    func setProtected(_ protected: Bool, for assetID: String) {
        var changedKeys: Set<StateKey> = [.protectedIDs]
        if protected {
            protectedAssetIDs.insert(assetID)
            let before = scanSnapshot.blurryAssetIDs.count
            scanSnapshot.blurryAssetIDs.removeAll { $0 == assetID }
            if scanSnapshot.blurryAssetIDs.count != before {
                changedKeys.insert(.latestSnapshot)
            }
        } else {
            protectedAssetIDs.remove(assetID)
        }
        if let database {
            ioQueue.async {
                database.setSensitive(protected, for: assetID)
            }
        }
        persist(keys: changedKeys, debounced: false)
    }

    func isBookmarked(_ assetID: String) -> Bool {
        bookmarkedAssetIDs.contains(assetID)
    }

    func bookmarkAsset(_ assetID: String) {
        guard !bookmarkedAssetIDs.contains(assetID) else { return }
        bookmarkedAssetIDs.insert(assetID, at: 0)
        persist(keys: [.bookmarkedIDs], debounced: false)
    }

    func unbookmarkAsset(_ assetID: String) {
        let before = bookmarkedAssetIDs.count
        bookmarkedAssetIDs.removeAll { $0 == assetID }
        if bookmarkedAssetIDs.count != before {
            persist(keys: [.bookmarkedIDs], debounced: false)
        }
    }

    // MARK: - Month Review Progress

    func markReviewed(assetID: String, monthID: String) {
        var set = reviewedAssetSetsByMonth[monthID] ?? []
        guard set.insert(assetID).inserted else { return }
        reviewedAssetSetsByMonth[monthID] = set
        var existing = reviewedAssetIDsByMonth[monthID] ?? []
        existing.append(assetID)
        reviewedAssetIDsByMonth[monthID] = existing
        persist(keys: [.reviewedMonths], debounced: true)
    }

    func monthCompletionProgress(monthID: String, totalCount: Int) -> Double {
        guard totalCount > 0 else { return 0 }
        let reviewedCount = reviewedAssetIDsByMonth[monthID]?.count ?? 0
        return min(1.0, max(0.0, Double(reviewedCount) / Double(totalCount)))
    }

    // MARK: - Deletion Pruning

    func removeDeletedAssets(ids: Set<String>) {
        guard !ids.isEmpty else { return }

        var changedKeys: Set<StateKey> = []

        let blurryBefore = scanSnapshot.blurryAssetIDs.count
        let receiptsBefore = scanSnapshot.receiptsAssetIDs.count
        let docsBefore = scanSnapshot.documentsAssetIDs.count
        let portraitsBefore = scanSnapshot.portraitsAssetIDs.count
        let dupesBefore = scanSnapshot.duplicateGroups
        let peopleBefore = scanSnapshot.personClusters

        scanSnapshot.blurryAssetIDs.removeAll { ids.contains($0) }
        scanSnapshot.receiptsAssetIDs.removeAll { ids.contains($0) }
        scanSnapshot.documentsAssetIDs.removeAll { ids.contains($0) }
        scanSnapshot.portraitsAssetIDs.removeAll { ids.contains($0) }
        if var metaMap = scanSnapshot.receiptMetadataByID {
            for id in ids {
                metaMap.removeValue(forKey: id)
            }
            scanSnapshot.receiptMetadataByID = metaMap.isEmpty ? nil : metaMap
        }

        var removedDuplicateBytes: Int64 = 0
        scanSnapshot.duplicateGroups = scanSnapshot.duplicateGroups.compactMap { group in
            let remaining = group.assetIDs.filter { !ids.contains($0) }
            guard remaining.count >= 2 else {
                removedDuplicateBytes += group.recoverableBytes
                return nil
            }

            var updated = group
            updated.assetIDs = remaining
            if ids.contains(group.bestAssetID) || !remaining.contains(group.bestAssetID) {
                updated.bestAssetID = remaining[0]
            }

            let oldDuplicateCount = max(1, group.assetIDs.count - 1)
            let newDuplicateCount = max(0, remaining.count - 1)
            if newDuplicateCount < oldDuplicateCount {
                let scaledBytes = (group.recoverableBytes * Int64(newDuplicateCount)) / Int64(oldDuplicateCount)
                removedDuplicateBytes += max(0, group.recoverableBytes - scaledBytes)
                updated.recoverableBytes = max(0, scaledBytes)
            }
            return updated
        }

        if scanSnapshot.duplicateGroups.isEmpty && scanSnapshot.blurryAssetIDs.isEmpty {
            scanSnapshot.cleanableBytesEstimate = 0
        } else {
            scanSnapshot.cleanableBytesEstimate = max(
                0,
                scanSnapshot.cleanableBytesEstimate - removedDuplicateBytes
            )
        }

        scanSnapshot.personClusters = scanSnapshot.personClusters.compactMap { cluster in
            let remaining = cluster.assetIDs.filter { !ids.contains($0) }
            guard !remaining.isEmpty else { return nil }

            var updated = cluster
            updated.assetIDs = remaining
            if let cover = cluster.coverAssetID, remaining.contains(cover) {
                updated.coverAssetID = cover
            } else {
                updated.coverAssetID = remaining.first
            }
            return updated
        }

        if scanSnapshot.blurryAssetIDs.count != blurryBefore
            || scanSnapshot.receiptsAssetIDs.count != receiptsBefore
            || scanSnapshot.documentsAssetIDs.count != docsBefore
            || scanSnapshot.portraitsAssetIDs.count != portraitsBefore
            || scanSnapshot.duplicateGroups != dupesBefore
            || scanSnapshot.personClusters != peopleBefore {
            changedKeys.insert(.latestSnapshot)
        }

        var customListChanged = false
        for index in customLists.indices {
            let before = customLists[index].assetIDs.count
            customLists[index].assetIDs.removeAll { ids.contains($0) }
            if customLists[index].assetIDs.count != before {
                customListChanged = true
            }
        }
        if customListChanged {
            changedKeys.insert(.customLists)
        }

        let protectedBefore = protectedAssetIDs.count
        protectedAssetIDs.subtract(ids)
        if protectedAssetIDs.count != protectedBefore {
            changedKeys.insert(.protectedIDs)
        }

        let bookmarkedBefore = bookmarkedAssetIDs.count
        bookmarkedAssetIDs.removeAll { ids.contains($0) }
        if bookmarkedAssetIDs.count != bookmarkedBefore {
            changedKeys.insert(.bookmarkedIDs)
        }

        var reviewedChanged = false
        for monthID in Array(reviewedAssetIDsByMonth.keys) {
            if var reviewed = reviewedAssetIDsByMonth[monthID] {
                let before = reviewed.count
                reviewed.removeAll { ids.contains($0) }
                if reviewed.count != before {
                    reviewedChanged = true
                    if reviewed.isEmpty {
                        reviewedAssetIDsByMonth.removeValue(forKey: monthID)
                        reviewedAssetSetsByMonth.removeValue(forKey: monthID)
                    } else {
                        reviewedAssetIDsByMonth[monthID] = reviewed
                        reviewedAssetSetsByMonth[monthID] = Set(reviewed)
                    }
                }
            }
        }
        if reviewedChanged {
            changedKeys.insert(.reviewedMonths)
        }

        if let database {
            let deletedList = Array(ids)
            ioQueue.async {
                database.deleteAssets(ids: deletedList)
            }
        }

        if !changedKeys.isEmpty {
            persist(keys: changedKeys, debounced: false)
        }
    }

    // MARK: - Persistence

    private func rebuildReviewedSets() {
        var map: [String: Set<String>] = [:]
        map.reserveCapacity(reviewedAssetIDsByMonth.count)
        for (monthID, ids) in reviewedAssetIDsByMonth {
            map[monthID] = Set(ids)
        }
        reviewedAssetSetsByMonth = map
    }

    private func currentPayload() -> PersistedPayload {
        PersistedPayload(
            scanSnapshot: scanSnapshot,
            customLists: customLists,
            reviewedAssetIDsByMonth: reviewedAssetIDsByMonth,
            customPersonNames: customPersonNames,
            protectedAssetIDs: Array(protectedAssetIDs).sorted(),
            bookmarkedAssetIDs: bookmarkedAssetIDs
        )
    }

    private func persist(keys: Set<StateKey> = Set(StateKey.allCases), debounced: Bool) {
        guard let database else {
            guard let data = try? JSONEncoder().encode(currentPayload()) else { return }
            userDefaults.set(data, forKey: storageKey)
            return
        }

        dirtyKeys.formUnion(keys)
        pendingSaveTask?.cancel()
        if debounced {
            pendingSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self else { return }
                self.flushDirtyKeys(to: database)
            }
        } else {
            flushDirtyKeys(to: database)
        }
    }

    private func flushDirtyKeys(to database: ScanIndexDatabase) {
        let keysToWrite = dirtyKeys
        dirtyKeys.removeAll()
        guard !keysToWrite.isEmpty else { return }

        let snapshotVal = keysToWrite.contains(.latestSnapshot) ? scanSnapshot : nil
        let customListsVal = keysToWrite.contains(.customLists) ? customLists : nil
        let reviewedVal = keysToWrite.contains(.reviewedMonths) ? reviewedAssetIDsByMonth : nil
        let personNamesVal = keysToWrite.contains(.customPersonNames) ? customPersonNames : nil
        let protectedVal = keysToWrite.contains(.protectedIDs) ? Array(protectedAssetIDs).sorted() : nil
        let bookmarkedVal = keysToWrite.contains(.bookmarkedIDs) ? bookmarkedAssetIDs : nil

        ioQueue.async {
            if let snapshotVal {
                database.saveState(snapshotVal, forKey: StateKey.latestSnapshot.rawValue)
            }
            if let customListsVal {
                database.saveState(customListsVal, forKey: StateKey.customLists.rawValue)
            }
            if let reviewedVal {
                database.saveState(reviewedVal, forKey: StateKey.reviewedMonths.rawValue)
            }
            if let personNamesVal {
                database.saveState(personNamesVal, forKey: StateKey.customPersonNames.rawValue)
            }
            if let protectedVal {
                database.saveState(protectedVal, forKey: StateKey.protectedIDs.rawValue)
            }
            if let bookmarkedVal {
                database.saveState(bookmarkedVal, forKey: StateKey.bookmarkedIDs.rawValue)
            }
        }
    }

    private static func makeLegacyStorageFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("SwipeClean", isDirectory: true)
            .appendingPathComponent("smartlists.json")
    }

    private static func loadFromDefaults(
        _ userDefaults: UserDefaults,
        key: String,
        decoder: JSONDecoder
    ) -> PersistedPayload? {
        guard
            let data = userDefaults.data(forKey: key),
            let decoded = try? decoder.decode(PersistedPayload.self, from: data)
        else {
            return nil
        }
        return decoded
    }
}
