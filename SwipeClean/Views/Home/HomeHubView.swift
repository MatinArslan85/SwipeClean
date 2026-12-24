import Photos
import SwiftUI

/// Typed navigation destinations inside Tab 1 (Clean Hub).
enum CleanHubRoute: Hashable {
    case duplicates
    case livePhotoConverter
    case videoCompression
    case smartList(SmartListDestination)
    case swipeCategory(CleaningCategory)
    case swipeMonth(MonthGroup)
    case swipeCustom(title: String, assetIDs: [String])
}

/// Tab 1 — Clean Hub with real device storage summary,
/// unified on-device Scan action, 2×2 Quick Clean grid, and chronological Month progress rows.
struct HomeHubView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(StatsStore.self) private var statsStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(GalleryScannerService.self) private var galleryScanner

    @Binding var selectedTab: AppTab
    @Binding var pendingOnThisDayDeepLink: Bool

    @State private var viewModel = HomeViewModel()
    @State private var navigationPath: [CleanHubRoute] = []
    @State private var isShowingSettings = false
    @State private var isShowingMonthPicker = false
    @State private var isShowingStorageImpact = false
    @State private var selectedCalendarYear: Int? = nil
    @State private var reloadTask: Task<Void, Never>?
    @State private var needsReloadOnVisible = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private let calendarColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    if photoLibraryManager.authorizationStatus == .limited {
                        limitedAccessBanner
                    }

                    storageSummaryCard

                    onThisDayHabitCard

                    quickCleanSection

                    if viewModel.livePhotosCount > 0 {
                        convertLivePhotosCard
                    }

                    if viewModel.summary(for: .largeFiles).itemCount > 0 {
                        compressVideosCard
                    }

                    if !viewModel.monthGroups.isEmpty {
                        cleanByMonthSection
                    }

                    if statsStore.stats.totalPhotosReviewed > 0 {
                        lifetimeFooter
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("SwipeClean")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        hapticManager.selectionChanged()
                        isShowingSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .accessibilityLabel("Settings and Appearance")
                }
            }
            .refreshable {
                await viewModel.load(
                    using: photoLibraryManager,
                    smartListsStore: smartListsStore,
                    statsStore: statsStore
                )
            }
            .navigationDestination(for: CleanHubRoute.self) { route in
                switch route {
                case .duplicates:
                    DuplicatesView(selectedTab: $selectedTab)
                case .livePhotoConverter:
                    LivePhotoConverterView()
                case .videoCompression:
                    VideoCompressionView()
                case .smartList(let destination):
                    SmartListDetailView(
                        destination: destination,
                        selectedTab: $selectedTab
                    )
                case .swipeCategory(let category):
                    SwipeDeckView(
                        category: category,
                        isEmbeddedTab: false,
                        selectedTab: $selectedTab,
                        onOpenVideoCompression: category == .largeFiles ? {
                            navigationPath.append(.videoCompression)
                        } : nil
                    )
                case .swipeMonth(let month):
                    SwipeDeckView(
                        category: .allPhotos,
                        monthGroup: month,
                        isEmbeddedTab: false,
                        selectedTab: $selectedTab
                    )
                case .swipeCustom(let title, let assetIDs):
                    SwipeDeckView(
                        category: .allPhotos,
                        customAssetIDs: assetIDs,
                        customTitle: title,
                        isEmbeddedTab: false,
                        selectedTab: $selectedTab
                    )
                }
            }
        }
        .sheet(isPresented: $isShowingSettings) {
            SettingsSheet()
        }
        .sheet(isPresented: $isShowingStorageImpact) {
            StorageImpactSheet()
        }
        .sheet(isPresented: $isShowingMonthPicker) {
            let allSummary = viewModel.summary(for: .allPhotos)
            MonthPickerSheet(
                totalCount: allSummary.itemCount,
                estimatedBytes: allSummary.estimatedBytes,
                monthGroups: viewModel.monthGroups
            ) { selectedMonth in
                hapticManager.selectionChanged()
                if let selectedMonth {
                    navigationPath.append(.swipeMonth(selectedMonth))
                } else {
                    navigationPath.append(.swipeCategory(.allPhotos))
                }
            }
        }
        .task {
            await viewModel.load(
                using: photoLibraryManager,
                smartListsStore: smartListsStore,
                statsStore: statsStore
            )
            consumePendingOnThisDayDeepLinkIfNeeded()
        }
        .onChange(of: photoLibraryManager.libraryChangeToken) { _, _ in
            guard selectedTab == .clean && navigationPath.isEmpty else {
                needsReloadOnVisible = true
                return
            }
            scheduleDebouncedReload()
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .clean && navigationPath.isEmpty && needsReloadOnVisible {
                needsReloadOnVisible = false
                scheduleDebouncedReload()
            }
        }
        .onChange(of: navigationPath.isEmpty) { _, isRoot in
            if isRoot && selectedTab == .clean && needsReloadOnVisible {
                needsReloadOnVisible = false
                scheduleDebouncedReload()
            }
        }
        .onChange(of: pendingOnThisDayDeepLink) { _, shouldOpen in
            if shouldOpen {
                consumePendingOnThisDayDeepLinkIfNeeded()
            }
        }
        .onChange(of: galleryScanner.isScanning) { _, isScanning in
            if !isScanning {
                Task {
                    await viewModel.refreshScanPreviews(
                        using: photoLibraryManager,
                        smartListsStore: smartListsStore
                    )
                }
            }
        }
    }

    // MARK: - Unified Storage & Cleanup Impact Hero Card

    private var storageSummaryCard: some View {
        let usedText = ByteFormatter.string(from: viewModel.deviceStorage.usedBytes)
        let totalText = ByteFormatter.string(from: viewModel.deviceStorage.totalBytes)
        let usedPercent = Int((viewModel.storageFraction * 100).rounded())
        let cleanableBytes = estimatedCleanableBytes
        let hasScanned = smartListsStore.scanSnapshot.lastScannedAt != nil
        let stats = statsStore.stats
        let hasFreedStorage = stats.totalBytesFreed > 0
        let sinceShort = statsStore.trackingSinceDate.formatted(.dateTime.month(.abbreviated).day())

        return VStack(alignment: .leading, spacing: 0) {
            // Zone 1: Device Storage Telemetry + Single Bar
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Device Storage")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .textCase(.uppercase)
                            .tracking(0.45)

                        if viewModel.deviceStorage.totalBytes > 0 {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(usedText)
                                    .font(.title2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(Theme.textPrimary)

                                Text("of \(totalText)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        } else {
                            Text("Calculating storage…")
                                .font(.headline)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }

                    Spacer()

                    if viewModel.deviceStorage.totalBytes > 0 {
                        Text("\(usedPercent)%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(usedPercent >= 90 ? Theme.warningAmber : Theme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                (usedPercent >= 90 ? Theme.warningAmber.opacity(0.14) : Theme.background),
                                in: Capsule()
                            )
                    }
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Theme.hairline.opacity(0.75))

                        Capsule()
                            .fill(usedPercent >= 92 ? Theme.warningAmber : Theme.accent)
                            .frame(width: max(0, proxy.size.width * viewModel.storageFraction))
                            .animation(.easeOut(duration: 0.45), value: viewModel.storageFraction)
                    }
                }
                .frame(height: 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 14)

            Divider()
                .overlay(Theme.hairline)
                .padding(.horizontal, 16)

            // Zone 2: Interactive Cleanup Impact Row (Opens full Journey, Charts & Milestones)
            Button {
                hapticManager.selectionChanged()
                isShowingStorageImpact = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .stroke(Theme.hairline.opacity(0.9), lineWidth: 3)

                        Circle()
                            .trim(from: 0, to: hasFreedStorage ? max(0.08, stats.nextMilestoneProgress) : 0.08)
                            .stroke(
                                hasFreedStorage ? Theme.keepGreen : Theme.accent,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .animation(.spring(response: 0.65, dampingFraction: 0.82), value: stats.nextMilestoneProgress)

                        Image(systemName: hasFreedStorage ? "arrow.down.circle.fill" : "chart.line.uptrend.xyaxis")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(hasFreedStorage ? Theme.keepGreen : Theme.accent)
                    }
                    .frame(width: 34, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        if hasFreedStorage {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(ByteFormatter.string(from: stats.totalBytesFreed)) cleared")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Theme.textPrimary)
                                    .contentTransition(.numericText())

                                Text("· Since \(sinceShort)")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                            }

                            Text("\(stats.photosOnlyDeletedCount) \(stats.photosOnlyDeletedCount == 1 ? "photo" : "photos") · \(stats.totalVideosDeleted) \(stats.totalVideosDeleted == 1 ? "video" : "videos")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                        } else {
                            HStack(spacing: 6) {
                                Text("Cleanup Journey")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)

                                Text("Goal · 500 MB")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.12), in: Capsule())
                            }

                            Text("Track photos & videos freed since \(sinceShort)")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.99))

            Divider()
                .overlay(Theme.hairline)
                .padding(.horizontal, 16)

            // Zone 3: On-Device Analysis & Scan CTA
            HStack(spacing: 12) {
                if galleryScanner.isScanning {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(galleryScanner.statusText.isEmpty ? "Scanning on-device…" : galleryScanner.statusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)

                        ProgressView(value: galleryScanner.progress)
                            .tint(Theme.accent)
                    }
                } else if galleryScanner.canResume {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Scan Paused")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.warningAmber)

                        Text(galleryScanner.pauseReason ?? "Tap Resume to continue")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasScanned ? "Estimated Cleanable" : "On-Device Analysis")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)

                        Text(hasScanned
                             ? ByteFormatter.string(from: cleanableBytes)
                             : "Duplicates & blur")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    hapticManager.selectionChanged()
                    if galleryScanner.isScanning {
                        galleryScanner.cancelScan()
                    } else {
                        Task {
                            await galleryScanner.scanLibrary(
                                using: photoLibraryManager,
                                into: smartListsStore
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if galleryScanner.isScanning {
                            Image(systemName: "stop.fill")
                                .font(.caption2.weight(.bold))
                            Text("Stop")
                        } else if galleryScanner.canResume {
                            Image(systemName: "play.fill")
                                .font(.caption2.weight(.bold))
                            Text("Resume")
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.caption.weight(.bold))
                            Text(hasScanned ? "Rescan" : "Scan Library")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(galleryScanner.isScanning ? Theme.textPrimary : Theme.ctaForeground)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        galleryScanner.isScanning ? Theme.elevatedSurface : Theme.ctaBackground,
                        in: Capsule()
                    )
                }
                .buttonStyle(TactileButtonStyle())
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - On This Day Habit Card & Live Photo Converter Card

    private var onThisDayHabitCard: some View {
        let count = viewModel.onThisDayAssetIDs.count
        let todayLabel = Date().formatted(.dateTime.month(.abbreviated).day())

        return Button {
            hapticManager.selectionChanged()
            openOnThisDaySession()
        } label: {
            HStack(spacing: 14) {
                AssetThumbnailView(
                    asset: viewModel.onThisDayPreviewAsset ?? viewModel.previewAssets[.onThisDay],
                    targetSize: CGSize(width: 180, height: 180),
                    fallbackSystemImage: "clock.arrow.circlepath"
                )
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("On This Day")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        Text(todayLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.12), in: Capsule())

                        if statsStore.stats.currentStreakDays > 0 {
                            Label("\(statsStore.stats.currentStreakDays)d", systemImage: "flame.fill")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.warningAmber)
                        }
                    }

                    Text(count > 0
                         ? "\(count) \(count == 1 ? "photo" : "photos") from past years · Tap to swipe"
                         : "No past-year photos today · Tap for a quick shuffle")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(count > 0 ? 0.30 : 0.12), lineWidth: 0.75)
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
    }

    private var convertLivePhotosCard: some View {
        Button {
            hapticManager.selectionChanged()
            navigationPath.append(.livePhotoConverter)
        } label: {
            HStack(spacing: 14) {
                AssetThumbnailView(
                    asset: viewModel.livePhotosPreviewAsset,
                    targetSize: CGSize(width: 180, height: 180),
                    fallbackSystemImage: "livephoto"
                )
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Convert Live Photos")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)

                    Text("\(viewModel.livePhotosCount) Live Photos · Est. \(ByteFormatter.string(from: viewModel.livePhotosEstimatedSavingsBytes)) saveable")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("Convert")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
    }

    private var compressVideosCard: some View {
        let largeSummary = viewModel.summary(for: .largeFiles)

        return Button {
            hapticManager.selectionChanged()
            navigationPath.append(.videoCompression)
        } label: {
            HStack(spacing: 14) {
                AssetThumbnailView(
                    asset: viewModel.previewAssets[.largeFiles],
                    targetSize: CGSize(width: 180, height: 180),
                    fallbackSystemImage: "film.stack"
                )
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Compress Videos (HEVC)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)

                    Text("\(largeSummary.itemCount) videos · Side-by-side quality preview")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("Compress")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
    }

    private func openOnThisDaySession() {
        if !viewModel.onThisDayAssetIDs.isEmpty {
            navigationPath.append(
                .swipeCustom(title: "On This Day", assetIDs: viewModel.onThisDayAssetIDs)
            )
        } else {
            navigationPath.append(.swipeCategory(.onThisDay))
        }
    }

    private func consumePendingOnThisDayDeepLinkIfNeeded() {
        guard pendingOnThisDayDeepLink else { return }
        pendingOnThisDayDeepLink = false
        navigationPath = []
        openOnThisDaySession()
    }

    // MARK: - Quick Clean 2×2 Grid

    private var quickCleanSection: some View {
        let snapshot = smartListsStore.scanSnapshot
        let hasScanned = snapshot.lastScannedAt != nil
        let dupCount = snapshot.duplicateGroups.reduce(0) { $0 + $1.duplicateAssetIDs.count }
        let dupBytes = snapshot.duplicateGroups.reduce(Int64(0)) { $0 + $1.recoverableBytes }
        let screenshotsSummary = viewModel.summary(for: .screenshots)
        let largeSummary = viewModel.summary(for: .largeFiles)
        let blurryCount = snapshot.blurryAssetIDs.count

        return VStack(alignment: .leading, spacing: 12) {
            Text("Quick Clean")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)

            LazyVGrid(columns: gridColumns, spacing: 12) {
                QuickCleanTile(
                    title: "Duplicates",
                    subtitle: hasScanned
                        ? (dupCount > 0 ? "\(dupCount) extra · Est. \(ByteFormatter.string(from: dupBytes))" : "All clean")
                        : "Tap to scan",
                    systemImage: "square.on.square",
                    previewAsset: viewModel.duplicatePreviewAsset,
                    badgeText: hasScanned && dupCount > 0 ? "\(dupCount)" : nil,
                    isDimmed: !hasScanned
                ) {
                    hapticManager.selectionChanged()
                    navigationPath.append(.duplicates)
                }

                QuickCleanTile(
                    title: "Screenshots",
                    subtitle: "\(screenshotsSummary.itemCount) · Est. \(ByteFormatter.string(from: screenshotsSummary.estimatedBytes))",
                    systemImage: "camera.viewfinder",
                    previewAsset: viewModel.previewAssets[.screenshots],
                    badgeText: screenshotsSummary.itemCount > 0 ? "\(screenshotsSummary.itemCount)" : nil
                ) {
                    hapticManager.selectionChanged()
                    navigationPath.append(.smartList(.screenshots))
                }

                QuickCleanTile(
                    title: "Large Videos",
                    subtitle: largeSummary.itemCount > 0
                        ? "\(largeSummary.itemCount) · Est. \(ByteFormatter.string(from: largeSummary.estimatedBytes))"
                        : "No videos yet",
                    systemImage: "video.fill",
                    previewAsset: viewModel.previewAssets[.largeFiles],
                    badgeText: largeSummary.itemCount > 0 ? "\(largeSummary.itemCount)" : nil,
                    isDimmed: largeSummary.itemCount == 0
                ) {
                    hapticManager.selectionChanged()
                    navigationPath.append(.swipeCategory(.largeFiles))
                }

                QuickCleanTile(
                    title: "Blurry Photos",
                    subtitle: hasScanned
                        ? (blurryCount > 0 ? "\(blurryCount) to review" : "All sharp")
                        : "Tap to scan",
                    systemImage: "camera.metering.unknown",
                    previewAsset: viewModel.blurryPreviewAsset,
                    badgeText: hasScanned && blurryCount > 0 ? "\(blurryCount)" : nil,
                    isDimmed: !hasScanned
                ) {
                    hapticManager.selectionChanged()
                    if hasScanned {
                        navigationPath.append(.smartList(.smartCategory(.blurryPhotos)))
                    } else if !galleryScanner.isScanning {
                        Task {
                            await galleryScanner.scanLibrary(
                                using: photoLibraryManager,
                                into: smartListsStore
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Clean by Month (Animated Calendar Grid)

    private var availableCalendarYears: [Int] {
        var seen = Set<Int>()
        return viewModel.monthGroups.compactMap { month in
            seen.insert(month.year).inserted ? month.year : nil
        }
    }

    private var filteredCalendarMonths: [MonthGroup] {
        if let year = selectedCalendarYear {
            return viewModel.monthGroups.filter { $0.year == year }
        }
        return Array(viewModel.monthGroups.prefix(9))
    }

    private var cleanByMonthSection: some View {
        let years = availableCalendarYears
        let monthsToDisplay = filteredCalendarMonths

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "calendar")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    Text("Clean by Month")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                }

                Spacer()

                if viewModel.monthGroups.count > 6 {
                    Button("See All") {
                        hapticManager.selectionChanged()
                        isShowingMonthPicker = true
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.accent)
                }
            }

            if years.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        yearFilterPill(title: "Recent", year: nil)
                        ForEach(years, id: \.self) { year in
                            yearFilterPill(title: String(year), year: year)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            LazyVGrid(columns: calendarColumns, spacing: 10) {
                ForEach(monthsToDisplay) { month in
                    CalendarMonthTile(
                        month: month,
                        progress: smartListsStore.monthCompletionProgress(
                            monthID: month.id,
                            totalCount: month.assetCount
                        )
                    ) {
                        hapticManager.selectionChanged()
                        navigationPath.append(.swipeMonth(month))
                    }
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: selectedCalendarYear)
        }
    }

    private func yearFilterPill(title: String, year: Int?) -> some View {
        let isSelected = selectedCalendarYear == year
        return Button {
            guard selectedCalendarYear != year else { return }
            hapticManager.selectionChanged()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                selectedCalendarYear = year
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(isSelected ? Color.white : Theme.textSecondary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    isSelected ? Theme.accent : Theme.surface,
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .strokeBorder(
                            isSelected ? Theme.accent : Theme.hairline,
                            lineWidth: 0.5
                        )
                }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.95))
    }

    // MARK: - Supporting Views

    private var limitedAccessBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.subheadline)
                .foregroundStyle(Theme.warningAmber)

            Text("Limited photo access")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.textPrimary)

            Spacer()

            Button("Manage") {
                photoLibraryManager.openSystemSettings()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private var lifetimeFooter: some View {
        HStack(spacing: 6) {
            Text("\(statsStore.stats.totalPhotosReviewed) reviewed")
                .monospacedDigit()
            Text("·")
            Text("\(statsStore.stats.totalPhotosDeleted) cleaned")
                .monospacedDigit()
            Spacer()
            if statsStore.stats.currentStreakDays >= 2 {
                Label("\(statsStore.stats.currentStreakDays)d streak", systemImage: "flame.fill")
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text("All on-device")
            }
        }
        .font(.caption)
        .foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, 4)
    }

    private func scheduleDebouncedReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await viewModel.load(
                using: photoLibraryManager,
                smartListsStore: smartListsStore,
                statsStore: statsStore
            )
        }
    }

    private var estimatedCleanableBytes: Int64 {
        let scanBytes = smartListsStore.scanSnapshot.cleanableBytesEstimate
        if scanBytes > 0 {
            return scanBytes
        }
        return viewModel.summary(for: .screenshots).estimatedBytes
    }
}
