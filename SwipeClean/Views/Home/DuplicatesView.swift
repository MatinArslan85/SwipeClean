import Photos
import SwiftUI

/// Grouped duplicate & similar photo review screen.
/// Pre-selects duplicate copies while flagging the recommended shot with a green "Best Shot" badge.
struct DuplicatesView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(TrashQueueStore.self) private var trashQueueStore
    @Environment(GalleryScannerService.self) private var galleryScanner
    @Environment(HapticManager.self) private var hapticManager
    @Environment(SubscriptionManager.self) private var subscriptionManager

    @Binding var selectedTab: AppTab

    private enum DuplicateFilter: Hashable {
        case all
        case exact
        case bursts
    }

    @State private var assetsByID: [String: PhotoAssetItem] = [:]
    @State private var sizesByID: [String: Int64] = [:]
    @State private var sharedAlbumAssetIDs: Set<String> = []
    @State private var selectedIDs: Set<String> = []
    @State private var activeFilter: DuplicateFilter = .all
    @State private var isLoading = false
    @State private var isQueueingSelection = false
    @State private var visibleGroupLimit = 25
    @State private var queuedConfirmationCount: Int?
    @State private var inspectedContext: ZoomInspectContext?
    @State private var isShowingPaywall = false

    @State private var cachedExactCount = 0
    @State private var cachedBurstCount = 0
    @State private var cachedFilteredGroups: [DuplicateGroup] = []
    @State private var cachedEstimatedBytesByID: [String: Int64] = [:]

    private var groups: [DuplicateGroup] {
        smartListsStore.scanSnapshot.duplicateGroups
    }

    private var exactCount: Int {
        cachedExactCount
    }

    private var burstCount: Int {
        cachedBurstCount
    }

    private var filteredGroups: [DuplicateGroup] {
        cachedFilteredGroups
    }

    private var displayedGroups: ArraySlice<DuplicateGroup> {
        cachedFilteredGroups.prefix(visibleGroupLimit)
    }

    private var selectedBytes: Int64 {
        selectedIDs.reduce(Int64(0)) { partial, id in
            partial + (sizesByID[id] ?? cachedEstimatedBytesByID[id] ?? 0)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.background.ignoresSafeArea()

            if smartListsStore.scanSnapshot.lastScannedAt == nil && !galleryScanner.isScanning {
                EmptyStateView(
                    systemImage: "square.on.square",
                    iconTint: Theme.accent,
                    title: "Find Duplicate Photos",
                    message: "Run an on-device scan to detect exact duplicates and near-identical bursts.",
                    ctaTitle: "Scan Library",
                    onAction: {
                        Task {
                            await galleryScanner.scanLibrary(
                                using: photoLibraryManager,
                                into: smartListsStore
                            )
                            await loadDuplicateAssets()
                        }
                    }
                )
            } else if galleryScanner.isScanning {
                VStack(spacing: 14) {
                    ProgressView(value: galleryScanner.progress)
                        .tint(Theme.accent)
                        .frame(maxWidth: 220)

                    Text(galleryScanner.statusText.isEmpty ? "Scanning for duplicates…" : galleryScanner.statusText)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding()
            } else if groups.isEmpty {
                EmptyStateView(
                    systemImage: "checkmark.circle.fill",
                    iconTint: Theme.keepGreen,
                    title: "No Duplicates Found",
                    message: "Your scanned library looks crisp with no duplicate or similar photo clusters.",
                    ctaTitle: "Rescan Library",
                    onAction: {
                        Task {
                            await galleryScanner.scanLibrary(
                                using: photoLibraryManager,
                                into: smartListsStore
                            )
                            await loadDuplicateAssets()
                        }
                    }
                )
            } else if isLoading && assetsByID.isEmpty {
                ProgressView("Loading groups…")
                    .tint(Theme.accent)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let queuedCount = queuedConfirmationCount {
                            queuedBanner(count: queuedCount)
                        }

                        summaryHeader

                        filterBar

                        if filteredGroups.isEmpty {
                            emptyFilterCard
                        } else {
                            ForEach(displayedGroups) { group in
                                duplicateGroupCard(group)
                            }

                            if visibleGroupLimit < filteredGroups.count {
                                HStack {
                                    Spacer()
                                    ProgressView()
                                        .tint(Theme.accent)
                                    Text("Loading more groups…")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                    Spacer()
                                }
                                .padding(.vertical, 12)
                                .onAppear {
                                    visibleGroupLimit += 25
                                    Task {
                                        await loadVisibleAssets()
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, selectedIDs.isEmpty ? 32 : 104)
                }
            }

            if !selectedIDs.isEmpty {
                stickyActionBar
            }
        }
        .navigationTitle("Duplicates")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if !groups.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selectedIDs.isEmpty ? "Select All Extra" : "Clear") {
                        hapticManager.selectionChanged()
                        if selectedIDs.isEmpty {
                            preselectDuplicates()
                        } else {
                            selectedIDs.removeAll()
                        }
                    }
                    .font(.subheadline.weight(.medium))
                }
            }
        }
        .task {
            await loadDuplicateAssets()
        }
        .onChange(of: smartListsStore.scanSnapshot.duplicateGroups) { _, _ in
            Task {
                await loadDuplicateAssets()
            }
        }
        .onChange(of: activeFilter) { _, _ in
            visibleGroupLimit = 25
            rebuildDerivedGroupCache()
            Task {
                await loadVisibleAssets()
            }
        }
        .sheet(isPresented: $isShowingPaywall) {
            PaywallView(contextMessage: ProFeatureGate.batchSmartCleanup.limitMessage)
        }
        .fullScreenCover(item: $inspectedContext) { context in
            let isQueued = trashQueueStore.contains(context.id)
            let isSelected = selectedIDs.contains(context.id)
            ZoomablePhotoViewer(
                context: context,
                primaryActionTitle: isQueued ? nil : (isSelected ? "Unselect" : "Select"),
                primaryActionIcon: isQueued ? nil : (isSelected ? "xmark.circle" : "checkmark.circle"),
                primaryActionTint: isSelected ? Theme.deleteRed : Theme.accent,
                onPrimaryAction: isQueued ? nil : {
                    hapticManager.selectionChanged()
                    if isSelected {
                        selectedIDs.remove(context.id)
                    } else {
                        selectedIDs.insert(context.id)
                    }
                    inspectedContext = nil
                }
            )
        }
    }

    // MARK: - Subviews

    private var summaryHeader: some View {
        let totalDupes = groups.reduce(0) { $0 + $1.duplicateAssetIDs.count }
        let totalRecoverable = groups.reduce(Int64(0)) { $0 + $1.recoverableBytes }

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(groups.count) \(groups.count == 1 ? "Group" : "Groups")")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)

                Text("\(totalDupes) extra copies · Est. \(ByteFormatter.string(from: totalRecoverable)) recoverable · Tap to inspect")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            Button("Rescan") {
                Task {
                    await galleryScanner.scanLibrary(
                        using: photoLibraryManager,
                        into: smartListsStore
                    )
                    await loadDuplicateAssets()
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.accent.opacity(0.12), in: Capsule())
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterPill(title: "All (\(groups.count))", filter: .all)
                filterPill(title: "Exact (\(exactCount))", filter: .exact)
                filterPill(title: "Bursts (\(burstCount))", filter: .bursts)
            }
            .padding(.vertical, 2)
        }
    }

    private func filterPill(title: String, filter: DuplicateFilter) -> some View {
        let isActive = activeFilter == filter
        return Button {
            guard activeFilter != filter else { return }
            hapticManager.selectionChanged()
            withAnimation(.easeInOut(duration: 0.2)) {
                activeFilter = filter
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(isActive ? Color.white : Theme.textSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isActive ? Theme.accent : Theme.surface,
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .strokeBorder(
                            isActive ? Theme.accent : Theme.hairline,
                            lineWidth: 0.5
                        )
                }
        }
        .buttonStyle(TactileButtonStyle())
    }

    private var emptyFilterCard: some View {
        let title: String
        let message: String
        switch activeFilter {
        case .exact:
            title = "No Exact Duplicates"
            message = "None of your scanned groups are pixel-identical copies. Switch to Bursts or All to review similar moments."
        case .bursts:
            title = "No Burst Groups"
            message = "No near-identical burst or same-moment clusters were found. Switch to Exact or All to review duplicates."
        case .all:
            title = "No Duplicates Found"
            message = "Your scanned library looks crisp."
        }

        return VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title2)
                .foregroundStyle(Theme.accent)

            Text(title)
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)

            Text(message)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)

            if activeFilter != .all {
                Button("Show All Groups") {
                    hapticManager.selectionChanged()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activeFilter = .all
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Theme.accent.opacity(0.12), in: Capsule())
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private func queuedBanner(count: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "trash.circle.fill")
                .font(.title3)
                .foregroundStyle(Theme.deleteRed)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(count) \(count == 1 ? "photo" : "photos") moved to Trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                Text("Review before permanent deletion.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            Button("Open Trash") {
                hapticManager.selectionChanged()
                selectedTab = .trash
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.deleteRed, in: Capsule())
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.deleteRed.opacity(0.3), lineWidth: 0.75)
        }
    }

    private func duplicateGroupCard(_ group: DuplicateGroup) -> some View {
        let hasSharedAlbumAsset = group.assetIDs.contains { sharedAlbumAssetIDs.contains($0) }
        let bestLabel = group.bestShotReason.map { "Best · \($0)" } ?? "Best Shot"

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text(group.isExact ? "Exact Duplicate" : "Burst / Same Moment")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                if hasSharedAlbumAsset {
                    HStack(spacing: 3) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("Shared Album")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Theme.warningAmber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Theme.warningAmber.opacity(0.14), in: Capsule())
                }

                Spacer()

                Text("\(group.assetIDs.count) items · \(ByteFormatter.string(from: group.recoverableBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(group.assetIDs, id: \.self) { id in
                        let isBest = (id == group.bestAssetID)
                        let isSelected = selectedIDs.contains(id)
                        let isAlreadyQueued = trashQueueStore.contains(id)
                        let isShared = sharedAlbumAssetIDs.contains(id)
                        let isProtected = smartListsStore.isProtected(id)
                        let item = assetsByID[id]

                        ZStack(alignment: .topTrailing) {
                            AssetThumbnailView(
                                asset: item?.asset,
                                targetSize: CGSize(width: 240, height: 300),
                                fallbackSystemImage: "photo"
                            )
                            .frame(width: 118, height: 148)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        isSelected
                                            ? Theme.deleteRed
                                            : (isBest ? Theme.keepGreen.opacity(0.75) : Theme.hairline),
                                        lineWidth: isSelected || isBest ? 2 : 0.5
                                    )
                            }
                            .opacity(isAlreadyQueued ? 0.45 : 1.0)
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .onTapGesture {
                                guard let item else { return }
                                hapticManager.selectionChanged()
                                inspectedContext = ZoomInspectContext(
                                    item: item,
                                    exactFileSize: sizesByID[id] ?? item.fileSizeBytes,
                                    badgeTitle: isBest ? bestLabel : (isShared ? "Shared Album" : (isAlreadyQueued ? "In Trash" : nil)),
                                    badgeColor: isBest ? Theme.keepGreen : (isShared ? Theme.warningAmber : Theme.deleteRed)
                                )
                            }

                            // Top-left Shared Album / Protected badges
                            if isShared || isProtected {
                                VStack {
                                    HStack(spacing: 4) {
                                        if isShared {
                                            Image(systemName: "person.2.fill")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(5)
                                                .background(Theme.warningAmber, in: Circle())
                                                .accessibilityLabel("In Shared Album")
                                        }
                                        if isProtected {
                                            Image(systemName: "lock.shield.fill")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(5)
                                                .background(Theme.accent, in: Circle())
                                                .accessibilityLabel("Protected photo")
                                        }
                                        Spacer()
                                    }
                                    Spacer()
                                }
                                .padding(6)
                                .allowsHitTesting(false)
                            }

                            // Bottom badge: Best Shot reason OR file size
                            VStack {
                                Spacer()
                                HStack {
                                    if isBest {
                                        HStack(spacing: 3) {
                                            Image(systemName: "checkmark.seal.fill")
                                                .font(.system(size: 9))
                                            Text(bestLabel)
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 4)
                                        .background(Theme.keepGreen, in: Capsule())
                                    } else if let size = sizesByID[id] {
                                        Text(ByteFormatter.string(from: size))
                                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 4)
                                            .background(Color.black.opacity(0.62), in: Capsule())
                                    }
                                    Spacer()
                                }
                                .padding(6)
                            }
                            .allowsHitTesting(false)

                            // Explicit top-right selection control (40x40 hit target, independent from full-screen preview)
                            if isAlreadyQueued {
                                Text("In Trash")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Theme.deleteRed, in: Capsule())
                                    .padding(6)
                                    .allowsHitTesting(false)
                            } else {
                                Button {
                                    hapticManager.selectionChanged()
                                    if isSelected {
                                        selectedIDs.remove(id)
                                    } else {
                                        selectedIDs.insert(id)
                                    }
                                } label: {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 21, weight: .semibold))
                                        .foregroundStyle(isSelected ? Theme.deleteRed : Color.white.opacity(0.92))
                                        .background {
                                            if isSelected {
                                                Circle().fill(Color.white).padding(2)
                                            }
                                        }
                                        .frame(width: 40, height: 40, alignment: .topTrailing)
                                        .padding(.top, 5)
                                        .padding(.trailing, 5)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(isSelected ? "Unselect photo" : "Select photo")
                            }
                        }
                        .frame(width: 118, height: 148)
                    }
                }
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private var stickyActionBar: some View {
        VStack(spacing: 0) {
            Divider()
                .overlay(Theme.hairline)

            Button {
                guard !isQueueingSelection else { return }
                if selectedIDs.count > 1 && !subscriptionManager.canUse(.batchSmartCleanup, count: 1) {
                    isShowingPaywall = true
                    return
                }
                if selectedIDs.count > 1 {
                    subscriptionManager.recordUsage(of: .batchSmartCleanup, count: 1)
                }
                Task {
                    await enqueueSelectedDuplicates()
                }
            } label: {
                HStack(spacing: 8) {
                    if isQueueingSelection {
                        ProgressView()
                            .tint(.white)
                        Text("Moving to Trash…")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        Text("Move \(selectedIDs.count) Duplicates to Trash (\(ByteFormatter.string(from: selectedBytes)))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Theme.deleteRed, in: Capsule())
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
            .disabled(isQueueingSelection)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Actions

    private func rebuildDerivedGroupCache() {
        var exact = 0
        var burst = 0
        var estimates: [String: Int64] = [:]
        estimates.reserveCapacity(groups.count * 2)

        for group in groups {
            if group.isExact {
                exact += 1
            } else {
                burst += 1
            }
            let dupIDs = group.duplicateAssetIDs
            if !dupIDs.isEmpty {
                let perItem = group.recoverableBytes / Int64(dupIDs.count)
                for id in dupIDs {
                    estimates[id] = perItem
                }
            }
        }

        cachedExactCount = exact
        cachedBurstCount = burst
        cachedEstimatedBytesByID = estimates
        switch activeFilter {
        case .all:
            cachedFilteredGroups = groups
        case .exact:
            cachedFilteredGroups = groups.filter(\.isExact)
        case .bursts:
            cachedFilteredGroups = groups.filter { !$0.isExact }
        }
    }

    private func loadDuplicateAssets() async {
        rebuildDerivedGroupCache()
        guard !groups.isEmpty else {
            assetsByID = [:]
            sizesByID = [:]
            selectedIDs = []
            visibleGroupLimit = 25
            return
        }

        visibleGroupLimit = min(max(25, visibleGroupLimit), groups.count)
        sharedAlbumAssetIDs = await photoLibraryManager.fetchSharedAlbumAssetIDs()
        preselectDuplicates()
        await loadVisibleAssets()
    }

    private func loadVisibleAssets() async {
        let visibleIDs = Array(Set(displayedGroups.flatMap(\.assetIDs)))
        let missingIDs = visibleIDs.filter { assetsByID[$0] == nil }
        guard !missingIDs.isEmpty else { return }

        if assetsByID.isEmpty {
            isLoading = true
        }
        let fetched = await photoLibraryManager.fetchAssets(withIDs: missingIDs)
        var newAssets: [String: PhotoAssetItem] = [:]
        newAssets.reserveCapacity(fetched.count)
        for item in fetched {
            newAssets[item.id] = item
        }
        assetsByID.merge(newAssets) { _, new in new }
        isLoading = false

        let resolvedSizes = await photoLibraryManager.resolveFileSizes(for: fetched)
        if !resolvedSizes.isEmpty {
            sizesByID.merge(resolvedSizes) { _, new in new }
        }
    }

    private func preselectDuplicates() {
        var preselected = Set<String>()
        for group in groups {
            for id in group.duplicateAssetIDs
                where !trashQueueStore.contains(id)
                && !sharedAlbumAssetIDs.contains(id)
                && !smartListsStore.isProtected(id) {
                preselected.insert(id)
            }
        }
        selectedIDs = preselected
    }

    private func enqueueSelectedDuplicates() async {
        guard !selectedIDs.isEmpty else { return }
        isQueueingSelection = true

        let targetIDs = Array(selectedIDs)
        var itemsToQueue: [PhotoAssetItem] = []
        itemsToQueue.reserveCapacity(targetIDs.count)

        var missingIDs: [String] = []
        for id in targetIDs {
            if let loaded = assetsByID[id] {
                itemsToQueue.append(loaded)
            } else {
                missingIDs.append(id)
            }
        }

        if !missingIDs.isEmpty {
            let fetchedMissing = await photoLibraryManager.fetchAssets(withIDs: missingIDs)
            itemsToQueue.append(contentsOf: fetchedMissing)
        }

        guard !itemsToQueue.isEmpty else {
            isQueueingSelection = false
            return
        }

        let estimates = cachedEstimatedBytesByID
        var sizes: [String: Int64] = [:]
        sizes.reserveCapacity(itemsToQueue.count)
        for item in itemsToQueue {
            if let exact = sizesByID[item.id] {
                sizes[item.id] = exact
            } else if let estimate = estimates[item.id], estimate > 0 {
                sizes[item.id] = estimate
            }
        }

        trashQueueStore.enqueue(items: itemsToQueue, sizes: sizes)
        hapticManager.swipeCommitted(decision: .delete)
        isQueueingSelection = false

        withAnimation(.easeOut(duration: 0.25)) {
            queuedConfirmationCount = itemsToQueue.count
            selectedIDs.removeAll()
        }
    }
}
