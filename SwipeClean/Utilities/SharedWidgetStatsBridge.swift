import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Minimal shared summary mirrored between the main app and the Home Screen Widget.
struct WidgetSummaryStats: Codable, Equatable, Sendable {
    var onThisDayCount: Int
    var currentStreakDays: Int
    var totalBytesFreed: Int64
    var updatedAt: Date

    init(
        onThisDayCount: Int = 0,
        currentStreakDays: Int = 0,
        totalBytesFreed: Int64 = 0,
        updatedAt: Date = Date()
    ) {
        self.onThisDayCount = max(0, onThisDayCount)
        self.currentStreakDays = max(0, currentStreakDays)
        self.totalBytesFreed = max(0, totalBytesFreed)
        self.updatedAt = updatedAt
    }
}

/// Shares lightweight stats between the main SwipeClean app and the WidgetKit extension.
/// Uses the App Group suite when provisioned (paid Developer account) and falls back cleanly
/// to `.standard` on Free Personal Team installs without requiring an App Group entitlement.
enum SharedWidgetStatsBridge {
    static let appGroupIdentifier = "group.com.matinarslan.swipeclean"
    static let widgetKind = "SwipeCleanOnThisDayWidget"
    static let storageKey = "com.swipeclean.widget.summary.v1"
    static let onThisDayDeepLinkURL = URL(string: "swipeclean://on-this-day")!

    static func isOnThisDayDeepLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "swipeclean" else { return false }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        return host == "on-this-day" || path.contains("on-this-day")
    }

    static func resolveSharedDefaults(override: UserDefaults? = nil) -> UserDefaults {
        if let override {
            return override
        }
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) != nil,
           let groupDefaults = UserDefaults(suiteName: appGroupIdentifier) {
            return groupDefaults
        }
        return .standard
    }

    static func save(
        _ stats: WidgetSummaryStats,
        userDefaults: UserDefaults? = nil,
        reloadWidget: Bool = true
    ) {
        let defaults = resolveSharedDefaults(override: userDefaults)
        guard let data = try? JSONEncoder().encode(stats) else { return }
        defaults.set(data, forKey: storageKey)
        if reloadWidget {
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
            #endif
        }
    }

    static func load(userDefaults: UserDefaults? = nil) -> WidgetSummaryStats {
        let defaults = resolveSharedDefaults(override: userDefaults)
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(WidgetSummaryStats.self, from: data) else {
            return WidgetSummaryStats()
        }
        return decoded
    }
}
