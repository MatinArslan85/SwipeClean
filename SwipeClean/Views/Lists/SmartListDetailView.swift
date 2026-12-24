import Photos
import SwiftUI
import UniformTypeIdentifiers

/// 3-column grid for any Smart Category, Person Cluster, or Custom Saved List.
/// Supports launching Swipe Clean directly on these assets, batch selection, Trash queueing,
/// 90-day receipt filtering, and PDF export to Files.
struct SmartListDetailView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(GalleryScannerService.self) private var galleryScanner
    @Environment(TrashQueueStore.self) private var trashQueueStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.dismiss) private var dismiss

    let destination: SmartListDestination
    @Binding var selectedTab: AppTab

    @State private var items: [PhotoAssetItem] = []
    @State private var isLoading = true
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var isShowingSwipeDeck = false
    @State private var isShowingRenameAlert = false
    @State private var isShowingMergeDialog = false
    @State private var renameText = ""
    @State private var isShowingSaveToListSheet = false
    @State private var isShowingCreateList = false
    @State private var inspectedContext: ZoomInspectContext?
    @State private var visibleItemLimit = 120
    @State private var showOlderThan90DaysOnly = false
    @State private var isExportingPDF = false
    @State private var exportedPDFDocument: ReceiptPDFDocument?
    @State private var isShowingPDFExporter = false
    @State private var pdfExportNotice: String?
    @State private var reloadTask: Task<Void, Never>?
    @State private var needsReloadAfterDeck = false

    private var allDisplayedSelected: Bool {
        !displayedItems.isEmpty && selectedIDs.count == displayedItems.count
    }

    private var isReceiptsCategory: Bool {
        destination == .smartCategory(.receiptsAndChecks)
    }

    private var receiptTotalsSummary: [(currency: String, total: Double, count: Int)] {
        guard isReceiptsCategory,
              let metaByID = smartListsStore.scanSnapshot.receiptMetadataByID,
              !metaByID.isEmpty else {
            return []
        }
        let metas = displayedItems.compactMap { metaByID[$0.id] }
        return ReceiptMetadataParser.summarizeTotals(metas)
    }

    private var olderThan90DaysItems: [PhotoAssetItem] {
        guard isReceiptsCategory else { return [] }
        return items.filter {
            ReceiptPDFExporter.isOlderThan(
                days: ReceiptPDFExporter.defaultOlderThanDays,
                date: $0.creationDate
            )
        }
    }

    private var displayedItems: [PhotoAssetItem] {
        if isReceiptsCategory && showOlderThan90DaysOnly {
            return olderThan90DaysItems
        }
        return items
    }

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.background.ignoresSafeArea()

            if isLoading {
                ProgressView("Loading photos…")
                    .tint(Theme.accent)
            } else if items.isEmpty {
                EmptyStateView(
                    systemImage: emptyIcon,
                    iconTint: Theme.accent,
                    title: "No Photos Yet",
                    message: emptyMessage
                )
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        headerActions
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .zIndex(2)

                        if isReceiptsCategory {
                            receiptFilterBar
                                .padding(.horizontal, 16)
                                .zIndex(2)

                            if !receiptTotalsSummary.isEmpty {
                                receiptTotalsCard
                                    .padding(.horizontal, 16)
                                    .zIndex(2)
                            }
                        } else if case .smartSearch(_, let subtitle, _) = destination, !subtitle.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.accent)
                                Text(subtitle)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.textSecondary)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                        }

                        if let notice = pdfExportNotice {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.keepGreen)
                                Text(notice)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Theme.keepGreen.opacity(0.35), lineWidth: 0.75)
                            }
                            .padding(.horizontal, 16)
                        }

                        if displayedItems.isEmpty && isReceiptsCategory && showOlderThan90DaysOnly {
                            VStack(spacing: 8) {
                                Image(systemName: "calendar.badge.checkmark")
                                    .font(.title2)
                                    .foregroundStyle(Theme.keepGreen)
                                Text("No Receipts Older Than 90 Days")
                                    .font(.headline)
                                    .foregroundStyle(Theme.textPrimary)
                                Text("All detected receipts are from the past 90 days.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        } else {
                            LazyVGrid(columns: columns, spacing: 2) {
                                ForEach(displayedItems.prefix(visibleItemLimit)) { item in
                                    gridCell(for: item)
                                }
                            }

                            if visibleItemLimit < displayedItems.count {
                                Color.clear
                                    .frame(height: 1)
                                    .onAppear {
                                        visibleItemLimit = min(displayedItems.count, visibleItemLimit + 120)
                                    }
                            }
                        }
                    }
                    .padding(.bottom, isSelecting && !selectedIDs.isEmpty ? 92 : 24)
                }
            }

            if isSelecting && !selectedIDs.isEmpty {
                selectionBar
            }
        }
        .navigationTitle(screenTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !mergeablePersonTargets.isEmpty {
                    Menu {
                        Button {
                            renameText = screenTitle
                            isShowingRenameAlert = true
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }

                        Button {
                            isShowingMergeDialog = true
                        } label: {
                            Label("Merge with Another Person…", systemImage: "person.2.fill")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Person options")
                } else if canRename {
                    Button {
                        renameText = screenTitle
                        isShowingRenameAlert = true
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .accessibilityLabel("Rename")
                }

                if !items.isEmpty {
                    if isSelecting {
                        Button(allDisplayedSelected ? "Clear" : "Select All") {
                            hapticManager.selectionChanged()
                            if allDisplayedSelected {
                                selectedIDs.removeAll()
                            } else {
                                selectedIDs = Set(displayedItems.map(\.id))
                            }
                        }
                        .fontWeight(.medium)
                    }

                    Button(isSelecting ? "Done" : "Select") {
                        hapticManager.selectionChanged()
                        withAnimation(.easeOut(duration: 0.2)) {
                            isSelecting.toggle()
                            if !isSelecting {
                                selectedIDs.removeAll()
                            }
                        }
                    }
                    .fontWeight(isSelecting ? .semibold : .regular)
                }
            }
        }
        .fullScreenCover(isPresented: $isShowingSwipeDeck, onDismiss: {
            if needsReloadAfterDeck {
                needsReloadAfterDeck = false
                scheduleDebouncedReload()
            }
        }) {
            switch destination {
            case .smartCategory(.largestFiles):
                SwipeDeckView(
                    category: .largeFiles,
                    preloadedItems: displayedItems,
                    customTitle: screenTitle,
                    isEmbeddedTab: false,
                    selectedTab: $selectedTab
                )
            case .screenshots:
                SwipeDeckView(
                    category: .screenshots,
                    preloadedItems: displayedItems,
                    customTitle: screenTitle,
                    isEmbeddedTab: false,
                    selectedTab: $selectedTab
                )
            default:
                SwipeDeckView(
                    category: .allPhotos,
                    preloadedItems: displayedItems,
                    customTitle: screenTitle,
                    isEmbeddedTab: false,
                    selectedTab: $selectedTab
                )
            }
        }
        .fileExporter(
            isPresented: $isShowingPDFExporter,
            document: exportedPDFDocument,
            contentType: .pdf,
            defaultFilename: ReceiptPDFExporter.defaultFilename()
        ) { result in
            switch result {
            case .success:
                hapticManager.selectionChanged()
                withAnimation(.easeOut(duration: 0.2)) {
                    pdfExportNotice = "PDF saved to Files — you can now move selected receipts to Trash."
                }
            case .failure:
                break
            }
            exportedPDFDocument = nil
        }
        .alert("Rename", isPresented: $isShowingRenameAlert) {
            TextField("Name", text: $renameText)
            Button("Save") {
                applyRename(renameText)
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Merge Into…", isPresented: $isShowingMergeDialog, titleVisibility: .visible) {
            if case .personCluster(let sourceID) = destination {
                ForEach(mergeablePersonTargets) { target in
                    Button("\(target.name) (\(target.assetIDs.count) photos)") {
                        smartListsStore.mergePersonClusters(sourceID: sourceID, into: target.id)
                        hapticManager.selectionChanged()
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Add to Saved List", isPresented: $isShowingSaveToListSheet, titleVisibility: .visible) {
            ForEach(smartListsStore.customLists) { list in
                Button(list.name) {
                    for id in selectedIDs {
                        smartListsStore.addAsset(id, toList: list.id)
                    }
                    hapticManager.selectionChanged()
                    isSelecting = false
                    selectedIDs.removeAll()
                }
            }
            Button("New Saved List…") {
                isShowingCreateList = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $isShowingCreateList) {
            CreateCustomListSheet { name, icon in
                _ = smartListsStore.createCustomList(
                    name: name,
                    iconName: icon,
                    initialAssetIDs: Array(selectedIDs)
                )
                hapticManager.selectionChanged()
                isSelecting = false
                selectedIDs.removeAll()
            }
        }
        .fullScreenCover(item: $inspectedContext) { context in
            let isInTrash = trashQueueStore.contains(context.id)
            let isProtected = smartListsStore.isProtected(context.id)
            ZoomablePhotoViewer(
                context: context,
                primaryActionTitle: isInTrash ? "Restore" : (isProtected ? nil : "Move to Trash"),
                primaryActionIcon: isInTrash ? "arrow.uturn.backward" : (isProtected ? nil : "trash"),
                primaryActionTint: isInTrash ? Theme.keepGreen : Theme.deleteRed,
                onPrimaryAction: (isInTrash || !isProtected) ? {
                    if isInTrash {
                        trashQueueStore.restore(id: context.id)
                        hapticManager.restoreItem()
                    } else if !smartListsStore.isProtected(context.id) {
                        trashQueueStore.enqueue(context.item)
                        hapticManager.swipeCommitted(decision: .delete)
                    }
                    inspectedContext = nil
                } : nil
            )
        }
        .task {
            await loadItems()
        }
        .onChange(of: photoLibraryManager.libraryChangeToken) { _, _ in
            if isShowingSwipeDeck {
                needsReloadAfterDeck = true
            } else {
                scheduleDebouncedReload()
            }
        }
    }

    // MARK: - Subviews

    private var headerActions: some View {
        HStack(spacing: 10) {
            Text("\(displayedItems.count) \(displayedItems.count == 1 ? "item" : "items")")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)

            Spacer()

            if isUnnamedPersonCluster {
                Button {
                    renameText = ""
                    isShowingRenameAlert = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "pencil")
                            .font(.caption.weight(.semibold))
                        Text("Add Name")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            }

            if !displayedItems.isEmpty {
                Button {
                    hapticManager.selectionChanged()
                    isShowingSwipeDeck = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.draw")
                            .font(.caption.weight(.semibold))
                        Text("Swipe Clean")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Theme.ctaForeground)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Theme.ctaBackground, in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            }
        }
    }

    private var receiptFilterBar: some View {
        let oldCount = olderThan90DaysItems.count
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                receiptFilterPill(
                    title: "All (\(items.count))",
                    isActive: !showOlderThan90DaysOnly
                ) {
                    showOlderThan90DaysOnly = false
                    visibleItemLimit = 120
                }

                receiptFilterPill(
                    title: "Older than 90 days (\(oldCount))",
                    isActive: showOlderThan90DaysOnly
                ) {
                    showOlderThan90DaysOnly = true
                    visibleItemLimit = 120
                }

                if showOlderThan90DaysOnly && oldCount > 0 {
                    Button {
                        hapticManager.selectionChanged()
                        withAnimation(.easeOut(duration: 0.2)) {
                            isSelecting = true
                            selectedIDs = Set(olderThan90DaysItems.map(\.id))
                        }
                    } label: {
                        Label("Select All", systemImage: "checkmark.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(TactileButtonStyle())
                }
            }
        }
    }

    private var receiptTotalsCard: some View {
        let totals = receiptTotalsSummary
        let parsedCount = totals.reduce(0) { $0 + $1.count }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "sum")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accent)

                Text("Extracted Totals")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                Text("\(parsedCount) of \(displayedItems.count) parsed")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(totals, id: \.currency) { entry in
                        HStack(spacing: 5) {
                            Text(String(format: "%.2f %@", entry.total, entry.currency))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.textPrimary)

                            Text("(\(entry.count))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }

    private func receiptFilterPill(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button {
            hapticManager.selectionChanged()
            withAnimation(.easeInOut(duration: 0.2)) {
                action()
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(isActive ? Color.white : Theme.textSecondary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(isActive ? Theme.accent : Theme.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(isActive ? Theme.accent : Theme.hairline, lineWidth: 0.5)
                }
        }
        .buttonStyle(TactileButtonStyle())
    }

    private func gridCell(for item: PhotoAssetItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        let isInTrash = trashQueueStore.contains(item.id)

        return Button {
            hapticManager.selectionChanged()
            if isSelecting {
                if isSelected {
                    selectedIDs.remove(item.id)
                } else {
                    selectedIDs.insert(item.id)
                }
            } else {
                let isProtected = smartListsStore.isProtected(item.id)
                inspectedContext = ZoomInspectContext(
                    item: item,
                    exactFileSize: item.fileSizeBytes,
                    badgeTitle: isInTrash ? "In Trash" : (isProtected ? "Protected" : nil),
                    badgeColor: isInTrash ? Theme.deleteRed : Theme.accent
                )
            }
        } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    ZStack(alignment: .topTrailing) {
                        AssetThumbnailView(
                            asset: item.asset,
                            targetSize: DevicePerformanceProfile.gridThumbnailPixelSize
                        )
                        .opacity(isInTrash ? 0.45 : 1.0)

                        if isSelecting {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.9))
                                .background {
                                    if isSelected {
                                        Circle().fill(Color.white).padding(2)
                                    }
                                }
                                .padding(6)
                        } else if isInTrash {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(Theme.deleteRed, in: Circle())
                                .padding(5)
                        }

                        if item.isVideo, let duration = item.formattedDuration {
                            VStack {
                                Spacer()
                                HStack {
                                    if destination == .smartCategory(.largestFiles), let bytes = item.fileSizeBytes, bytes > 0 {
                                        Text(ByteFormatter.string(from: bytes))
                                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(Color.black.opacity(0.55), in: Capsule())
                                    }
                                    Spacer()
                                    Text(duration)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.55), in: Capsule())
                                }
                                .padding(4)
                            }
                        } else if destination == .smartCategory(.largestFiles), let bytes = item.fileSizeBytes, bytes > 0 {
                            VStack {
                                Spacer()
                                HStack {
                                    Text(ByteFormatter.string(from: bytes))
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.55), in: Capsule())
                                    Spacer()
                                }
                                .padding(4)
                            }
                        } else if isReceiptsCategory,
                                  let badge = smartListsStore.scanSnapshot.receiptMetadataByID?[item.id]?.compactBadge {
                            VStack {
                                Spacer()
                                HStack {
                                    Text(badge)
                                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.68), in: Capsule())
                                    Spacer(minLength: 0)
                                }
                                .padding(4)
                            }
                        }
                    }
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .contextMenu {
            let isProtected = smartListsStore.isProtected(item.id)
            Button {
                _ = smartListsStore.toggleProtected(assetID: item.id)
                hapticManager.selectionChanged()
            } label: {
                Label(
                    isProtected ? "Remove Protection" : "Protect Sensitive Photo",
                    systemImage: isProtected ? "lock.slash" : "lock.shield"
                )
            }

            if !isInTrash && !isProtected {
                Button(role: .destructive) {
                    trashQueueStore.enqueue(item)
                    hapticManager.swipeCommitted(decision: .delete)
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
            }

            if case .decideLater = destination {
                Button(role: .destructive) {
                    smartListsStore.unbookmarkAsset(item.id)
                    items.removeAll { $0.id == item.id }
                    hapticManager.selectionChanged()
                } label: {
                    Label("Remove from Decide Later", systemImage: "bookmark.slash")
                }
            }

            if case .customList(let listID) = destination {
                Button(role: .destructive) {
                    smartListsStore.removeAsset(item.id, fromList: listID)
                    items.removeAll { $0.id == item.id }
                    hapticManager.selectionChanged()
                } label: {
                    Label("Remove from List", systemImage: "folder.badge.minus")
                }
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 10) {
            if isReceiptsCategory {
                Button {
                    guard !isExportingPDF else { return }
                    Task {
                        await exportSelectedReceiptsToPDF()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isExportingPDF {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Theme.accent)
                        } else {
                            Image(systemName: "doc.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(isExportingPDF ? "Building…" : "Export PDF")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
                .disabled(isExportingPDF)
            } else {
                Button {
                    isShowingSaveToListSheet = true
                } label: {
                    Label("Save to List", systemImage: "folder.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            }

            Button {
                let selectedItems = displayedItems.filter { selectedIDs.contains($0.id) }
                let trashable = selectedItems.filter { !smartListsStore.isProtected($0.id) }
                let skippedProtected = selectedItems.count - trashable.count

                if !trashable.isEmpty {
                    trashQueueStore.enqueue(items: trashable)
                    hapticManager.swipeCommitted(decision: .delete)
                } else if skippedProtected > 0 {
                    hapticManager.error()
                }
                if skippedProtected > 0 {
                    pdfExportNotice = "Skipped \(skippedProtected) protected \(skippedProtected == 1 ? "photo" : "photos")."
                }
                withAnimation(.easeOut(duration: 0.2)) {
                    selectedIDs.removeAll()
                    isSelecting = false
                }
            } label: {
                Label("Trash (\(selectedIDs.count))", systemImage: "trash.fill")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Theme.deleteRed, in: Capsule())
            }
            .buttonStyle(TactileButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().overlay(Theme.hairline)
        }
    }

    // MARK: - Computed Properties

    private var screenTitle: String {
        switch destination {
        case .screenshots:
            return "Screenshots"
        case .smartCategory(let kind):
            return kind.title
        case .smartSearch(let title, _, _):
            return title
        case .decideLater:
            return "Decide Later"
        case .personCluster(let id):
            return smartListsStore.scanSnapshot.personClusters.first(where: { $0.id == id })?.name ?? "Person"
        case .customList(let uuid):
            return smartListsStore.customLists.first(where: { $0.id == uuid })?.name ?? "Saved List"
        }
    }

    private var canRename: Bool {
        switch destination {
        case .personCluster, .customList:
            return true
        case .screenshots, .smartCategory, .smartSearch, .decideLater:
            return false
        }
    }

    private var mergeablePersonTargets: [PersonCluster] {
        guard case .personCluster(let sourceID) = destination,
              let source = smartListsStore.scanSnapshot.personClusters.first(where: { $0.id == sourceID }),
              !source.isSpecialGroup else {
            return []
        }
        return smartListsStore.scanSnapshot.personClusters.filter { !$0.isSpecialGroup && $0.id != sourceID }
    }

    private var isUnnamedPersonCluster: Bool {
        guard case .personCluster(let id) = destination,
              let cluster = smartListsStore.scanSnapshot.personClusters.first(where: { $0.id == id }) else {
            return false
        }
        return !cluster.isSpecialGroup && cluster.name.hasPrefix("Person ")
    }

    private var emptyIcon: String {
        switch destination {
        case .screenshots: return "camera.viewfinder"
        case .smartCategory(let kind): return kind.icon
        case .smartSearch: return "magnifyingglass"
        case .decideLater: return "bookmark"
        case .personCluster: return "person.crop.circle"
        case .customList: return "folder"
        }
    }

    private var emptyMessage: String {
        switch destination {
        case .screenshots:
            return "No screenshots were found in your library."
        case .smartCategory(.notInAnyAlbum):
            return "Every photo and video in your library is already organized inside an album."
        case .smartCategory(.largestFiles):
            return "No large videos or photos were found in your library."
        case .smartCategory(.livePhotos):
            return "No Live Photos were found in your library."
        case .smartCategory:
            return "Run a library scan from the Clean or Lists tab to detect receipts and blurry photos."
        case .smartSearch:
            return "No photos matched your search filter."
        case .decideLater:
            return "Swipe up on any photo in the deck to bookmark it here for later review."
        case .personCluster:
            return "No photos remain in this cluster."
        case .customList:
            return "Use Save to List in the Swipe Deck to file photos into this vault."
        }
    }

    // MARK: - Actions

    private func scheduleDebouncedReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await loadItems()
        }
    }

    private func loadItems() async {
        isLoading = true
        visibleItemLimit = 120
        switch destination {
        case .screenshots:
            items = await photoLibraryManager.fetchAssets(for: .screenshots)
        case .smartCategory(.notInAnyAlbum):
            items = await photoLibraryManager.fetchNotInAnyAlbumAssets()
        case .smartCategory(.largestFiles):
            items = await photoLibraryManager.fetchAssets(for: .largeFiles)
        case .smartCategory(.livePhotos):
            items = await photoLibraryManager.fetchLivePhotoAssets()
        case .smartCategory(let kind):
            let ids = smartListsStore.assetIDs(for: kind)
            items = await photoLibraryManager.fetchAssets(withIDs: ids)
        case .smartSearch(_, _, let ids):
            items = await photoLibraryManager.fetchAssets(withIDs: ids)
        case .decideLater:
            items = await photoLibraryManager.fetchAssets(withIDs: smartListsStore.bookmarkedAssetIDs)
        case .personCluster(let id):
            let ids = smartListsStore.scanSnapshot.personClusters.first(where: { $0.id == id })?.assetIDs ?? []
            items = await photoLibraryManager.fetchAssets(withIDs: ids)
        case .customList(let uuid):
            let ids = smartListsStore.customLists.first(where: { $0.id == uuid })?.assetIDs ?? []
            items = await photoLibraryManager.fetchAssets(withIDs: ids)
        }
        isLoading = false

        if isReceiptsCategory && !items.isEmpty {
            Task {
                await galleryScanner.revalidateAndEnrichReceipts(into: smartListsStore)
                let refreshedIDs = smartListsStore.scanSnapshot.receiptsAssetIDs
                items = await photoLibraryManager.fetchAssets(withIDs: refreshedIDs)
            }
        }
    }

    private func exportSelectedReceiptsToPDF() async {
        let selectedAssets = displayedItems
            .filter { selectedIDs.contains($0.id) }
            .map(\.asset)
        guard !selectedAssets.isEmpty else { return }

        isExportingPDF = true
        pdfExportNotice = nil
        let pdfData = await ReceiptPDFExporter.exportPDFData(
            for: selectedAssets,
            metadataByID: smartListsStore.scanSnapshot.receiptMetadataByID ?? [:]
        )
        isExportingPDF = false

        guard let pdfData, !pdfData.isEmpty else { return }
        exportedPDFDocument = ReceiptPDFDocument(data: pdfData)
        isShowingPDFExporter = true
    }

    private func applyRename(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch destination {
        case .personCluster(let id):
            smartListsStore.renamePersonCluster(id: id, newName: trimmed)
        case .customList(let uuid):
            smartListsStore.renameCustomList(id: uuid, newName: trimmed)
        case .screenshots, .smartCategory, .smartSearch, .decideLater:
            break
        }
        hapticManager.selectionChanged()
    }
}
