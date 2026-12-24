import Foundation

/// Smart cleaning modes displayed on the Home Hub.
enum CleaningCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case screenshots
    case allPhotos
    case largeFiles
    case onThisDay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenshots:
            return String(localized: "Screenshots")
        case .allPhotos:
            return String(localized: "All Photos")
        case .largeFiles:
            return String(localized: "Large Videos")
        case .onThisDay:
            return String(localized: "On This Day")
        }
    }

    var subtitle: String {
        switch self {
        case .screenshots:
            return String(localized: "Quick Clean")
        case .allPhotos:
            return String(localized: "By Month")
        case .largeFiles:
            return String(localized: "Biggest space savers first")
        case .onThisDay:
            return String(localized: "On This Day")
        }
    }

    var systemImageName: String {
        switch self {
        case .screenshots:
            return "camera.viewfinder"
        case .allPhotos:
            return "photo.on.rectangle.angled"
        case .largeFiles:
            return "externaldrive.fill.badge.minus"
        case .onThisDay:
            return "sparkles"
        }
    }
}

/// Aggregated metadata rendered inside a Home Hub category card.
struct CategorySummary: Identifiable, Equatable, Sendable {
    let id: CleaningCategory
    let category: CleaningCategory
    var itemCount: Int
    var estimatedBytes: Int64
    var isCalculatingSize: Bool
    var previewAssetID: String?

    init(
        category: CleaningCategory,
        itemCount: Int = 0,
        estimatedBytes: Int64 = 0,
        isCalculatingSize: Bool = false,
        previewAssetID: String? = nil
    ) {
        self.id = category
        self.category = category
        self.itemCount = itemCount
        self.estimatedBytes = estimatedBytes
        self.isCalculatingSize = isCalculatingSize
        self.previewAssetID = previewAssetID
    }
}
