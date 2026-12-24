import StoreKit
import SwiftUI

/// Guideline 3.1.2-compliant transparent hybrid Paywall (NO weekly plans):
/// - Always shows a clearly visible close (X) button
/// - Displays exact localized price, billing period, and trial-to-paid renewal terms above the fold next to the CTA
/// - Includes Restore Purchases, Privacy Policy, and Terms of Use (EULA) links
struct PaywallView: View {
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.dismiss) private var dismiss

    enum PlanOption: String, CaseIterable, Identifiable {
        case annual
        case lifetime

        var id: String { rawValue }
    }

    var contextMessage: String? = nil

    @State private var selectedPlan: PlanOption = .annual
    @State private var statusBanner: String?

    private static let privacyPolicyURL = URL(string: "https://matinarslan85.github.io/SwipeClean/privacy.html")!
    private static let termsOfUseURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    private var annualDisplayPrice: String {
        subscriptionManager.annualProduct?.displayPrice ?? "$24.99"
    }

    private var lifetimeDisplayPrice: String {
        subscriptionManager.lifetimeProduct?.displayPrice ?? "$34.99"
    }

    private var selectedProduct: Product? {
        switch selectedPlan {
        case .annual: return subscriptionManager.annualProduct
        case .lifetime: return subscriptionManager.lifetimeProduct
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    heroHeader

                    if let contextMessage {
                        HStack(spacing: 10) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(Theme.accent)
                            Text(contextMessage)
                                .font(.caption)
                                .foregroundStyle(Theme.textPrimary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    planCardsSection

                    ctaAndRenewalDisclosure

                    benefitsSection

                    if let banner = statusBanner ?? subscriptionManager.lastErrorMessage {
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(subscriptionManager.isPro ? Theme.keepGreen : Theme.warningAmber)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .multilineTextAlignment(.center)
                    }

                    legalAndRestoreFooter
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        hapticManager.selectionChanged()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(Theme.surface, in: Circle())
                    }
                    .accessibilityLabel("Close")
                }
            }
            .task {
                if subscriptionManager.products.isEmpty {
                    await subscriptionManager.loadProducts()
                }
            }
        }
    }

    // MARK: - Sections

    private var heroHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.accent)
                Text("SwipeClean Pro")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accent)
                    .textCase(.uppercase)
                    .tracking(0.5)
            }

            Text("Reclaim Gigabytes Safely")
                .font(.title2.weight(.bold))
                .foregroundStyle(Theme.textPrimary)

            Text("Basic swipe cleanup is always unlimited and ad-free. Unlock unlimited compression and batch tools with zero tracking.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var planCardsSection: some View {
        VStack(spacing: 10) {
            planCard(
                option: .annual,
                title: "Pro Annual",
                badge: "7-Day Free Trial",
                priceLine: "\(annualDisplayPrice) / year",
                detailLine: "7 days free, then \(annualDisplayPrice)/year · Cancel anytime"
            )

            planCard(
                option: .lifetime,
                title: "Pro Lifetime",
                badge: "One-Time",
                priceLine: lifetimeDisplayPrice,
                detailLine: "Pay once, keep Pro forever · No recurring billing"
            )
        }
    }

    private func planCard(
        option: PlanOption,
        title: String,
        badge: String,
        priceLine: String,
        detailLine: String
    ) -> some View {
        let isSelected = selectedPlan == option

        return Button {
            hapticManager.selectionChanged()
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedPlan = option
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Theme.accent : Theme.textTertiary)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(option == .annual ? Theme.keepGreen : Theme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (option == .annual ? Theme.keepGreen : Theme.accent).opacity(0.14),
                                in: Capsule()
                            )
                    }

                    Text(detailLine)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }

                Spacer(minLength: 4)

                Text(priceLine)
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        isSelected ? Theme.accent : Theme.hairline,
                        lineWidth: isSelected ? 1.75 : 0.75
                    )
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.99))
    }

    /// Above-the-fold CTA directly paired with transparent Guideline 3.1.2 price & renewal disclosure.
    private var ctaAndRenewalDisclosure: some View {
        VStack(spacing: 10) {
            Button {
                hapticManager.selectionChanged()
                Task {
                    await executePurchase()
                }
            } label: {
                HStack(spacing: 8) {
                    if subscriptionManager.isPurchasing {
                        ProgressView()
                            .tint(Theme.ctaForeground)
                    } else {
                        Text(ctaButtonTitle)
                            .font(.headline.weight(.semibold))
                    }
                }
                .foregroundStyle(Theme.ctaForeground)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Theme.ctaBackground, in: Capsule())
            }
            .buttonStyle(TactileButtonStyle())
            .disabled(subscriptionManager.isPurchasing || subscriptionManager.isRestoring)

            Text(disclosureText)
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ctaButtonTitle: String {
        switch selectedPlan {
        case .annual:
            return "Start 7-Day Free Trial · \(annualDisplayPrice)/yr"
        case .lifetime:
            return "Unlock Lifetime Pro · \(lifetimeDisplayPrice)"
        }
    }

    private var disclosureText: String {
        switch selectedPlan {
        case .annual:
            return "7-day free trial, then \(annualDisplayPrice) per year. Subscription automatically renews unless cancelled at least 24 hours before the end of the current period in your Apple ID Account Settings."
        case .lifetime:
            return "One-time payment of \(lifetimeDisplayPrice) charged to your Apple ID. No auto-renewal or recurring subscription fees."
        }
    }

    private var benefitsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            benefitRow(
                icon: "film.stack",
                title: "Unlimited HEVC Video Compression",
                subtitle: "Shrink 4K videos with real 5–8s side-by-side quality preview."
            )
            benefitRow(
                icon: "livephoto",
                title: "Unlimited Live Photo → Still Conversion",
                subtitle: "Keep full-quality HDR stills, GPS, dates & albums while dropping motion video."
            )
            benefitRow(
                icon: "square.on.square",
                title: "Unlimited Bulk Duplicate Cleanup",
                subtitle: "Review best-shot rankings and clean hundreds of extra copies in one batch."
            )
            benefitRow(
                icon: "lock.shield.fill",
                title: "100% On-Device & Ad-Free",
                subtitle: "Zero accounts, zero cloud uploads, zero ad tracking."
            )
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private func benefitRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var legalAndRestoreFooter: some View {
        VStack(spacing: 10) {
            Button {
                hapticManager.selectionChanged()
                Task {
                    let restored = await subscriptionManager.restorePurchases()
                    statusBanner = restored
                        ? "Purchases restored — SwipeClean Pro is active."
                        : "No previous Pro purchases were found for this Apple ID."
                    if restored {
                        try? await Task.sleep(for: .milliseconds(900))
                        dismiss()
                    }
                }
            } label: {
                if subscriptionManager.isRestoring {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Restore Purchases")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .disabled(subscriptionManager.isPurchasing || subscriptionManager.isRestoring)

            HStack(spacing: 16) {
                Link("Privacy Policy", destination: Self.privacyPolicyURL)
                Text("·").foregroundStyle(Theme.textTertiary)
                Link("Terms of Use (EULA)", destination: Self.termsOfUseURL)
            }
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    // MARK: - Actions

    private func executePurchase() async {
        statusBanner = nil
        if selectedProduct == nil {
            await subscriptionManager.loadProducts()
        }
        guard let product = selectedProduct else {
            statusBanner = "StoreKit products are unavailable right now. Select SwipeClean.storekit in Xcode Scheme to test locally."
            return
        }

        let outcome = await subscriptionManager.purchase(product)
        switch outcome {
        case .purchased:
            hapticManager.batchDeleteSuccess()
            dismiss()
        case .pending:
            statusBanner = "Purchase is pending approval."
        case .userCancelled:
            break
        case .failed(let message):
            hapticManager.error()
            statusBanner = message
        }
    }
}
