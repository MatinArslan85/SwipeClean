import SwiftUI

/// Native iOS Settings & Appearance sheet with System/Light/Dark picker, lifetime stats, and scan cache controls.
struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppearanceManager.self) private var appearanceManager
    @Environment(StatsStore.self) private var statsStore
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(GalleryScannerService.self) private var galleryScanner
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(HapticManager.self) private var hapticManager
    @Environment(SubscriptionManager.self) private var subscriptionManager

    @State private var showClearScanAlert = false
    @State private var isShowingPaywall = false
    @State private var restoreStatusMessage: String?

    var body: some View {
        @Bindable var appearanceManager = appearanceManager
        @Bindable var galleryScanner = galleryScanner

        NavigationStack {
            List {
                // SwipeClean Pro
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Current Plan")
                                .foregroundStyle(Theme.textPrimary)
                            Text(subscriptionManager.isPro
                                 ? "Unlimited HEVC, Live Photo & batch tools"
                                 : "Unlimited basic swipe · Daily limits on Pro tools")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        Text(subscriptionManager.activeTier.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(subscriptionManager.isPro ? Theme.keepGreen : Theme.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                (subscriptionManager.isPro ? Theme.keepGreen : Theme.accent).opacity(0.14),
                                in: Capsule()
                            )
                    }

                    if !subscriptionManager.isPro {
                        Button {
                            hapticManager.selectionChanged()
                            isShowingPaywall = true
                        } label: {
                            Label("Upgrade to SwipeClean Pro", systemImage: "sparkles")
                                .fontWeight(.semibold)
                                .foregroundStyle(Theme.accent)
                        }
                    }

                    Button {
                        hapticManager.selectionChanged()
                        Task {
                            let restored = await subscriptionManager.restorePurchases()
                            restoreStatusMessage = restored
                                ? "SwipeClean Pro restored."
                                : "No previous Pro purchases found."
                        }
                    } label: {
                        Label("Restore Purchases", systemImage: "arrow.clockwise")
                            .foregroundStyle(Theme.textPrimary)
                    }

                    if let restoreStatusMessage {
                        Text(restoreStatusMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                } header: {
                    Text("SwipeClean Pro")
                }

                // Appearance
                Section {
                    Picker("Appearance", selection: $appearanceManager.appearance) {
                        ForEach(AppAppearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("SwipeClean adapts cleanly to both Light and Dark Mode.")
                }

                // Lifetime Stats
                Section("Lifetime Stats") {
                    statRow(
                        label: "Est. Space Freed",
                        value: ByteFormatter.string(from: statsStore.stats.totalBytesFreed),
                        tint: Theme.keepGreen
                    )
                    statRow(
                        label: "Photos Reviewed",
                        value: "\(statsStore.stats.totalPhotosReviewed)"
                    )
                    statRow(
                        label: "Photos Deleted",
                        value: "\(statsStore.stats.totalPhotosDeleted)"
                    )
                    statRow(
                        label: "Current Streak",
                        value: "\(statsStore.stats.currentStreakDays) \(statsStore.stats.currentStreakDays == 1 ? "day" : "days")"
                    )
                    statRow(
                        label: "Longest Streak",
                        value: "\(statsStore.stats.longestStreakDays) \(statsStore.stats.longestStreakDays == 1 ? "day" : "days")"
                    )
                }

                // On-Device Analysis
                Section {
                    if let lastScan = smartListsStore.scanSnapshot.lastScannedAt {
                        HStack {
                            Text("Last Scanned")
                                .foregroundStyle(Theme.textPrimary)
                            Spacer()
                            Text(lastScan.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                        }

                        statRow(
                            label: "Assets Analyzed",
                            value: "\(smartListsStore.scanSnapshot.scannedAssetCount)"
                        )
                    }

                    Picker("Receipt OCR Mode", selection: $galleryScanner.ocrRecognitionMode) {
                        ForEach(OCRRecognitionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .disabled(galleryScanner.isScanning)

                    Button {
                        hapticManager.selectionChanged()
                        dismiss()
                        Task {
                            await galleryScanner.scanLibrary(
                                using: photoLibraryManager,
                                into: smartListsStore
                            )
                        }
                    } label: {
                        Label(
                            galleryScanner.canResume ? "Resume Library Scan" : "Rescan Library On-Device",
                            systemImage: galleryScanner.canResume ? "play.circle" : "arrow.triangle.2.circlepath"
                        )
                            .foregroundStyle(Theme.accent)
                    }
                    .disabled(galleryScanner.isScanning)

                    Button(role: .destructive) {
                        showClearScanAlert = true
                    } label: {
                        Label("Reset Scan Results", systemImage: "trash")
                    }
                    .disabled(smartListsStore.scanSnapshot.lastScannedAt == nil)
                } header: {
                    Text("Library Scan")
                } footer: {
                    Text("Duplicate detection, blur scoring, and receipt analysis run strictly on your device. Storage figures are estimates.")
                }

                // Privacy
                Section("Privacy") {
                    HStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(Theme.accent)
                        Text("Photos never leave your device. Deleted items move to Recently Deleted for 30 days—empty Recently Deleted in Photos to reclaim space immediately.")
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert("Reset Scan Results?", isPresented: $showClearScanAlert) {
                Button("Reset", role: .destructive) {
                    smartListsStore.clearScanCache()
                    hapticManager.selectionChanged()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This resets saved duplicate groups, blurry results, and receipt matches. Your photos and custom saved lists are not affected.")
            }
            .sheet(isPresented: $isShowingPaywall) {
                PaywallView()
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func statRow(label: String, value: String, tint: Color = Theme.textSecondary) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(tint)
        }
    }
}
