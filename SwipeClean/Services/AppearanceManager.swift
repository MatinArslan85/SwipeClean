import Foundation
import Observation

/// Manages and persists the user's preferred `AppAppearance` (System / Light / Dark).
@Observable
@MainActor
final class AppearanceManager {
    var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            persist()
        }
    }

    private let userDefaults: UserDefaults
    private let storageKey: String

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "com.swipeclean.appearance.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey

        if let rawValue = userDefaults.string(forKey: storageKey),
           let stored = AppAppearance(rawValue: rawValue) {
            self.appearance = stored
        } else {
            self.appearance = .system
        }
    }

    private func persist() {
        userDefaults.set(appearance.rawValue, forKey: storageKey)
    }
}
