import Compression
import Foundation
import SQLite3
import Vision

/// Persisted per-asset scan metrics stored in the local SQLite WAL index.
struct IndexedAssetRecord: Sendable, Equatable {
    let localIdentifier: String
    let creationDate: Date?
    let modificationDate: Date?
    let aspectRatio: Double
    let resolutionScore: Double
    let fileSize: Int64
    let dHash: UInt64
    let compressedFeaturePrint: Data?
    let blurScore: Double?
    let isBlurry: Bool
    let aestheticsScore: Float?
    let isUtility: Bool
    let receiptScore: Int
    let isReceipt: Bool
    let isDocument: Bool
    let isScreenshot: Bool
    let isSensitive: Bool
    let ocrTokens: [String]
    let receiptMetadata: ReceiptMetadata?
    let scanVersion: Int
    let updatedAt: Date

    init(
        localIdentifier: String,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        aspectRatio: Double = 1.0,
        resolutionScore: Double = 0,
        fileSize: Int64 = 0,
        dHash: UInt64 = 0,
        compressedFeaturePrint: Data? = nil,
        blurScore: Double? = nil,
        isBlurry: Bool = false,
        aestheticsScore: Float? = nil,
        isUtility: Bool = false,
        receiptScore: Int = 0,
        isReceipt: Bool = false,
        isDocument: Bool = false,
        isScreenshot: Bool = false,
        isSensitive: Bool = false,
        ocrTokens: [String] = [],
        receiptMetadata: ReceiptMetadata? = nil,
        scanVersion: Int = GalleryScanSnapshot.currentSchemaVersion,
        updatedAt: Date = Date()
    ) {
        self.localIdentifier = localIdentifier
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.aspectRatio = aspectRatio
        self.resolutionScore = resolutionScore
        self.fileSize = max(0, fileSize)
        self.dHash = dHash
        self.compressedFeaturePrint = compressedFeaturePrint
        self.blurScore = blurScore
        self.isBlurry = isBlurry
        self.aestheticsScore = aestheticsScore
        self.isUtility = isUtility
        self.receiptScore = receiptScore
        self.isReceipt = isReceipt
        self.isDocument = isDocument
        self.isScreenshot = isScreenshot
        self.isSensitive = isSensitive
        self.ocrTokens = ocrTokens
        self.receiptMetadata = receiptMetadata
        self.scanVersion = scanVersion
        self.updatedAt = updatedAt
    }
}

/// Lightweight metadata used for fast delta diffing without loading BLOBs into memory.
struct IndexedAssetMeta: Sendable, Equatable {
    let localIdentifier: String
    let modificationTimestamp: TimeInterval?
    let scanVersion: Int
    let fileSize: Int64
}

/// Resumable scan checkpoint saved every 50–100 processed assets and on pause/interruption.
struct ScanCheckpoint: Codable, Sendable, Equatable {
    var scanVersion: Int
    var phase: String
    var processedCount: Int
    var totalCount: Int
    var lastAssetID: String?
    var isIncomplete: Bool
    var pauseReason: String?
    var updatedAt: Date

    init(
        scanVersion: Int = GalleryScanSnapshot.currentSchemaVersion,
        phase: String = "idle",
        processedCount: Int = 0,
        totalCount: Int = 0,
        lastAssetID: String? = nil,
        isIncomplete: Bool = false,
        pauseReason: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.scanVersion = scanVersion
        self.phase = phase
        self.processedCount = max(0, processedCount)
        self.totalCount = max(0, totalCount)
        self.lastAssetID = lastAssetID
        self.isIncomplete = isIncomplete
        self.pauseReason = pauseReason
        self.updatedAt = updatedAt
    }
}

/// Result returned after one-time migration from legacy Application Support JSON storage.
struct LegacyJSONMigrationPayload: Codable, Sendable {
    var scanSnapshot: GalleryScanSnapshot
    var customLists: [CustomPhotoList]
    var reviewedAssetIDsByMonth: [String: [String]]
    var customPersonNames: [String: String]?
    var protectedAssetIDs: [String]?
    var bookmarkedAssetIDs: [String]?
}

/// Low-overhead native SQLite3 (WAL mode) persistence layer replacing monolithic JSON scan storage.
/// Keeps memory usage under ~2 MB on 3–4 GB RAM devices while supporting batch checkpoints,
/// delta indexing via `modificationDate`, and compressed `VNFeaturePrintObservation` storage.
final class ScanIndexDatabase: @unchecked Sendable {
    static let shared = ScanIndexDatabase(url: ScanIndexDatabase.defaultDatabaseURL())

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let checkpointKey = "scan_checkpoint_v1"

    let databaseURL: URL?

    private let queue = DispatchQueue(
        label: "com.swipeclean.scanindex.sqlite",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private var db: OpaquePointer?

    /// Opens an on-disk SQLite WAL database at `url`, or an in-memory database when `url == nil`.
    init(url: URL?) {
        self.databaseURL = url
        queue.sync {
            self.openAndPrepareDatabase(at: url)
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("SwipeClean", isDirectory: true)
            .appendingPathComponent("scan_index.sqlite")
    }

    // MARK: - Schema Setup

    private func openAndPrepareDatabase(at url: URL?) {
        let path: String
        if let url {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            path = url.path
        } else {
            path = ":memory:"
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            if let handle { sqlite3_close_v2(handle) }
            // Recovery: if an existing file is corrupt, reset cleanly so the app never crashes.
            if let url {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(atPath: url.path + "-wal")
                try? FileManager.default.removeItem(atPath: url.path + "-shm")
                if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
                    if let handle { sqlite3_close_v2(handle) }
                    return
                }
            } else {
                return
            }
        }
        self.db = handle

        execute("PRAGMA journal_mode = WAL;")
        execute("PRAGMA synchronous = NORMAL;")
        execute("PRAGMA temp_store = MEMORY;")
        execute("PRAGMA cache_size = -2000;")
        execute("PRAGMA busy_timeout = 3000;")

        execute("""
            CREATE TABLE IF NOT EXISTS asset_scan_index (
                local_identifier TEXT PRIMARY KEY NOT NULL,
                creation_date REAL,
                modification_date REAL,
                aspect_ratio REAL NOT NULL DEFAULT 1.0,
                resolution_score REAL NOT NULL DEFAULT 0,
                file_size INTEGER NOT NULL DEFAULT 0,
                d_hash INTEGER NOT NULL DEFAULT 0,
                feature_print_data BLOB,
                blur_score REAL,
                is_blurry INTEGER NOT NULL DEFAULT 0,
                aesthetics_score REAL,
                is_utility INTEGER NOT NULL DEFAULT 0,
                receipt_score INTEGER NOT NULL DEFAULT 0,
                is_receipt INTEGER NOT NULL DEFAULT 0,
                is_document INTEGER NOT NULL DEFAULT 0,
                is_screenshot INTEGER NOT NULL DEFAULT 0,
                is_sensitive INTEGER NOT NULL DEFAULT 0,
                ocr_tokens TEXT,
                receipt_metadata TEXT,
                scan_version INTEGER NOT NULL DEFAULT 1,
                updated_at REAL NOT NULL
            );
            """)

        // Safe additive column migration for existing v5 SQLite databases.
        execute("ALTER TABLE asset_scan_index ADD COLUMN receipt_metadata TEXT;")

        execute("CREATE INDEX IF NOT EXISTS idx_asset_scan_version ON asset_scan_index(scan_version);")
        execute("CREATE INDEX IF NOT EXISTS idx_asset_flags ON asset_scan_index(is_screenshot, is_receipt, is_blurry, is_sensitive);")
        execute("CREATE INDEX IF NOT EXISTS idx_asset_creation_date ON asset_scan_index(creation_date DESC);")
        execute("CREATE INDEX IF NOT EXISTS idx_asset_file_size ON asset_scan_index(file_size DESC);")

        execute("""
            CREATE TABLE IF NOT EXISTS scan_checkpoints (
                key TEXT PRIMARY KEY NOT NULL,
                value BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            """)

        execute("""
            CREATE TABLE IF NOT EXISTS app_state_kv (
                key TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            """)
    }

    // MARK: - Batch Asset Upsert & Delta Queries

    func upsertRecords(_ records: [IndexedAssetRecord]) {
        guard !records.isEmpty else { return }
        queue.sync {
            guard let db else { return }
            execute("BEGIN IMMEDIATE TRANSACTION;")

            let sql = """
                INSERT INTO asset_scan_index (
                    local_identifier, creation_date, modification_date, aspect_ratio,
                    resolution_score, file_size, d_hash, feature_print_data,
                    blur_score, is_blurry, aesthetics_score, is_utility,
                    receipt_score, is_receipt, is_document, is_screenshot,
                    is_sensitive, ocr_tokens, receipt_metadata, scan_version, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(local_identifier) DO UPDATE SET
                    creation_date = excluded.creation_date,
                    modification_date = excluded.modification_date,
                    aspect_ratio = excluded.aspect_ratio,
                    resolution_score = excluded.resolution_score,
                    file_size = CASE WHEN excluded.file_size > 0 THEN excluded.file_size ELSE asset_scan_index.file_size END,
                    d_hash = excluded.d_hash,
                    feature_print_data = COALESCE(excluded.feature_print_data, asset_scan_index.feature_print_data),
                    blur_score = excluded.blur_score,
                    is_blurry = excluded.is_blurry,
                    aesthetics_score = excluded.aesthetics_score,
                    is_utility = excluded.is_utility,
                    receipt_score = excluded.receipt_score,
                    is_receipt = excluded.is_receipt,
                    is_document = excluded.is_document,
                    is_screenshot = excluded.is_screenshot,
                    is_sensitive = MAX(asset_scan_index.is_sensitive, excluded.is_sensitive),
                    ocr_tokens = excluded.ocr_tokens,
                    receipt_metadata = COALESCE(excluded.receipt_metadata, asset_scan_index.receipt_metadata),
                    scan_version = excluded.scan_version,
                    updated_at = excluded.updated_at;
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                execute("ROLLBACK;")
                return
            }
            defer { sqlite3_finalize(stmt) }

            let encoder = JSONEncoder()
            for record in records {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                bindText(stmt, index: 1, value: record.localIdentifier)
                bindOptionalDouble(stmt, index: 2, value: record.creationDate?.timeIntervalSince1970)
                bindOptionalDouble(stmt, index: 3, value: record.modificationDate?.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 4, record.aspectRatio)
                sqlite3_bind_double(stmt, 5, record.resolutionScore)
                sqlite3_bind_int64(stmt, 6, record.fileSize)
                sqlite3_bind_int64(stmt, 7, Int64(bitPattern: record.dHash))
                bindOptionalBlob(stmt, index: 8, data: record.compressedFeaturePrint)
                bindOptionalDouble(stmt, index: 9, value: record.blurScore)
                sqlite3_bind_int(stmt, 10, record.isBlurry ? 1 : 0)
                bindOptionalDouble(stmt, index: 11, value: record.aestheticsScore.map(Double.init))
                sqlite3_bind_int(stmt, 12, record.isUtility ? 1 : 0)
                sqlite3_bind_int(stmt, 13, Int32(record.receiptScore))
                sqlite3_bind_int(stmt, 14, record.isReceipt ? 1 : 0)
                sqlite3_bind_int(stmt, 15, record.isDocument ? 1 : 0)
                sqlite3_bind_int(stmt, 16, record.isScreenshot ? 1 : 0)
                sqlite3_bind_int(stmt, 17, record.isSensitive ? 1 : 0)
                if record.ocrTokens.isEmpty {
                    sqlite3_bind_null(stmt, 18)
                } else {
                    bindText(stmt, index: 18, value: record.ocrTokens.joined(separator: " "))
                }
                if let receiptMeta = record.receiptMetadata,
                   let metaData = try? encoder.encode(receiptMeta),
                   let metaString = String(data: metaData, encoding: .utf8) {
                    bindText(stmt, index: 19, value: metaString)
                } else {
                    sqlite3_bind_null(stmt, 19)
                }
                sqlite3_bind_int(stmt, 20, Int32(record.scanVersion))
                sqlite3_bind_double(stmt, 21, record.updatedAt.timeIntervalSince1970)

                sqlite3_step(stmt)
            }

            execute("COMMIT;")
        }
    }

    func updateCachedFileSizes(_ sizesByID: [String: Int64]) {
        guard !sizesByID.isEmpty else { return }
        queue.sync {
            guard let db else { return }
            execute("BEGIN IMMEDIATE TRANSACTION;")
            let sql = "UPDATE asset_scan_index SET file_size = ? WHERE local_identifier = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                execute("ROLLBACK;")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for (id, bytes) in sizesByID where bytes > 0 {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, bytes)
                bindText(stmt, index: 2, value: id)
                sqlite3_step(stmt)
            }
            execute("COMMIT;")
        }
    }

    /// Lightweight metadata map for delta indexing: skips BLOB columns to keep memory tiny.
    func fetchIndexMetadata() -> [String: IndexedAssetMeta] {
        queue.sync {
            guard let db else { return [:] }
            let sql = "SELECT local_identifier, modification_date, scan_version, file_size FROM asset_scan_index;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return [:]
            }
            defer { sqlite3_finalize(stmt) }

            var map: [String: IndexedAssetMeta] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = readText(stmt, column: 0) else { continue }
                let modDate = readOptionalDouble(stmt, column: 1)
                let version = Int(sqlite3_column_int(stmt, 2))
                let size = sqlite3_column_int64(stmt, 3)
                map[id] = IndexedAssetMeta(
                    localIdentifier: id,
                    modificationTimestamp: modDate,
                    scanVersion: version,
                    fileSize: size
                )
            }
            return map
        }
    }

    /// Pure delta-check helper determining whether an asset needs Vision re-analysis.
    static func needsIndexing(
        existing: IndexedAssetMeta?,
        assetModificationDate: Date?,
        targetScanVersion: Int
    ) -> Bool {
        guard let existing else { return true }
        guard existing.scanVersion >= targetScanVersion else { return true }
        switch (existing.modificationTimestamp, assetModificationDate?.timeIntervalSince1970) {
        case (nil, nil):
            return false
        case let (stored?, current?):
            return abs(stored - current) > 1.0
        default:
            return true
        }
    }

    /// Reads indexed records ordered by newest `creation_date` first.
    func fetchRecords(
        isScreenshot: Bool? = nil,
        scanVersionAtLeast minVersion: Int = 0,
        limit: Int? = nil
    ) -> [IndexedAssetRecord] {
        queue.sync {
            guard let db else { return [] }
            var clauses: [String] = []
            if let isScreenshot {
                clauses.append("is_screenshot = \(isScreenshot ? 1 : 0)")
            }
            if minVersion > 0 {
                clauses.append("scan_version >= \(minVersion)")
            }
            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let limitClause = limit.map { "LIMIT \(max(0, $0))" } ?? ""
            let sql = """
                SELECT
                    local_identifier, creation_date, modification_date, aspect_ratio,
                    resolution_score, file_size, d_hash, feature_print_data,
                    blur_score, is_blurry, aesthetics_score, is_utility,
                    receipt_score, is_receipt, is_document, is_screenshot,
                    is_sensitive, ocr_tokens, receipt_metadata, scan_version, updated_at
                FROM asset_scan_index
                \(whereClause)
                ORDER BY COALESCE(creation_date, 0) DESC, local_identifier ASC
                \(limitClause);
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return []
            }
            defer { sqlite3_finalize(stmt) }

            let decoder = JSONDecoder()
            var records: [IndexedAssetRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let record = decodeRecord(from: stmt, decoder: decoder) {
                    records.append(record)
                }
            }
            return records
        }
    }

    /// Reads specific indexed records by primary key `local_identifier` in safe SQLite bind chunks.
    func fetchRecords(forIDs ids: [String]) -> [IndexedAssetRecord] {
        guard !ids.isEmpty else { return [] }
        return queue.sync {
            guard let db else { return [] }
            let decoder = JSONDecoder()
            var results: [IndexedAssetRecord] = []
            results.reserveCapacity(ids.count)
            let chunkSize = 400
            var start = 0
            while start < ids.count {
                let end = min(ids.count, start + chunkSize)
                let chunk = Array(ids[start..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                    SELECT
                        local_identifier, creation_date, modification_date, aspect_ratio,
                        resolution_score, file_size, d_hash, feature_print_data,
                        blur_score, is_blurry, aesthetics_score, is_utility,
                        receipt_score, is_receipt, is_document, is_screenshot,
                        is_sensitive, ocr_tokens, receipt_metadata, scan_version, updated_at
                    FROM asset_scan_index
                    WHERE local_identifier IN (\(placeholders));
                    """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    for (idx, id) in chunk.enumerated() {
                        sqlite3_bind_text(stmt, Int32(idx + 1), id, -1, Self.sqliteTransient)
                    }
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let record = decodeRecord(from: stmt, decoder: decoder) {
                            results.append(record)
                        }
                    }
                }
                start = end
            }
            return results
        }
    }

    private func decodeRecord(from stmt: OpaquePointer, decoder: JSONDecoder) -> IndexedAssetRecord? {
        guard let id = readText(stmt, column: 0) else { return nil }
        let creationDate = readOptionalDouble(stmt, column: 1).map { Date(timeIntervalSince1970: $0) }
        let modDate = readOptionalDouble(stmt, column: 2).map { Date(timeIntervalSince1970: $0) }
        let aspectRatio = sqlite3_column_double(stmt, 3)
        let resolutionScore = sqlite3_column_double(stmt, 4)
        let fileSize = sqlite3_column_int64(stmt, 5)
        let dHash = UInt64(bitPattern: sqlite3_column_int64(stmt, 6))
        let fpData = readOptionalBlob(stmt, column: 7)
        let blurScore = readOptionalDouble(stmt, column: 8)
        let isBlurry = sqlite3_column_int(stmt, 9) != 0
        let aestheticsScore = readOptionalDouble(stmt, column: 10).map(Float.init)
        let isUtility = sqlite3_column_int(stmt, 11) != 0
        let receiptScore = Int(sqlite3_column_int(stmt, 12))
        let isReceipt = sqlite3_column_int(stmt, 13) != 0
        let isDocument = sqlite3_column_int(stmt, 14) != 0
        let isSS = sqlite3_column_int(stmt, 15) != 0
        let isSensitive = sqlite3_column_int(stmt, 16) != 0
        let tokensText = readText(stmt, column: 17) ?? ""
        let tokens = tokensText.isEmpty ? [] : tokensText.split(separator: " ").map(String.init)
        let receiptMeta: ReceiptMetadata?
        if let metaStr = readText(stmt, column: 18), let metaData = metaStr.data(using: .utf8) {
            receiptMeta = try? decoder.decode(ReceiptMetadata.self, from: metaData)
        } else {
            receiptMeta = nil
        }
        let version = Int(sqlite3_column_int(stmt, 19))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 20))

        return IndexedAssetRecord(
            localIdentifier: id,
            creationDate: creationDate,
            modificationDate: modDate,
            aspectRatio: aspectRatio,
            resolutionScore: resolutionScore,
            fileSize: fileSize,
            dHash: dHash,
            compressedFeaturePrint: fpData,
            blurScore: blurScore,
            isBlurry: isBlurry,
            aestheticsScore: aestheticsScore,
            isUtility: isUtility,
            receiptScore: receiptScore,
            isReceipt: isReceipt,
            isDocument: isDocument,
            isScreenshot: isSS,
            isSensitive: isSensitive,
            ocrTokens: tokens,
            receiptMetadata: receiptMeta,
            scanVersion: version,
            updatedAt: updatedAt
        )
    }

    func totalIndexedCount() -> Int {
        queue.sync {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM asset_scan_index;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    /// Lightweight mid-scan query skipping BLOB decompression so progress updates never spike RAM.
    func fetchLightweightSummaryFlags() -> (scannedCount: Int, blurryIDs: [String], receiptsIDs: [String], documentsIDs: [String]) {
        queue.sync {
            guard let db else { return (0, [], [], []) }
            let sql = """
                SELECT local_identifier, is_blurry, is_receipt, is_document, is_screenshot, is_sensitive
                FROM asset_scan_index
                ORDER BY COALESCE(creation_date, 0) DESC, local_identifier ASC;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return (0, [], [], [])
            }
            defer { sqlite3_finalize(stmt) }

            var total = 0
            var blurry: [String] = []
            var receipts: [String] = []
            var docs: [String] = []

            while sqlite3_step(stmt) == SQLITE_ROW {
                total += 1
                guard let id = readText(stmt, column: 0) else { continue }
                let isBlurry = sqlite3_column_int(stmt, 1) != 0
                let isReceipt = sqlite3_column_int(stmt, 2) != 0
                let isDoc = sqlite3_column_int(stmt, 3) != 0
                let isSS = sqlite3_column_int(stmt, 4) != 0
                let isSensitive = sqlite3_column_int(stmt, 5) != 0

                if isBlurry && !isSS && !isSensitive {
                    blurry.append(id)
                }
                if isReceipt {
                    receipts.append(id)
                } else if isDoc {
                    docs.append(id)
                }
            }
            return (total, blurry, receipts, docs)
        }
    }

    @discardableResult
    func deleteAssets(ids: [String]) -> Int {
        guard !ids.isEmpty else { return 0 }
        return queue.sync {
            guard let db else { return 0 }
            execute("BEGIN IMMEDIATE TRANSACTION;")
            let sql = "DELETE FROM asset_scan_index WHERE local_identifier = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                execute("ROLLBACK;")
                return 0
            }
            defer { sqlite3_finalize(stmt) }

            var deleted = 0
            for id in ids {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, index: 1, value: id)
                if sqlite3_step(stmt) == SQLITE_DONE {
                    deleted += Int(sqlite3_changes(db))
                }
            }
            execute("COMMIT;")
            return deleted
        }
    }

    /// Removes any indexed rows whose `localIdentifier` is no longer present in Apple Photos.
    @discardableResult
    func purgeDeletedAssets(validIDs: Set<String>) -> Int {
        let indexedIDs = Array(fetchIndexMetadata().keys)
        let staleIDs = indexedIDs.filter { !validIDs.contains($0) }
        guard !staleIDs.isEmpty else { return 0 }
        return deleteAssets(ids: staleIDs)
    }

    func setSensitive(_ isSensitive: Bool, for assetID: String) {
        queue.sync {
            guard let db else { return }
            let sql = "UPDATE asset_scan_index SET is_sensitive = ? WHERE local_identifier = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, isSensitive ? 1 : 0)
            bindText(stmt, index: 2, value: assetID)
            sqlite3_step(stmt)
        }
    }

    func clearScanData() {
        queue.sync {
            execute("BEGIN IMMEDIATE TRANSACTION;")
            execute("DELETE FROM asset_scan_index;")
            execute("DELETE FROM scan_checkpoints;")
            execute("DELETE FROM app_state_kv WHERE key = 'latest_snapshot';")
            execute("COMMIT;")
        }
    }

    // MARK: - Checkpointing (Resumable Scans)

    func saveCheckpoint(_ checkpoint: ScanCheckpoint) {
        guard let data = try? JSONEncoder().encode(checkpoint) else { return }
        queue.sync {
            guard let db else { return }
            let sql = """
                INSERT INTO scan_checkpoints (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: Self.checkpointKey)
            bindOptionalBlob(stmt, index: 2, data: data)
            sqlite3_bind_double(stmt, 3, checkpoint.updatedAt.timeIntervalSince1970)
            sqlite3_step(stmt)
        }
    }

    func loadCheckpoint() -> ScanCheckpoint? {
        queue.sync {
            guard let db else { return nil }
            let sql = "SELECT value FROM scan_checkpoints WHERE key = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: Self.checkpointKey)
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let data = readOptionalBlob(stmt, column: 0) else {
                return nil
            }
            return try? JSONDecoder().decode(ScanCheckpoint.self, from: data)
        }
    }

    func clearCheckpoint() {
        queue.sync {
            guard let db else { return }
            let sql = "DELETE FROM scan_checkpoints WHERE key = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: Self.checkpointKey)
            sqlite3_step(stmt)
        }
    }

    // MARK: - Structured App State KV (Replaces Monolithic smartlists.json)

    func saveState<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        queue.sync {
            guard let db else { return }
            let sql = """
                INSERT INTO app_state_kv (key, payload, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET payload = excluded.payload, updated_at = excluded.updated_at;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: key)
            bindOptionalBlob(stmt, index: 2, data: data)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
        }
    }

    func loadState<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        queue.sync {
            guard let db else { return nil }
            let sql = "SELECT payload FROM app_state_kv WHERE key = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: key)
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let data = readOptionalBlob(stmt, column: 0) else {
                return nil
            }
            return try? JSONDecoder().decode(type, from: data)
        }
    }

    /// One-time safe migration from legacy `smartlists.json` into SQLite KV tables.
    /// Corrupt JSON files are archived/removed cleanly without crashing.
    @discardableResult
    func migrateLegacyJSONIfNeeded(from legacyFileURL: URL) -> LegacyJSONMigrationPayload? {
        guard FileManager.default.fileExists(atPath: legacyFileURL.path) else {
            return nil
        }

        let alreadyMigrated = loadState(Bool.self, forKey: "legacy_json_migrated_v1") ?? false
        if alreadyMigrated {
            try? FileManager.default.removeItem(at: legacyFileURL)
            return nil
        }

        let decoded: LegacyJSONMigrationPayload?
        if let raw = try? Data(contentsOf: legacyFileURL),
           let payload = try? JSONDecoder().decode(LegacyJSONMigrationPayload.self, from: raw) {
            saveState(payload.scanSnapshot, forKey: "latest_snapshot")
            saveState(payload.customLists, forKey: "custom_lists")
            saveState(payload.reviewedAssetIDsByMonth, forKey: "reviewed_months")
            saveState(payload.customPersonNames ?? [:], forKey: "custom_person_names")
            saveState(payload.protectedAssetIDs ?? [], forKey: "protected_ids")
            saveState(payload.bookmarkedAssetIDs ?? [], forKey: "bookmarked_ids")
            decoded = payload
        } else {
            decoded = nil
        }

        saveState(true, forKey: "legacy_json_migrated_v1")
        try? FileManager.default.removeItem(at: legacyFileURL)
        return decoded
    }

    // MARK: - FeaturePrint LZFSE Compression Helpers

    static func compressFeaturePrint(_ observation: VNFeaturePrintObservation) -> Data? {
        guard let archived = try? NSKeyedArchiver.archivedData(
            withRootObject: observation,
            requiringSecureCoding: true
        ) else {
            return nil
        }
        return compressLZFSE(archived)
    }

    static func decompressFeaturePrint(_ compressed: Data) -> VNFeaturePrintObservation? {
        guard let raw = decompressLZFSE(compressed) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: VNFeaturePrintObservation.self,
            from: raw
        )
    }

    static func compressLZFSE(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var originalSize = UInt32(data.count).littleEndian
        let dstCapacity = max(64, data.count + 64)
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)

        let compressedSize: Int = data.withUnsafeBytes { srcPtr in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                &dstBuffer,
                dstCapacity,
                base,
                data.count,
                nil,
                COMPRESSION_LZFSE
            )
        }

        guard compressedSize > 0 else { return nil }
        var output = Data(capacity: 4 + compressedSize)
        withUnsafeBytes(of: &originalSize) { output.append(contentsOf: $0) }
        output.append(dstBuffer, count: compressedSize)
        return output
    }

    static func decompressLZFSE(_ compressed: Data) -> Data? {
        guard compressed.count > 4 else { return nil }
        let originalSize: Int = compressed.prefix(4).withUnsafeBytes { ptr in
            Int(UInt32(littleEndian: ptr.load(as: UInt32.self)))
        }
        guard originalSize > 0, originalSize < 4_000_000 else { return nil }

        var dstBuffer = [UInt8](repeating: 0, count: originalSize)
        let payload = compressed.dropFirst(4)
        let decodedSize: Int = payload.withUnsafeBytes { srcPtr in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                &dstBuffer,
                originalSize,
                base,
                payload.count,
                nil,
                COMPRESSION_LZFSE
            )
        }

        guard decodedSize == originalSize else { return nil }
        return Data(dstBuffer)
    }

    // MARK: - SQLite C Binding Helpers

    private func execute(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, Self.sqliteTransient)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, index: Int32, value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, index: Int32, data: Data?) {
        guard let data, !data.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        data.withUnsafeBytes { rawPtr in
            sqlite3_bind_blob(stmt, index, rawPtr.baseAddress, Int32(data.count), Self.sqliteTransient)
        }
    }

    private func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, column) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func readOptionalDouble(_ stmt: OpaquePointer, column: Int32) -> Double? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, column)
    }

    private func readOptionalBlob(_ stmt: OpaquePointer, column: Int32) -> Data? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, column) else {
            return nil
        }
        let length = Int(sqlite3_column_bytes(stmt, column))
        guard length > 0 else { return nil }
        return Data(bytes: bytes, count: length)
    }
}
