import Foundation
import Observation
import StoreKit

/// Subscription tier resolved from verified StoreKit 2 entitlements.
enum ProSubscriptionTier: String, Equatable, Sendable {
    case free
    case proAnnual
    case proLifetime

    var displayName: String {
        switch self {
        case .free: return String(localized: "Free")
        case .proAnnual: return String(localized: "Pro Annual")
        case .proLifetime: return String(localized: "Pro Lifetime")
        }
    }

    var isPro: Bool {
        self != .free
    }
}

/// Advanced storage-rescue features with fair daily free-tier limits (basic Swipe cleanup is always unlimited & ad-free).
enum ProFeatureGate: String, CaseIterable, Identifiable, Sendable {
    case videoCompression
    case livePhotoConversion
    case batchSmartCleanup

    var id: String { rawValue }

    var dailyFreeLimit: Int {
        switch self {
        case .videoCompression: return 2
        case .livePhotoConversion: return 10
        case .batchSmartCleanup: return 2
        }
    }

    var title: String {
        switch self {
        case .videoCompression: return "HEVC Video Compression"
        case .livePhotoConversion: return "Batch Live Photo Conversion"
        case .batchSmartCleanup: return "Bulk Duplicate & Smart Cleanup"
        }
    }

    var limitMessage: String {
        switch self {
        case .videoCompression:
            return "Free includes \(dailyFreeLimit) HEVC video compressions per day. Upgrade to SwipeClean Pro for unlimited video compression."
        case .livePhotoConversion:
            return "Free includes \(dailyFreeLimit) Live Photo conversions per day. Upgrade to SwipeClean Pro for unlimited batch conversion."
        case .batchSmartCleanup:
            return "Free includes \(dailyFreeLimit) bulk cleanups per day. Upgrade to SwipeClean Pro for unlimited one-tap batch cleanup."
        }
    }
}

/// Outcome returned from `SubscriptionManager.purchase(_:)`.
enum PurchaseOutcome: Equatable, Sendable {
    case purchased(ProSubscriptionTier)
    case userCancelled
    case pending
    case failed(String)
}

/// Trust-first StoreKit 2 subscription & entitlement manager (NO weekly plans):
/// - Free tier: Unlimited basic ad-free swipe cleanup + fair daily allowances on heavy tools
/// - Pro Annual ($24.99/yr with 7-day free trial) + Pro Lifetime ($34.99 one-time)
@Observable
@MainActor
final class SubscriptionManager {
    static let proAnnualProductID = "com.matinarslan.swipeclean.pro.annual"
    static let proLifetimeProductID = "com.matinarslan.swipeclean.pro.lifetime"
    static let allProductIDs: [String] = [proAnnualProductID, proLifetimeProductID]

    private(set) var products: [Product] = []
    private(set) var activeTier: ProSubscriptionTier = .free
    private(set) var isLoadingProducts = false
    private(set) var isPurchasing = false
    private(set) var isRestoring = false
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let quotaStorageKey: String
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let debugUnlockPro: Bool
    @ObservationIgnored private var transactionUpdatesTask: Task<Void, Never>?

    private struct DailyQuotaRecord: Codable {
        var dayKey: String
        var counts: [String: Int]
    }

    init(
        userDefaults: UserDefaults = .standard,
        quotaStorageKey: String = "com.swipeclean.dailyquota.v1",
        calendar: Calendar = .current,
        now: @escaping () -> Date = Date.init,
        startStoreKitListener: Bool = true
    ) {
        self.userDefaults = userDefaults
        self.quotaStorageKey = quotaStorageKey
        self.calendar = calendar
        self.now = now
        #if DEBUG
        self.debugUnlockPro = startStoreKitListener
        #else
        self.debugUnlockPro = false
        #endif

        if self.debugUnlockPro {
            self.activeTier = .proLifetime
        }

        if startStoreKitListener {
            transactionUpdatesTask = observeTransactionUpdates()
            Task { @MainActor [weak self] in
                await self?.refreshEntitlements()
                await self?.loadProducts()
            }
        }
    }

    deinit {
        transactionUpdatesTask?.cancel()
    }

    var isPro: Bool {
        activeTier.isPro
    }

    var annualProduct: Product? {
        products.first { $0.id == Self.proAnnualProductID }
    }

    var lifetimeProduct: Product? {
        products.first { $0.id == Self.proLifetimeProductID }
    }

    // MARK: - StoreKit 2 Products, Purchase & Restore

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }

        do {
            let fetched = try await Product.products(for: Self.allProductIDs)
            products = fetched.sorted { lhs, rhs in
                if lhs.id == Self.proAnnualProductID { return true }
                if rhs.id == Self.proAnnualProductID { return false }
                return lhs.price < rhs.price
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func purchase(_ product: Product) async -> PurchaseOutcome {
        guard !isPurchasing else { return .pending }
        isPurchasing = true
        lastErrorMessage = nil
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try Self.checkVerified(verification)
                await transaction.finish()
                await refreshEntitlements()
                return .purchased(activeTier)

            case .userCancelled:
                return .userCancelled

            case .pending:
                return .pending

            @unknown default:
                return .failed("Purchase could not be completed.")
            }
        } catch {
            let message = error.localizedDescription
            lastErrorMessage = message
            return .failed(message)
        }
    }

    func restorePurchases() async -> Bool {
        guard !isRestoring else { return isPro }
        isRestoring = true
        lastErrorMessage = nil
        defer { isRestoring = false }

        do {
            try await AppStore.sync()
            await refreshEntitlements()
            return isPro
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func refreshEntitlements() async {
        var resolved: ProSubscriptionTier = .free

        for await result in Transaction.currentEntitlements {
            guard let transaction = try? Self.checkVerified(result) else { continue }
            guard transaction.revocationDate == nil else { continue }
            if let expiration = transaction.expirationDate, expiration < now() {
                continue
            }

            if transaction.productID == Self.proLifetimeProductID {
                resolved = .proLifetime
                break
            } else if transaction.productID == Self.proAnnualProductID {
                resolved = .proAnnual
            }
        }

        if resolved == .free && debugUnlockPro {
            resolved = .proLifetime
        }

        activeTier = resolved
    }

    nonisolated static func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error):
            throw error
        case .verified(let safe):
            return safe
        }
    }

    private func observeTransactionUpdates() -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            for await result in Transaction.updates {
                if let transaction = try? Self.checkVerified(result) {
                    await transaction.finish()
                    await self?.refreshEntitlements()
                }
            }
        }
    }

    // MARK: - Fair Daily Free-Tier Quotas

    /// Used by unit tests to simulate Pro vs. Free tier without requiring App Store network access.
    func applyEntitlementForTesting(_ tier: ProSubscriptionTier) {
        activeTier = tier
    }

    func remainingFreeUses(for feature: ProFeatureGate) -> Int {
        if isPro {
            return Int.max
        }
        let record = currentDayQuotaRecord()
        let used = record.counts[feature.rawValue] ?? 0
        return max(0, feature.dailyFreeLimit - used)
    }

    func canUse(_ feature: ProFeatureGate, count: Int = 1) -> Bool {
        if isPro { return true }
        let requested = max(1, count)
        return remainingFreeUses(for: feature) >= requested
    }

    func recordUsage(of feature: ProFeatureGate, count: Int = 1) {
        guard !isPro, count > 0 else { return }
        var record = currentDayQuotaRecord()
        record.counts[feature.rawValue, default: 0] += count
        saveQuotaRecord(record)
    }

    private func currentDayKey() -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: now())
        let year = components.year ?? 2026
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private func currentDayQuotaRecord() -> DailyQuotaRecord {
        let today = currentDayKey()
        if let data = userDefaults.data(forKey: quotaStorageKey),
           let decoded = try? JSONDecoder().decode(DailyQuotaRecord.self, from: data),
           decoded.dayKey == today {
            return decoded
        }
        return DailyQuotaRecord(dayKey: today, counts: [:])
    }

    private func saveQuotaRecord(_ record: DailyQuotaRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        userDefaults.set(data, forKey: quotaStorageKey)
    }
}
