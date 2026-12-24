import Photos
import SwiftUI

/// Adaptive Light & Dark Mode swipe cleaning workspace.
/// Works seamlessly both as embedded Tab 3 (with live category switcher menu)
/// and as a pushed session for a specific Month, Smart Category, or Saved List.
struct SwipeDeckView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(StatsStore.self) private var statsStore
    @Environment(TrashQueueStore.self) private var trashQueueStore
    @Environment(SmartListsStore.self) private var smartListsStore
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    let initialCategory: CleaningCategory
    let initialMonthGroup: MonthGroup?
    let initialCustomAssetIDs: [String]?
    let initialPreloadedItems: [PhotoAssetItem]?
    let initialCustomTitle: String?
    let isEmbeddedTab: Bool
    var selectedTab: Binding<AppTab>?
    var onOpenVideoCompression: (() -> Void)?

    @AppStorage("com.swipeclean.deckUseAspectFit") private var useAspectFit = true
    @State private var viewModel: SwipeDeckViewModel?
    @State private var dragProgressTracker = DeckDragProgressTracker()
    @State private var cardTargetSize = CGSize(width: 1080, height: 1440)
    @State private var isShowingTrashSheet = false
    @State private var isShowingSaveToListDialog = false
    @State private var isShowingCreateListSheet = false
    @State private var isShowingSwipeDownFolderSheet = false
    @State private var isShowingNewAlbumAlert = false
    @State private var newAlbumName = ""
    @State private var savedToastText: String?

    init(
        category: CleaningCategory,
        monthGroup: MonthGroup? = nil,
        customAssetIDs: [String]? = nil,
        preloadedItems: [PhotoAssetItem]? = nil,
        customTitle: String? = nil,
        isEmbeddedTab: Bool = false,
        selectedTab: Binding<AppTab>? = nil,
        onOpenVideoCompression: (() -> Void)? = nil
    ) {
        self.initialCategory = category
        self.initialMonthGroup = monthGroup
        self.initialCustomAssetIDs = customAssetIDs
        self.initialPreloadedItems = preloadedItems
        self.initialCustomTitle = customTitle
        self.isEmbeddedTab = isEmbeddedTab
        self.selectedTab = selectedTab
        self.onOpenVideoCompression = onOpenVideoCompression
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            VStack(spacing: 10) {
                SessionProgressBar(
                    title: viewModel?.displayTitle ?? (initialCustomTitle ?? initialMonthGroup?.title ?? initialCategory.title),
                    isEmbeddedTab: isEmbeddedTab,
                    reviewedCount: viewModel?.state.reviewedCount ?? 0,
                    totalCount: viewModel?.state.totalCount ?? 0,
                    isFinished: viewModel?.state.isFinished ?? false,
                    progress: viewModel?.state.progress ?? 0,
                    queuedCount: trashQueueStore.count,
                    queuedBytes: trashQueueStore.totalBytes,
                    onBack: { dismiss() },
                    onTapTrash: openTrash,
                    sourceMenu: {
                        sourcePickerMenu
                    }
                )
                .zIndex(2)

                if let onOpenVideoCompression, initialCategory == .largeFiles {
                    Button {
                        hapticManager.selectionChanged()
                        onOpenVideoCompression()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "film.stack")
                                .font(.caption.weight(.semibold))
                            Text("Compress Large Videos (HEVC) with Preview")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Theme.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
                    .padding(.horizontal, 14)
                    .zIndex(2)
                }

                GeometryReader { proxy in
                    let rawWidth = max(320, proxy.size.width * displayScale)
                    let rawHeight = max(420, proxy.size.height * displayScale)
                    let maxEdge = DevicePerformanceProfile.deckMaxPixelEdge
                    let scaleCap = min(1.0, maxEdge / max(rawWidth, rawHeight))
                    let target = CGSize(
                        width: rawWidth * scaleCap,
                        height: rawHeight * scaleCap
                    )

                    ZStack {
                        if let viewModel {
                            if viewModel.isLoading {
                                loadingState
                            } else if viewModel.state.totalCount == 0 {
                                EmptyStateView(
                                    systemImage: "checkmark.circle",
                                    iconTint: Theme.keepGreen,
                                    title: "All Clear",
                                    message: "There are no items left in \(viewModel.displayTitle).",
                                    ctaTitle: isEmbeddedTab ? "Switch Category" : "Back",
                                    onAction: {
                                        if isEmbeddedTab {
                                            Task {
                                                await viewModel.switchSource(
                                                    category: .allPhotos,
                                                    targetSize: cardTargetSize
                                                )
                                            }
                                        } else {
                                            dismiss()
                                        }
                                    }
                                )
                            } else if viewModel.state.isFinished {
                                finishedState(viewModel: viewModel)
                            } else {
                                deckStack(
                                    viewModel: viewModel,
                                    cardSize: proxy.size,
                                    targetSize: target
                                )
                            }
                        } else {
                            loadingState
                        }

                        if let toast = savedToastText {
                            VStack {
                                GlassPill(
                                    tint: Theme.accent.opacity(0.92),
                                    borderColor: Color.white.opacity(0.22)
                                ) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption.weight(.bold))
                                        Text(toast)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(Color.white)
                                }
                                .padding(.top, 10)
                                Spacer()
                            }
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .onAppear { cardTargetSize = target }
                    .onChange(of: proxy.size) { _, _ in cardTargetSize = target }
                }
                .padding(.horizontal, 14)
                .zIndex(1)

                Text("Left trash · Right keep · Up later · Down folder · Hold info")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .opacity(shouldShowHint ? 1 : 0)
                    .animation(.easeOut(duration: 0.25), value: shouldShowHint)
                    .zIndex(2)

                if let viewModel, viewModel.currentItem != nil {
                    quickAlbumBar(viewModel: viewModel)
                        .zIndex(2)
                }

                let currentIsProtected = viewModel?.currentItem.map { smartListsStore.isProtected($0.id) } ?? false
                DeckActionBar(
                    canUndo: viewModel?.state.canUndo ?? false,
                    isDisabled: viewModel?.currentItem == nil || viewModel?.pendingProgrammaticSwipe != nil,
                    isProtected: currentIsProtected,
                    onDelete: {
                        if currentIsProtected {
                            hapticManager.error()
                            showToast("Protected — unlock shield to trash")
                        } else {
                            viewModel?.triggerButtonSwipe(.delete)
                        }
                    },
                    onUndo: {
                        dragProgressTracker.value = 0
                        viewModel?.undo(
                            targetSize: cardTargetSize,
                            contentMode: useAspectFit ? .aspectFit : .aspectFill
                        )
                    },
                    onToggleProtect: {
                        guard let currentID = viewModel?.currentItem?.id else { return }
                        let nowProtected = smartListsStore.toggleProtected(assetID: currentID)
                        hapticManager.selectionChanged()
                        showToast(nowProtected ? "Protected from cleanup" : "Protection removed")
                    },
                    onSaveToList: {
                        guard viewModel?.currentItem != nil else { return }
                        hapticManager.selectionChanged()
                        isShowingSaveToListDialog = true
                    },
                    onKeep: { viewModel?.triggerButtonSwipe(.keep) }
                )
                .padding(.bottom, 6)
                .zIndex(2)
            }
        }
        .navigationBarHidden(true)
        .task {
            if viewModel == nil {
                let vm = SwipeDeckViewModel(
                    category: initialCategory,
                    monthGroup: initialMonthGroup,
                    customAssetIDs: initialCustomAssetIDs,
                    preloadedItems: initialPreloadedItems,
                    customTitle: initialCustomTitle,
                    photoLibraryManager: photoLibraryManager,
                    statsStore: statsStore,
                    trashQueueStore: trashQueueStore,
                    smartListsStore: smartListsStore,
                    hapticManager: hapticManager
                )
                viewModel = vm
                let mode: PHImageContentMode = useAspectFit ? .aspectFit : .aspectFill
                await vm.loadAssets(targetSize: cardTargetSize, contentMode: mode)
                if isEmbeddedTab && initialCategory == .screenshots && vm.state.totalCount == 0 {
                    await vm.switchSource(category: .allPhotos, targetSize: cardTargetSize, contentMode: mode)
                }
            }
        }
        .onChange(of: viewModel?.currentItem?.id) { _, _ in
            dragProgressTracker.value = 0
        }
        .onDisappear {
            viewModel?.cleanup()
        }
        .sheet(isPresented: $isShowingTrashSheet) {
            TrashReviewView(selectedTab: selectedTab, isPresentedAsSheet: true)
        }
        .confirmationDialog("Save to List", isPresented: $isShowingSaveToListDialog, titleVisibility: .visible) {
            ForEach(smartListsStore.customLists) { list in
                Button(list.name) {
                    saveCurrentItem(to: list)
                }
            }
            Button("New Saved List…") {
                isShowingCreateListSheet = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $isShowingCreateListSheet) {
            CreateCustomListSheet { name, icon in
                guard let currentID = viewModel?.currentItem?.id else { return }
                let created = smartListsStore.createCustomList(
                    name: name,
                    iconName: icon,
                    initialAssetIDs: [currentID]
                )
                hapticManager.selectionChanged()
                showToast("Saved to \(created.name)")
            }
        }
        .sheet(isPresented: $isShowingSwipeDownFolderSheet) {
            SaveToFolderSheet(
                savedLists: smartListsStore.customLists,
                albums: viewModel?.userAlbums ?? [],
                onCreateSavedList: { name, icon in
                    guard let currentID = viewModel?.currentItem?.id else { return }
                    let created = smartListsStore.createCustomList(
                        name: name,
                        iconName: icon,
                        initialAssetIDs: [currentID]
                    )
                    hapticManager.selectionChanged()
                    showToast("Created & saved to \(created.name)")
                },
                onCreatePhotosAlbum: { name in
                    guard let viewModel else { return }
                    Task {
                        if let album = await viewModel.createAlbumAndFileCurrentItem(named: name) {
                            showToast("Created & filed in \(album.title)")
                        }
                    }
                },
                onSelectSavedList: { list in
                    saveCurrentItem(to: list)
                },
                onSelectPhotosAlbum: { album in
                    guard let viewModel else { return }
                    Task {
                        if await viewModel.fileCurrentItem(into: album) {
                            showToast("Filed in \(album.title)")
                        }
                    }
                }
            )
        }
        .alert("New Photos Album", isPresented: $isShowingNewAlbumAlert) {
            TextField("Album name", text: $newAlbumName)
            Button("Create & File") {
                let name = newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
                newAlbumName = ""
                guard !name.isEmpty, let viewModel else { return }
                Task {
                    if let album = await viewModel.createAlbumAndFileCurrentItem(named: name) {
                        showToast("Filed in \(album.title)")
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                newAlbumName = ""
            }
        } message: {
            Text("Creates a native Photos album and files the current item into it.")
        }
    }

    // MARK: - Source Picker Menu (Embedded Tab 3)

    private var sourcePickerMenu: some View {
        Menu {
            Section("Library") {
                ForEach(CleaningCategory.allCases) { category in
                    Button {
                        switchTo(category: category)
                    } label: {
                        Label(category.title, systemImage: category.systemImageName)
                    }
                }
            }

            let scannedKinds = SmartListKind.allCases.filter {
                !smartListsStore.assetIDs(for: $0).isEmpty
            }
            if !scannedKinds.isEmpty {
                Section("Smart Categories") {
                    ForEach(scannedKinds) { kind in
                        Button {
                            switchToSmartList(kind)
                        } label: {
                            Label(kind.title, systemImage: kind.icon)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(viewModel?.displayTitle ?? initialCategory.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
    }

    // MARK: - Deck Stack

    private var shouldShowHint: Bool {
        guard let viewModel else { return false }
        return !viewModel.isLoading && !viewModel.hasSwipedOnce && viewModel.currentItem != nil
    }

    @ViewBuilder
    private func deckStack(viewModel: SwipeDeckViewModel, cardSize: CGSize, targetSize: CGSize) -> some View {
        ZStack {
            if let nextItem = viewModel.nextItem {
                NextCardPreviewLayer(
                    nextItem: nextItem,
                    cardSize: cardSize,
                    colorScheme: colorScheme,
                    dragProgressTracker: dragProgressTracker
                )
            }

            if let currentItem = viewModel.currentItem {
                let isProtected = smartListsStore.isProtected(currentItem.id)
                SwipeCardView(
                    item: currentItem,
                    exactFileSize: viewModel.state.size(for: currentItem.id),
                    targetSize: targetSize,
                    useAspectFit: useAspectFit,
                    isFavorite: viewModel.isFavorite(currentItem),
                    isProtected: isProtected,
                    programmaticSwipe: viewModel.pendingProgrammaticSwipe,
                    dragProgressTracker: dragProgressTracker,
                    onRequestSize: {
                        Task {
                            await viewModel.ensureFileSizeLoaded(for: currentItem)
                        }
                    },
                    onToggleFavorite: {
                        Task {
                            if let favorited = await viewModel.toggleFavoriteForCurrentItem() {
                                showToast(favorited ? "Added to Favorites" : "Removed from Favorites")
                            }
                        }
                    },
                    onSwipeDownToFolder: {
                        hapticManager.selectionChanged()
                        isShowingSwipeDownFolderSheet = true
                    },
                    onBlockedProtectedDelete: {
                        hapticManager.error()
                        showToast("Protected — unlock shield to trash")
                    },
                    onCommit: { decision in
                        let mode: PHImageContentMode = useAspectFit ? .aspectFit : .aspectFill
                        if decision == .delete && smartListsStore.isProtected(currentItem.id) {
                            hapticManager.error()
                            showToast("Protected — kept safely")
                            viewModel.handleSwipe(.keep, targetSize: targetSize, contentMode: mode)
                        } else {
                            if decision == .bookmark {
                                showToast("Saved to Decide Later")
                            }
                            viewModel.handleSwipe(decision, targetSize: targetSize, contentMode: mode)
                        }
                    }
                )
                .id(currentItem.id)
                .frame(width: cardSize.width, height: cardSize.height)
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.14),
                    radius: DevicePerformanceProfile.isConstrained ? 8 : 16,
                    x: 0,
                    y: DevicePerformanceProfile.isConstrained ? 5 : 10
                )

                // One-tap Fit / Fill framing toggle
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            hapticManager.selectionChanged()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                useAspectFit.toggle()
                            }
                        } label: {
                            Image(systemName: useAspectFit
                                  ? "arrow.up.left.and.arrow.down.right"
                                  : "arrow.down.right.and.arrow.up.left")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.white)
                                .frame(width: 32, height: 32)
                                .background(Color.black.opacity(0.54), in: Circle())
                                .overlay {
                                    Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5)
                                }
                        }
                        .buttonStyle(TactileButtonStyle())
                        .accessibilityLabel(useAspectFit ? "Switch to Fill frame" : "Switch to Full Fit frame")
                        .padding(14)
                    }
                    Spacer()
                }
                .frame(width: cardSize.width, height: cardSize.height)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
    }

    // MARK: - Quick Album Bar (Slidebox-style)

    private func quickAlbumBar(viewModel: SwipeDeckViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    hapticManager.selectionChanged()
                    isShowingNewAlbumAlert = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.bold))
                        Text("Album")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Theme.accent.opacity(0.28), lineWidth: 0.5)
                    }
                }
                .buttonStyle(TactileButtonStyle())

                ForEach(viewModel.userAlbums.prefix(15)) { album in
                    Button {
                        Task {
                            if await viewModel.fileCurrentItem(into: album) {
                                showToast("Filed in \(album.title)")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "rectangle.stack")
                                .font(.caption2)
                                .foregroundStyle(Theme.textSecondary)
                            Text(album.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Theme.surface, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(TactileButtonStyle())
                }
            }
            .padding(.horizontal, 16)
        }
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(Theme.accent)

            Text("Loading photos…")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func finishedState(viewModel: SwipeDeckViewModel) -> some View {
        Group {
            if trashQueueStore.count > 0 {
                EmptyStateView(
                    systemImage: "trash.circle.fill",
                    iconTint: Theme.deleteRed,
                    title: "Session Complete",
                    message: "You reviewed all \(viewModel.state.totalCount) items. Review your Trash Queue before deleting.",
                    detailText: "\(trashQueueStore.count) in Trash • \(ByteFormatter.string(from: trashQueueStore.totalBytes))",
                    ctaTitle: "Review Trash Queue",
                    secondaryTitle: isEmbeddedTab ? "Switch Category" : "Back",
                    onAction: openTrash,
                    onSecondaryAction: {
                        if isEmbeddedTab {
                            switchTo(category: .allPhotos)
                        } else {
                            dismiss()
                        }
                    }
                )
            } else {
                EmptyStateView(
                    systemImage: "checkmark.circle.fill",
                    iconTint: Theme.keepGreen,
                    title: "Everything Kept",
                    message: "You finished reviewing \(viewModel.displayTitle) with nothing queued for deletion.",
                    ctaTitle: isEmbeddedTab ? "Browse All Photos" : "Done",
                    onAction: {
                        if isEmbeddedTab {
                            switchTo(category: .allPhotos)
                        } else {
                            dismiss()
                        }
                    }
                )
            }
        }
    }

    // MARK: - Actions

    private func openTrash() {
        hapticManager.selectionChanged()
        if isEmbeddedTab, let selectedTab {
            selectedTab.wrappedValue = .trash
        } else {
            isShowingTrashSheet = true
        }
    }

    private func switchTo(category: CleaningCategory) {
        guard let viewModel else { return }
        hapticManager.selectionChanged()
        let mode: PHImageContentMode = useAspectFit ? .aspectFit : .aspectFill
        Task {
            await viewModel.switchSource(
                category: category,
                monthGroup: nil,
                customAssetIDs: nil,
                preloadedItems: nil,
                customTitle: nil,
                targetSize: cardTargetSize,
                contentMode: mode
            )
        }
    }

    private func switchToSmartList(_ kind: SmartListKind) {
        guard let viewModel else { return }
        let ids = smartListsStore.assetIDs(for: kind)
        hapticManager.selectionChanged()
        let mode: PHImageContentMode = useAspectFit ? .aspectFit : .aspectFill
        Task {
            await viewModel.switchSource(
                category: .allPhotos,
                monthGroup: nil,
                customAssetIDs: ids,
                preloadedItems: nil,
                customTitle: kind.title,
                targetSize: cardTargetSize,
                contentMode: mode
            )
        }
    }

    private func saveCurrentItem(to list: CustomPhotoList) {
        guard let currentID = viewModel?.currentItem?.id else { return }
        smartListsStore.addAsset(currentID, toList: list.id)
        hapticManager.selectionChanged()
        showToast("Saved to \(list.name)")
    }

    private func showToast(_ message: String) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            savedToastText = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            withAnimation(.easeOut(duration: 0.22)) {
                if savedToastText == message {
                    savedToastText = nil
                }
            }
        }
    }
}

/// Isolated observer for `DeckDragProgressTracker` so only the next-card preview scales during 120Hz drags.
private struct NextCardPreviewLayer: View {
    let nextItem: PhotoAssetItem
    let cardSize: CGSize
    let colorScheme: ColorScheme
    let dragProgressTracker: DeckDragProgressTracker

    var body: some View {
        let progress = dragProgressTracker.value
        RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous)
            .fill(Theme.cardBackground)
            .frame(width: cardSize.width, height: cardSize.height)
            .overlay {
                AssetThumbnailView(
                    asset: nextItem.asset,
                    targetSize: DevicePerformanceProfile.isConstrained
                        ? CGSize(width: 240, height: 320)
                        : CGSize(width: 320, height: 420)
                )
                .frame(width: cardSize.width, height: cardSize.height)
                .opacity(colorScheme == .dark ? 0.65 : 0.78)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
            .scaleEffect(0.93 + 0.07 * progress)
            .offset(y: 16 * (1 - progress))
            .opacity(0.55 + 0.45 * progress)
            .allowsHitTesting(false)
    }
}
