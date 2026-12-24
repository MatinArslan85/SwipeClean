import Photos
import SwiftUI

/// Typed navigation destinations inside Tab 2 (Smart Lists) and Clean Hub album routes.
enum SmartListDestination: Hashable {
    case screenshots
    case smartCategory(SmartListKind)
    case smartSearch(title: String, subtitle: String, assetIDs: [String])
    case decideLater
    case personCluster(String)
    case customList(UUID)
}

/// Tab 2 — On-device Smart Categories, People clusters, and persistent custom Saved Lists.
struct SmartListsView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(GalleryScannerService.self) private var galleryScanner
    @Environment(HapticManager.self) private var hapticManager

    @Binding var selectedTab: AppTab

    @State private var path: [SmartListDestination] = []
    @State private var previewAssetsByID: [String: PHAsset] = [:]
    @State private var liveCounts: [SmartListKind: Int] = [:]
    @State private var livePreviewIDs: [SmartListKind: String] = [:]
    @State private var isShowingCreateList = false
    @State private var renamingList: CustomPhotoList?
    @State private var renameText = ""
    @State private var showFrequentPeopleOnly = false
    @State private var renamingPerson: PersonCluster?
    @State private var personRenameText = ""
    @State private var reloadTask: Task<Void, Never>?
    @State private var needsReloadOnVisible = false
    @State private var smartQueryText = ""
    @State private var isRunningSmartQuery = false
    @State private var smartQueryEmptyNotice: String?

    private let categoryColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    scanStatusPill

                    smartSearchSection

                    if GalleryScannerService.isFaceClusteringEnabled,
                       !smartListsStore.scanSnapshot.personClusters.isEmpty {
                        peopleSection
                    }

                    smartCategoriesSection

                    if !smartListsStore.bookmarkedAssetIDs.isEmpty {
                        decideLaterCard
                    }

                    customListsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Smart Lists")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        hapticManager.selectionChanged()
                        isShowingCreateList = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("New Saved List")
                }
            }
            .navigationDestination(for: SmartListDestination.self) { destination in
                SmartListDetailView(
                    destination: destination,
                    selectedTab: $selectedTab
                )
            }
        }
        .sheet(isPresented: $isShowingCreateList) {
            CreateCustomListSheet { name, icon in
                _ = smartListsStore.createCustomList(name: name, iconName: icon)
                hapticManager.selectionChanged()
            }
        }
        .alert("Name Person", isPresented: Binding(
            get: { renamingPerson != nil },
            set: { if !$0 { renamingPerson = nil } }
        )) {
            TextField("e.g. Mom, Elvin, Me", text: $personRenameText)
            Button("Save") {
                if let person = renamingPerson {
                    let trimmed = personRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        smartListsStore.renamePersonCluster(id: person.id, newName: trimmed)
                        hapticManager.selectionChanged()
                    }
                }
                renamingPerson = nil
            }
            Button("Cancel", role: .cancel) {
                renamingPerson = nil
            }
        }
        .alert("Rename List", isPresented: Binding(
            get: { renamingList != nil },
            set: { if !$0 { renamingList = nil } }
        )) {
            TextField("List name", text: $renameText)
            Button("Save") {
                if let list = renamingList {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        smartListsStore.renameCustomList(id: list.id, newName: trimmed)
                    }
                }
                renamingList = nil
            }
            Button("Cancel", role: .cancel) {
                renamingList = nil
            }
        }
        .task {
            await loadPreviews()
            // Automatically migrate stale v1 (200-item) caches to the full camera-first v2 scan.
            if smartListsStore.scanSnapshot.lastScannedAt != nil
                && (smartListsStore.scanSnapshot.scanSchemaVersion ?? 1) < GalleryScanSnapshot.currentSchemaVersion
                && !galleryScanner.isScanning {
                await galleryScanner.scanLibrary(
                    using: photoLibraryManager,
                    into: smartListsStore
                )
                await loadPreviews()
            }
        }
        .onChange(of: smartListsStore.scanSnapshot) { _, _ in
            guard !galleryScanner.isScanning else { return }
            Task { await loadPreviews() }
        }
        .onChange(of: smartListsStore.customLists) { _, _ in
            Task { await loadPreviews() }
        }
        .onChange(of: photoLibraryManager.libraryChangeToken) { _, _ in
            guard selectedTab == .lists && path.isEmpty else {
                needsReloadOnVisible = true
                return
            }
            scheduleDebouncedReload()
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .lists && path.isEmpty && needsReloadOnVisible {
                needsReloadOnVisible = false
                scheduleDebouncedReload()
            }
        }
        .onChange(of: path.isEmpty) { _, isRoot in
            if isRoot && selectedTab == .lists && needsReloadOnVisible {
                needsReloadOnVisible = false
                scheduleDebouncedReload()
            }
        }
    }

    // MARK: - Scan Status Pill

    private var scanStatusPill: some View {
        let hasScanned = smartListsStore.scanSnapshot.lastScannedAt != nil

        return HStack(spacing: 8) {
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
                        await loadPreviews()
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    if galleryScanner.isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Theme.accent)

                        Text(galleryScanner.statusText.isEmpty ? "Scanning on-device…" : galleryScanner.statusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)

                        Spacer()

                        Text("\(Int((galleryScanner.progress * 100).rounded()))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Theme.accent)
                    } else if galleryScanner.canResume {
                        Image(systemName: "pause.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.warningAmber)

                        Text(galleryScanner.pauseReason ?? "Scan paused · Tap to Resume")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)

                        Spacer()

                        Text("Resume")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    } else {
                        Image(systemName: hasScanned ? "checkmark.shield.fill" : "magnifyingglass")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasScanned ? Theme.keepGreen : Theme.accent)

                        Text(hasScanned
                             ? "Scanned · \(smartListsStore.scanSnapshot.scannedAssetCount) items · Rescan"
                             : "Scan Library to find receipts & blurry shots")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)

                        Spacer()

                        Image(systemName: hasScanned ? "arrow.clockwise" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
        }
    }

    // MARK: - Smart Search (On-Device Natural Language Filter)

    private var smartSearchSuggestions: [(label: String, query: String, icon: String)] {
        [
            ("Receipts 90d+", "90 gündən köhnə qəbzlər", "doc.text"),
            ("Videos > 50 MB", "50 MB-dan böyük videolar", "film"),
            ("Birbank", "Birbank qəbzləri", "building.columns"),
            ("Blurry", "bulanıq şəkillər", "camera.filters"),
            ("Last year SS", "keçən il screenshot", "rectangle.dashed")
        ]
    }

    private var smartSearchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isRunningSmartQuery ? "ellipsis" : "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.accent)

                TextField("Ask: \"Birbank\", \"Videos > 50 MB\", \"Old receipts\"…", text: $smartQueryText)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onSubmit {
                        runSmartSearch(query: smartQueryText)
                    }

                if isRunningSmartQuery {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                } else if !smartQueryText.isEmpty {
                    Button {
                        smartQueryText = ""
                        smartQueryEmptyNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(smartSearchSuggestions, id: \.label) { chip in
                        Button {
                            hapticManager.selectionChanged()
                            smartQueryText = chip.query
                            runSmartSearch(query: chip.query)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: chip.icon)
                                    .font(.caption2.weight(.semibold))
                                Text(chip.label)
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Theme.surface, in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                        .disabled(isRunningSmartQuery)
                    }
                }
            }

            if let notice = smartQueryEmptyNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func runSmartSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunningSmartQuery else { return }

        smartQueryEmptyNotice = nil
        isRunningSmartQuery = true

        Task {
            let intent = await SmartQueryEngine.parse(query: trimmed)
            let matched = await SmartQueryEngine.execute(
                intent: intent,
                using: photoLibraryManager,
                smartListsStore: smartListsStore,
                galleryScanner: galleryScanner
            )
            isRunningSmartQuery = false

            if matched.isEmpty {
                hapticManager.selectionChanged()
                let needsScan = (intent.scope == .receipts || intent.scope == .blurry || intent.scope == .duplicates)
                    && smartListsStore.scanSnapshot.lastScannedAt == nil
                smartQueryEmptyNotice = needsScan
                    ? "No matches yet — tap Scan Library above to index receipts and blurry photos."
                    : "No photos matched \"\(intent.summaryLabel)\"."
            } else {
                hapticManager.selectionChanged()
                let engineTag = intent.usedAppleIntelligence ? "On-device Intelligence" : "Instant Filter"
                path.append(
                    .smartSearch(
                        title: intent.summaryLabel,
                        subtitle: "\(engineTag) · \(matched.count) found",
                        assetIDs: matched.map(\.id)
                    )
                )
            }
        }
    }

    // MARK: - People Clusters

    private var peopleSection: some View {
        let allClusters = smartListsStore.scanSnapshot.personClusters
        let specialGroups = allClusters.filter { $0.isSpecialGroup }
        let individualPeople = allClusters.filter { !$0.isSpecialGroup }
        let frequentPeople = individualPeople.filter { $0.assetIDs.count >= 5 }
        let canFilterFrequent = !frequentPeople.isEmpty && individualPeople.count > frequentPeople.count
        let displayedPeople = (showFrequentPeopleOnly && !frequentPeople.isEmpty) ? frequentPeople : individualPeople

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("People")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                if canFilterFrequent {
                    Button {
                        hapticManager.selectionChanged()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showFrequentPeopleOnly.toggle()
                        }
                    } label: {
                        Text(showFrequentPeopleOnly ? "5+ photos" : "All (\(individualPeople.count))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(showFrequentPeopleOnly ? Theme.accent : Theme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                showFrequentPeopleOnly ? Theme.accent.opacity(0.14) : Theme.surface,
                                in: Capsule()
                            )
                            .overlay {
                                Capsule()
                                    .strokeBorder(
                                        showFrequentPeopleOnly ? Theme.accent.opacity(0.32) : Theme.hairline,
                                        lineWidth: 0.5
                                    )
                            }
                    }
                    .buttonStyle(TactileButtonStyle())
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(specialGroups) { cluster in
                        personAvatarButton(for: cluster)
                    }

                    if !specialGroups.isEmpty && !displayedPeople.isEmpty {
                        Divider()
                            .frame(height: 54)
                            .overlay(Theme.hairline)
                    }

                    ForEach(displayedPeople) { cluster in
                        personAvatarButton(for: cluster)
                    }
                }
            }
        }
    }

    private func personAvatarButton(for cluster: PersonCluster) -> some View {
        let coverAsset = cluster.coverAssetID.flatMap { previewAssetsByID[$0] }
            ?? cluster.assetIDs.first.flatMap { previewAssetsByID[$0] }
        let needsName = !cluster.isSpecialGroup && cluster.name.hasPrefix("Person ")

        return Button {
            hapticManager.selectionChanged()
            path.append(.personCluster(cluster.id))
        } label: {
            VStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    AssetThumbnailView(
                        asset: coverAsset,
                        targetSize: CGSize(width: 220, height: 220),
                        fallbackSystemImage: cluster.isSpecialGroup ? "person.2.fill" : "person.crop.circle.fill"
                    )
                    .frame(width: 68, height: 68)
                    .clipShape(Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(Theme.hairline, lineWidth: 0.75)
                    }

                    if needsName {
                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Theme.accent, in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(Theme.background, lineWidth: 1.5)
                            }
                    }
                }

                VStack(spacing: 1) {
                    Text(cluster.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)

                    Text("\(cluster.assetIDs.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(width: 74)
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.95))
        .contextMenu {
            if !cluster.isSpecialGroup {
                Button {
                    personRenameText = needsName ? "" : cluster.name
                    renamingPerson = cluster
                } label: {
                    Label("Name Person", systemImage: "pencil")
                }
            }
        }
    }

    // MARK: - Smart Categories

    private var smartCategoriesSection: some View {
        let gridKinds: [SmartListKind] = [.notInAnyAlbum, .largestFiles, .livePhotos, .blurryPhotos]
        let receiptCount = itemCount(for: .receiptsAndChecks)
        let receiptAsset = previewAsset(for: .receiptsAndChecks)

        return VStack(alignment: .leading, spacing: 12) {
            Text("Smart Categories")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)

            // Featured full-width card for Receipts & Bank Checks (AZ/TR/RU/EN + 90-day filter + PDF export)
            Button {
                hapticManager.selectionChanged()
                path.append(.smartCategory(.receiptsAndChecks))
            } label: {
                HStack(spacing: 14) {
                    AssetThumbnailView(
                        asset: receiptAsset,
                        targetSize: CGSize(width: 180, height: 180),
                        fallbackSystemImage: SmartListKind.receiptsAndChecks.icon
                    )
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.5)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(SmartListKind.receiptsAndChecks.title)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)

                            if receiptCount > 0 {
                                Text("\(receiptCount)")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.12), in: Capsule())
                            }
                        }

                        Text("Bills & bank checks · 90-day filter & PDF export")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.98))

            LazyVGrid(columns: categoryColumns, spacing: 12) {
                ForEach(gridKinds) { kind in
                    let count = itemCount(for: kind)
                    let asset = previewAsset(for: kind)

                    QuickCleanTile(
                        title: kind.title,
                        subtitle: count > 0 ? "\(count) \(count == 1 ? "item" : "items")" : kind.subtitle,
                        systemImage: kind.icon,
                        previewAsset: asset,
                        badgeText: count > 0 ? "\(count)" : nil,
                        isDimmed: count == 0
                    ) {
                        hapticManager.selectionChanged()
                        path.append(.smartCategory(kind))
                    }
                }
            }
        }
    }

    // MARK: - Decide Later Bucket

    private var decideLaterCard: some View {
        let count = smartListsStore.bookmarkedAssetIDs.count
        let cover = smartListsStore.bookmarkedAssetIDs.first.flatMap { previewAssetsByID[$0] }

        return Button {
            hapticManager.selectionChanged()
            path.append(.decideLater)
        } label: {
            HStack(spacing: 14) {
                AssetThumbnailView(
                    asset: cover,
                    targetSize: CGSize(width: 160, height: 160),
                    fallbackSystemImage: "bookmark.fill"
                )
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Decide Later")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)

                    Text("\(count) bookmarked \(count == 1 ? "item" : "items")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.warningAmber.opacity(0.35), lineWidth: 0.75)
            }
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
    }

    // MARK: - Custom Saved Lists

    private var customListsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("My Saved Lists")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                Button {
                    hapticManager.selectionChanged()
                    isShowingCreateList = true
                } label: {
                    Label("New List", systemImage: "plus")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                }
            }

            if smartListsStore.customLists.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: "folder.badge.plus")
                        .font(.title2)
                        .foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44)
                        .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Organize as you swipe")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        Text("Create saved vaults for receipts, travel shots, or favorites right from the deck.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }

                    Spacer()
                }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
                .onTapGesture {
                    hapticManager.selectionChanged()
                    isShowingCreateList = true
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(smartListsStore.customLists) { list in
                        let cover = list.assetIDs.first.flatMap { previewAssetsByID[$0] }

                        Button {
                            hapticManager.selectionChanged()
                            path.append(.customList(list.id))
                        } label: {
                            HStack(spacing: 14) {
                                AssetThumbnailView(
                                    asset: cover,
                                    targetSize: CGSize(width: 160, height: 160),
                                    fallbackSystemImage: list.iconName
                                )
                                .frame(width: 50, height: 50)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(list.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)

                                    Text("\(list.assetIDs.count) \(list.assetIDs.count == 1 ? "item" : "items")")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Theme.textSecondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .padding(12)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
                        .contextMenu {
                            Button {
                                renameText = list.name
                                renamingList = list
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                smartListsStore.deleteCustomList(id: list.id)
                                hapticManager.selectionChanged()
                            } label: {
                                Label("Delete List", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func itemCount(for kind: SmartListKind) -> Int {
        switch kind {
        case .notInAnyAlbum, .largestFiles, .livePhotos:
            return liveCounts[kind] ?? 0
        case .receiptsAndChecks, .blurryPhotos:
            return smartListsStore.assetIDs(for: kind).count
        }
    }

    private func previewAsset(for kind: SmartListKind) -> PHAsset? {
        switch kind {
        case .notInAnyAlbum, .largestFiles, .livePhotos:
            return livePreviewIDs[kind].flatMap { previewAssetsByID[$0] }
        case .receiptsAndChecks, .blurryPhotos:
            return smartListsStore.assetIDs(for: kind).first.flatMap { previewAssetsByID[$0] }
        }
    }

    private func scheduleDebouncedReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await loadPreviews()
        }
    }

    private func loadPreviews() async {
        async let unorganizedSummary = photoLibraryManager.fetchNotInAnyAlbumSummary()
        async let largestSummary = photoLibraryManager.fetchLargestFilesSummary()
        async let liveSummary = photoLibraryManager.fetchLivePhotosSummary()

        let (unorganized, largest, live) = await (unorganizedSummary, largestSummary, liveSummary)

        liveCounts = [
            .notInAnyAlbum: unorganized.count,
            .largestFiles: largest.count,
            .livePhotos: live.count
        ]

        var updatedPreviewIDs: [SmartListKind: String] = [:]
        if let id = unorganized.previewAssetID { updatedPreviewIDs[.notInAnyAlbum] = id }
        if let id = largest.previewAssetID { updatedPreviewIDs[.largestFiles] = id }
        if let id = live.previewAssetID { updatedPreviewIDs[.livePhotos] = id }
        livePreviewIDs = updatedPreviewIDs

        var ids = Set<String>(updatedPreviewIDs.values)
        for kind in [SmartListKind.receiptsAndChecks, .blurryPhotos] {
            if let first = smartListsStore.assetIDs(for: kind).first {
                ids.insert(first)
            }
        }
        if GalleryScannerService.isFaceClusteringEnabled {
            for cluster in smartListsStore.scanSnapshot.personClusters {
                if let cover = cluster.coverAssetID ?? cluster.assetIDs.first {
                    ids.insert(cover)
                }
            }
        }
        if let firstBookmarked = smartListsStore.bookmarkedAssetIDs.first {
            ids.insert(firstBookmarked)
        }
        for list in smartListsStore.customLists {
            if let first = list.assetIDs.first {
                ids.insert(first)
            }
        }

        guard !ids.isEmpty else {
            previewAssetsByID = [:]
            return
        }
        previewAssetsByID = await photoLibraryManager.fetchPHAssets(withIDs: Array(ids))
    }
}

/// Reusable modal sheet to create a persistent custom Saved List with an SF Symbol icon.
struct CreateCustomListSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedIcon = "folder.fill"

    let onCreate: (String, String) -> Void

    private let iconOptions = [
        "folder.fill", "star.fill", "heart.fill", "doc.text.fill",
        "receipt", "airplane", "house.fill", "briefcase.fill",
        "camera.fill", "sparkles", "bookmark.fill", "tray.full.fill"
    ]

    private let iconColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 6)

    var body: some View {
        NavigationStack {
            Form {
                Section("List Name") {
                    TextField("e.g. Receipts 2026, Favorites", text: $name)
                        .submitLabel(.done)
                }

                Section("Icon") {
                    LazyVGrid(columns: iconColumns, spacing: 12) {
                        ForEach(iconOptions, id: \.self) { icon in
                            let isSelected = selectedIcon == icon
                            Button {
                                selectedIcon = icon
                            } label: {
                                Image(systemName: icon)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(isSelected ? Color.white : Theme.textPrimary)
                                    .frame(width: 40, height: 40)
                                    .background(
                                        isSelected ? Theme.accent : Theme.elevatedSurface,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .navigationTitle("New Saved List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onCreate(trimmed, selectedIcon)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
