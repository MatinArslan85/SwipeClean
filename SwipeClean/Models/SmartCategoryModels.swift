import Foundation

/// Actionable Vision- and PhotoKit-powered smart categories shown in the Lists hub.
enum SmartListKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case receiptsAndChecks
    case notInAnyAlbum
    case largestFiles
    case livePhotos
    case blurryPhotos

    var id: String { rawValue }

    var title: String {
        switch self {
        case .receiptsAndChecks:
            return String(localized: "Receipts & Checks")
        case .notInAnyAlbum:
            return String(localized: "Not in Any Album")
        case .largestFiles:
            return String(localized: "Largest Files")
        case .livePhotos:
            return String(localized: "Live Photos")
        case .blurryPhotos:
            return String(localized: "Blurry Photos")
        }
    }

    var subtitle: String {
        switch self {
        case .receiptsAndChecks:
            return String(localized: "Bills, bank slips & receipts")
        case .notInAnyAlbum:
            return String(localized: "Unorganized library items")
        case .largestFiles:
            return String(localized: "Biggest space savers first")
        case .livePhotos:
            return String(localized: "Motion photos taking extra space")
        case .blurryPhotos:
            return String(localized: "Low-sharpness candidates")
        }
    }

    var icon: String {
        switch self {
        case .receiptsAndChecks:
            return "doc.text.viewfinder"
        case .notInAnyAlbum:
            return "rectangle.stack.badge.minus"
        case .largestFiles:
            return "externaldrive.fill.badge.minus"
        case .livePhotos:
            return "livephoto"
        case .blurryPhotos:
            return "camera.filters"
        }
    }
}

/// Face-clustered person or special people group (e.g., Selfies, Groups).
struct PersonCluster: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var assetIDs: [String]
    var coverAssetID: String?
    var isSpecialGroup: Bool

    init(
        id: String,
        name: String,
        assetIDs: [String],
        coverAssetID: String? = nil,
        isSpecialGroup: Bool = false
    ) {
        self.id = id
        self.name = name
        self.assetIDs = assetIDs
        self.coverAssetID = coverAssetID ?? assetIDs.first
        self.isSpecialGroup = isSpecialGroup
    }
}

/// Group of exact or visually similar photos with a recommended "Best Shot" kept safe.
struct DuplicateGroup: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var isExact: Bool
    var bestAssetID: String
    var bestShotReason: String?
    var assetIDs: [String]
    var recoverableBytes: Int64

    init(
        id: String,
        isExact: Bool,
        bestAssetID: String,
        bestShotReason: String? = nil,
        assetIDs: [String],
        recoverableBytes: Int64 = 0
    ) {
        self.id = id
        self.isExact = isExact
        self.bestAssetID = bestAssetID
        self.bestShotReason = bestShotReason
        self.assetIDs = assetIDs
        self.recoverableBytes = max(0, recoverableBytes)
    }

    var duplicateAssetIDs: [String] {
        assetIDs.filter { $0 != bestAssetID }
    }
}

/// User-created custom list of photo asset identifiers.
struct CustomPhotoList: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var iconName: String
    var assetIDs: [String]
    let createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        iconName: String = "folder.fill",
        assetIDs: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.assetIDs = assetIDs
        self.createdAt = createdAt
    }
}

/// Persisted snapshot produced by `GalleryScannerService`.
struct GalleryScanSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 5

    var scanSchemaVersion: Int?
    var lastScannedAt: Date?
    var scannedAssetCount: Int
    var duplicateGroups: [DuplicateGroup]
    var blurryAssetIDs: [String]
    var receiptsAssetIDs: [String]
    var documentsAssetIDs: [String]
    var portraitsAssetIDs: [String]
    var personClusters: [PersonCluster]
    var cleanableBytesEstimate: Int64
    var receiptMetadataByID: [String: ReceiptMetadata]?

    init(
        scanSchemaVersion: Int? = nil,
        lastScannedAt: Date? = nil,
        scannedAssetCount: Int = 0,
        duplicateGroups: [DuplicateGroup] = [],
        blurryAssetIDs: [String] = [],
        receiptsAssetIDs: [String] = [],
        documentsAssetIDs: [String] = [],
        portraitsAssetIDs: [String] = [],
        personClusters: [PersonCluster] = [],
        cleanableBytesEstimate: Int64 = 0,
        receiptMetadataByID: [String: ReceiptMetadata]? = nil
    ) {
        self.scanSchemaVersion = scanSchemaVersion
        self.lastScannedAt = lastScannedAt
        self.scannedAssetCount = scannedAssetCount
        self.duplicateGroups = duplicateGroups
        self.blurryAssetIDs = blurryAssetIDs
        self.receiptsAssetIDs = receiptsAssetIDs
        self.documentsAssetIDs = documentsAssetIDs
        self.portraitsAssetIDs = portraitsAssetIDs
        self.personClusters = personClusters
        self.cleanableBytesEstimate = max(0, cleanableBytesEstimate)
        self.receiptMetadataByID = receiptMetadataByID
    }

    static let empty = GalleryScanSnapshot()
}
