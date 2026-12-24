import Foundation
import Observation

/// Persists lifetime cleaning stats, storage freed, and daily streaks via `UserDefaults`.
@Observable
@MainActor
final class StatsStore {
    private(set) var stats: CleaningStats

    private let userDefaults: UserDefaults
    private let storageKey: String
    private let calendar: Calendar
    private let now: () -> Date
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private let shouldDebounceSaves: Bool

    struct DailyStoragePoint: Identifiable, Equatable, Sendable {
        let dayKey: String
        let date: Date
        let bytesFreed: Int64

        var id: String { dayKey }
    }

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "com.swipeclean.stats.v1",
        calendar: Calendar = .current,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.calendar = calendar
        self.now = now
        self.shouldDebounceSaves = (userDefaults === UserDefaults.standard)
        var loaded = Self.load(from: userDefaults, key: storageKey, decoder: decoder)
        if loaded.firstActivityDate == nil {
            loaded.firstActivityDate = loaded.lastCleaningDate ?? now()
        }
        self.stats = loaded
    }

    var trackingSinceDate: Date {
        stats.firstActivityDate ?? stats.lastCleaningDate ?? now()
    }

    func recordReviewed(count: Int = 1) {
        guard count > 0 else { return }
        ensureFirstActivityDate()
        stats.totalPhotosReviewed += count
        updateStreak(for: now())
        persist(debounced: shouldDebounceSaves)
    }

    func recordDeletion(count: Int, bytesFreed: Int64) {
        recordBatchDeletion(
            photosCount: max(0, count),
            videosCount: 0,
            photoBytes: max(0, bytesFreed),
            videoBytes: 0
        )
    }

    func recordBatchDeletion(
        photosCount: Int,
        videosCount: Int,
        photoBytes: Int64,
        videoBytes: Int64
    ) {
        let safePhotos = max(0, photosCount)
        let safeVideos = max(0, videosCount)
        let safePhotoBytes = max(0, photoBytes)
        let safeVideoBytes = max(0, videoBytes)
        let totalCount = safePhotos + safeVideos
        let totalBytes = safePhotoBytes + safeVideoBytes
        guard totalCount > 0 || totalBytes > 0 else { return }

        let today = now()
        ensureFirstActivityDate(today)

        // Preserve any legacy unsplit bytes before adding split deltas.
        if stats.totalPhotoBytesFreed == 0 && stats.totalVideoBytesFreed == 0 && stats.totalBytesFreed > 0 {
            stats.totalPhotoBytesFreed = stats.totalBytesFreed
        }

        stats.totalPhotosDeleted += totalCount
        stats.totalVideosDeleted += safeVideos
        stats.totalPhotoBytesFreed += safePhotoBytes
        stats.totalVideoBytesFreed += safeVideoBytes
        stats.totalBytesFreed += totalBytes

        let key = dayKey(for: today)
        stats.dailyFreedBytes[key, default: 0] += totalBytes
        pruneOldDailyEntries(relativeTo: today, keepDays: 90)

        updateStreak(for: today)
        persist(debounced: false)
    }

    func recordSessionCompleted() {
        ensureFirstActivityDate()
        stats.sessionsCompleted += 1
        updateStreak(for: now())
        persist(debounced: false)
    }

    /// Returns chronological daily freed-bytes points for the last `days` calendar days (including zero days).
    func dailyHistory(lastDays days: Int) -> [DailyStoragePoint] {
        let clamped = max(1, min(90, days))
        let todayStart = calendar.startOfDay(for: now())
        var points: [DailyStoragePoint] = []
        points.reserveCapacity(clamped)
        for offset in stride(from: clamped - 1, through: 0, by: -1) {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: todayStart) else { continue }
            let key = dayKey(for: date)
            points.append(
                DailyStoragePoint(
                    dayKey: key,
                    date: date,
                    bytesFreed: max(0, stats.dailyFreedBytes[key] ?? 0)
                )
            )
        }
        return points
    }

    func reset() {
        var fresh = CleaningStats.empty
        fresh.firstActivityDate = now()
        stats = fresh
        userDefaults.removeObject(forKey: storageKey)
    }

    // MARK: - Private

    private func ensureFirstActivityDate(_ reference: Date? = nil) {
        if stats.firstActivityDate == nil {
            stats.firstActivityDate = reference ?? now()
        }
    }

    private func dayKey(for date: Date) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    private func pruneOldDailyEntries(relativeTo today: Date, keepDays: Int) {
        guard stats.dailyFreedBytes.count > keepDays,
              let cutoff = calendar.date(byAdding: .day, value: -keepDays, to: calendar.startOfDay(for: today)) else {
            return
        }
        let cutoffKey = dayKey(for: cutoff)
        stats.dailyFreedBytes = stats.dailyFreedBytes.filter { $0.key >= cutoffKey }
    }

    private func updateStreak(for today: Date) {
        let startOfToday = calendar.startOfDay(for: today)

        if let lastDate = stats.lastCleaningDate {
            if calendar.isDate(lastDate, inSameDayAs: today) {
                stats.currentStreakDays = max(1, stats.currentStreakDays)
            } else {
                let startOfLastDay = calendar.startOfDay(for: lastDate)
                let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfLastDay)
                if nextDay == startOfToday {
                    stats.currentStreakDays += 1
                } else {
                    stats.currentStreakDays = 1
                }
            }
        } else {
            stats.currentStreakDays = 1
        }

        stats.longestStreakDays = max(stats.longestStreakDays, stats.currentStreakDays)
        stats.lastCleaningDate = today
    }

    private func persist(debounced: Bool = false) {
        pendingSaveTask?.cancel()
        if debounced {
            pendingSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                guard let data = try? self.encoder.encode(self.stats) else { return }
                self.userDefaults.set(data, forKey: self.storageKey)
            }
        } else {
            guard let data = try? encoder.encode(stats) else { return }
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func load(
        from userDefaults: UserDefaults,
        key: String,
        decoder: JSONDecoder
    ) -> CleaningStats {
        guard
            let data = userDefaults.data(forKey: key),
            let decoded = try? decoder.decode(CleaningStats.self, from: data)
        else {
            return .empty
        }
        return decoded
    }
}
