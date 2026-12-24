import Foundation

/// Calendar month bucket used to filter the "All Photos" category.
struct MonthGroup: Identifiable, Hashable, Sendable {
    let id: String
    let year: Int
    let month: Int
    let title: String
    let assetCount: Int
    let startDate: Date
    let endDate: Date

    init(
        year: Int,
        month: Int,
        title: String,
        assetCount: Int,
        startDate: Date,
        endDate: Date
    ) {
        self.id = "\(year)-\(month)"
        self.year = year
        self.month = month
        self.title = title
        self.assetCount = assetCount
        self.startDate = startDate
        self.endDate = endDate
    }
}
