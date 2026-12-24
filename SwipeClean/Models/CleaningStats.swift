import Foundation

/// Milestone tier unlocked as the user frees cumulative storage over time.
struct StorageMilestone: Identifiable, Equatable, Sendable {
    let bytes: Int64
    let title: String
    let icon: String

    var id: Int64 { bytes }

    static let all: [StorageMilestone] = [
        StorageMilestone(bytes: 500 * 1_048_576, title: "500 MB", icon: "sparkles"),
        StorageMilestone(bytes: 1_073_741_824, title: "1 GB", icon: "leaf.fill"),
        StorageMilestone(bytes: 5 * 1_073_741_824, title: "5 GB", icon: "flame.fill"),
        StorageMilestone(bytes: 10 * 1_073_741_824, title: "10 GB", icon: "bolt.fill"),
        StorageMilestone(bytes: 25 * 1_073_741_824, title: "25 GB", icon: "star.fill"),
        StorageMilestone(bytes: 50 * 1_073_741_824, title: "50 GB", icon: "crown.fill")
    ]
}

/// Persisted lifetime cleaning statistics, media-type breakdown, daily history, and streak state.
struct CleaningStats: Codable, Equatable, Sendable {
    var totalBytesFreed: Int64
    var totalPhotosReviewed: Int
    /// Total items cleaned across photos & videos (preserved name for backward-compatible persistence).
    var totalPhotosDeleted: Int
    var totalVideosDeleted: Int
    var totalPhotoBytesFreed: Int64
    var totalVideoBytesFreed: Int64
    var firstActivityDate: Date?
    /// Daily freed bytes keyed by `"yyyy-MM-dd"` (UTC/local calendar day, bounded to last 90 days).
    var dailyFreedBytes: [String: Int64]
    var currentStreakDays: Int
    var longestStreakDays: Int
    var lastCleaningDate: Date?
    var sessionsCompleted: Int

    /// Photo-only deleted count (derived cleanly even for legacy saves created before video split existed).
    var photosOnlyDeletedCount: Int {
        max(0, totalPhotosDeleted - totalVideosDeleted)
    }

    /// Resolved photo bytes freed (backfills legacy `totalBytesFreed` if split fields weren't recorded yet).
    var resolvedPhotoBytesFreed: Int64 {
        if totalPhotoBytesFreed == 0 && totalVideoBytesFreed == 0 && totalBytesFreed > 0 {
            return totalBytesFreed
        }
        return totalPhotoBytesFreed
    }

    /// Fraction of freed bytes attributed to videos (`0.0...1.0`).
    var videoBytesShare: Double {
        let total = resolvedPhotoBytesFreed + totalVideoBytesFreed
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(totalVideoBytesFreed) / Double(total)))
    }

    /// Next upcoming milestone target (defaults to 500 MB starter goal on Day 1).
    var nextMilestone: StorageMilestone {
        StorageMilestone.all.first(where: { totalBytesFreed < $0.bytes })
            ?? StorageMilestone.all.last!
    }

    /// Highest unlocked milestone, if any.
    var latestAchievedMilestone: StorageMilestone? {
        StorageMilestone.all.last(where: { totalBytesFreed >= $0.bytes })
    }

    /// Normalized `[0.0, 1.0]` progress toward `nextMilestone`.
    var nextMilestoneProgress: Double {
        let target = nextMilestone.bytes
        guard target > 0 else { return 0 }
        return min(1.0, max(0.0, Double(totalBytesFreed) / Double(target)))
    }

    init(
        totalBytesFreed: Int64 = 0,
        totalPhotosReviewed: Int = 0,
        totalPhotosDeleted: Int = 0,
        totalVideosDeleted: Int = 0,
        totalPhotoBytesFreed: Int64 = 0,
        totalVideoBytesFreed: Int64 = 0,
        firstActivityDate: Date? = nil,
        dailyFreedBytes: [String: Int64] = [:],
        currentStreakDays: Int = 0,
        longestStreakDays: Int = 0,
        lastCleaningDate: Date? = nil,
        sessionsCompleted: Int = 0
    ) {
        self.totalBytesFreed = totalBytesFreed
        self.totalPhotosReviewed = totalPhotosReviewed
        self.totalPhotosDeleted = totalPhotosDeleted
        self.totalVideosDeleted = totalVideosDeleted
        self.totalPhotoBytesFreed = totalPhotoBytesFreed
        self.totalVideoBytesFreed = totalVideoBytesFreed
        self.firstActivityDate = firstActivityDate
        self.dailyFreedBytes = dailyFreedBytes
        self.currentStreakDays = currentStreakDays
        self.longestStreakDays = longestStreakDays
        self.lastCleaningDate = lastCleaningDate
        self.sessionsCompleted = sessionsCompleted
    }

    private enum CodingKeys: String, CodingKey {
        case totalBytesFreed
        case totalPhotosReviewed
        case totalPhotosDeleted
        case totalVideosDeleted
        case totalPhotoBytesFreed
        case totalVideoBytesFreed
        case firstActivityDate
        case dailyFreedBytes
        case currentStreakDays
        case longestStreakDays
        case lastCleaningDate
        case sessionsCompleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.totalBytesFreed = try c.decodeIfPresent(Int64.self, forKey: .totalBytesFreed) ?? 0
        self.totalPhotosReviewed = try c.decodeIfPresent(Int.self, forKey: .totalPhotosReviewed) ?? 0
        self.totalPhotosDeleted = try c.decodeIfPresent(Int.self, forKey: .totalPhotosDeleted) ?? 0
        self.totalVideosDeleted = try c.decodeIfPresent(Int.self, forKey: .totalVideosDeleted) ?? 0
        self.totalPhotoBytesFreed = try c.decodeIfPresent(Int64.self, forKey: .totalPhotoBytesFreed) ?? 0
        self.totalVideoBytesFreed = try c.decodeIfPresent(Int64.self, forKey: .totalVideoBytesFreed) ?? 0
        self.firstActivityDate = try c.decodeIfPresent(Date.self, forKey: .firstActivityDate)
        self.dailyFreedBytes = try c.decodeIfPresent([String: Int64].self, forKey: .dailyFreedBytes) ?? [:]
        self.currentStreakDays = try c.decodeIfPresent(Int.self, forKey: .currentStreakDays) ?? 0
        self.longestStreakDays = try c.decodeIfPresent(Int.self, forKey: .longestStreakDays) ?? 0
        self.lastCleaningDate = try c.decodeIfPresent(Date.self, forKey: .lastCleaningDate)
        self.sessionsCompleted = try c.decodeIfPresent(Int.self, forKey: .sessionsCompleted) ?? 0
    }

    static let empty = CleaningStats()
}
