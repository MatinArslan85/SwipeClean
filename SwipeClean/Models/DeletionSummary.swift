import Foundation

/// Snapshot presented on the celebration summary screen after completing a batch deletion.
struct DeletionSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let deletedCount: Int
    let photosDeletedCount: Int
    let videosDeletedCount: Int
    let reviewedCount: Int
    let bytesFreedThisSession: Int64
    let previousLifetimeBytesFreed: Int64
    let lifetimeBytesFreed: Int64
    let currentStreakDays: Int
    let categoryTitle: String

    init(
        id: UUID = UUID(),
        deletedCount: Int,
        photosDeletedCount: Int? = nil,
        videosDeletedCount: Int = 0,
        reviewedCount: Int,
        bytesFreedThisSession: Int64,
        previousLifetimeBytesFreed: Int64? = nil,
        lifetimeBytesFreed: Int64,
        currentStreakDays: Int,
        categoryTitle: String
    ) {
        self.id = id
        self.deletedCount = deletedCount
        self.videosDeletedCount = max(0, videosDeletedCount)
        self.photosDeletedCount = max(0, photosDeletedCount ?? (deletedCount - max(0, videosDeletedCount)))
        self.reviewedCount = reviewedCount
        self.bytesFreedThisSession = bytesFreedThisSession
        self.previousLifetimeBytesFreed = max(0, previousLifetimeBytesFreed ?? (lifetimeBytesFreed - bytesFreedThisSession))
        self.lifetimeBytesFreed = lifetimeBytesFreed
        self.currentStreakDays = currentStreakDays
        self.categoryTitle = categoryTitle
    }
}
