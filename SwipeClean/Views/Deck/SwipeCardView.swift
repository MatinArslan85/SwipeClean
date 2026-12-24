import AVFoundation
import Observation
import Photos
import SwiftUI

/// Isolated drag progress carrier read ONLY by the underlying next-card preview,
/// preventing 120Hz full-screen `SwipeDeckView.body` invalidation during card drags.
@Observable
@MainActor
final class DeckDragProgressTracker {
    var value: CGFloat = 0
}

/// High-framerate photo & live-video card supporting Light/Dark Mode, full-frame Fit/Fill toggle,
/// Swipe Up to Decide Later, Double-Tap Favorite, iCloud offline preview fallback, and hold-to-inspect metadata.
struct SwipeCardView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(HapticManager.self) private var hapticManager
    @Environment(\.colorScheme) private var colorScheme

    let item: PhotoAssetItem
    let exactFileSize: Int64?
    let targetSize: CGSize
    let useAspectFit: Bool
    let isFavorite: Bool
    let isProtected: Bool
    let programmaticSwipe: SwipeDecision?
    let dragProgressTracker: DeckDragProgressTracker
    let onRequestSize: () -> Void
    let onToggleFavorite: () -> Void
    let onSwipeDownToFolder: () -> Void
    let onBlockedProtectedDelete: () -> Void
    let onCommit: (SwipeDecision) -> Void

    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID
    @State private var activeAssetID: String?
    @State private var isDownloadingFromCloud = false
    @State private var isOfflinePreview = false
    @State private var cloudProgress: Double = 0
    @State private var showFavoriteBurst = false

    // Hold-to-inspect metadata state
    @GestureState private var isHoldingForInfo = false

    // Live video playback state
    @State private var player: AVPlayer?
    @State private var videoRequestID: PHImageRequestID = PHInvalidImageRequestID
    @State private var isPlaying = false
    @State private var isManuallyPaused = false
    @State private var isMuted = true
    @State private var playbackProgress: Double = 0
    @State private var remainingSeconds: TimeInterval?
    @State private var endObserver: NSObjectProtocol?
    @State private var timeObserverToken: Any?

    // Gesture state
    @State private var offset: CGSize = .zero
    @State private var crossedDecision: SwipeDecision?
    @State private var crossedFolderThreshold = false
    @State private var isCommitting = false
    @State private var isDragging = false

    private let commitThreshold: CGFloat = 110
    private let predictedThreshold: CGFloat = 220
    private let resetThreshold: CGFloat = 95
    private let bookmarkThreshold: CGFloat = 95
    private let bookmarkPredictedThreshold: CGFloat = 185
    private let folderThreshold: CGFloat = 95
    private let folderPredictedThreshold: CGFloat = 185

    var body: some View {
        GeometryReader { cardGeo in
            let cardSize = cardGeo.size

            ZStack {
                Theme.cardBackground

                // Photo / video poster frame supporting full-frame .aspectFit (default) or .aspectFill
                if let image {
                    if useAspectFit {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: cardSize.width, height: cardSize.height)
                    } else {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: cardSize.width, height: cardSize.height)
                            .clipped()
                            .contentShape(Rectangle())
                            .allowsHitTesting(false)
                    }
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(Theme.textSecondary)
                        if isDownloadingFromCloud {
                            Text("Loading from iCloud…")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }

                // Live inline hardware-accelerated video layer (gesture-transparent)
                if item.isVideo, let player {
                    CardVideoPlayerView(player: player)
                        .frame(width: cardSize.width, height: cardSize.height)
                        .clipped()
                        .opacity(isPlaying || playbackProgress > 0 ? 1 : 0)
                        .animation(.easeIn(duration: 0.2), value: isPlaying)
                        .allowsHitTesting(false)
                }

                // Semantic drag wash
                dragTintOverlay

                // Top chrome (status badges + KEEP/DELETE/DECIDE LATER stamps) & bottom video controls
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 6) {
                        if isDownloadingFromCloud {
                            iCloudBadge
                        } else if isOfflinePreview {
                            offlinePreviewBadge
                        }

                        if isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Color.red)
                                .frame(width: 28, height: 28)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay {
                                    Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                                }
                                .accessibilityLabel("Favorited")
                        }

                        if isProtected {
                            Image(systemName: "lock.shield.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28, height: 28)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay {
                                    Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                                }
                                .accessibilityLabel("Protected photo")
                        }

                        if swipeRatio > 0.05 && offset.width > 0 && !isDraggingUp && !isDraggingDown {
                            stampBadge(
                                title: "KEEP",
                                systemImage: "checkmark",
                                color: Theme.keepGreen
                            )
                            .rotationEffect(.degrees(-8))
                            .opacity(Double(min(1, swipeRatio * 1.15)))
                            .scaleEffect(0.88 + 0.12 * min(1, swipeRatio))
                        }

                        Spacer()

                        if swipeRatio > 0.05 && offset.width < 0 && !isDraggingUp && !isDraggingDown {
                            stampBadge(
                                title: isProtected ? "PROTECTED" : "DELETE",
                                systemImage: isProtected ? "lock.shield.fill" : "trash.fill",
                                color: isProtected ? Theme.accent : Theme.deleteRed
                            )
                            .rotationEffect(.degrees(8))
                            .opacity(Double(min(1, swipeRatio * 1.15)))
                            .scaleEffect(0.88 + 0.12 * min(1, swipeRatio))
                        }
                    }
                    .padding(18)

                    if folderRatio > 0.08 && isDraggingDown {
                        stampBadge(
                            title: "SAVE TO FOLDER",
                            systemImage: "folder.badge.plus",
                            color: Theme.accent
                        )
                        .opacity(Double(min(1, folderRatio * 1.2)))
                        .scaleEffect(0.88 + 0.12 * min(1, folderRatio))
                        .padding(.top, 4)
                    }

                    Spacer()

                    if bookmarkRatio > 0.08 && isDraggingUp {
                        stampBadge(
                            title: "DECIDE LATER",
                            systemImage: "bookmark.fill",
                            color: Theme.warningAmber
                        )
                        .opacity(Double(min(1, bookmarkRatio * 1.2)))
                        .scaleEffect(0.88 + 0.12 * min(1, bookmarkRatio))
                        .padding(.bottom, 18)
                    }

                    if item.isVideo && !isHoldingForInfo {
                        videoControlsFooter
                    }
                }
                .frame(width: cardSize.width, height: cardSize.height)

                // Double-tap heart burst feedback
                if showFavoriteBurst {
                    Image(systemName: isFavorite ? "heart.fill" : "heart.slash.fill")
                        .font(.system(size: 56, weight: .bold))
                        .foregroundStyle(isFavorite ? Color.red : Color.white)
                        .shadow(color: Color.black.opacity(0.35), radius: 12, x: 0, y: 4)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                        .allowsHitTesting(false)
                }

                // Centered metadata overlay revealed while holding the card
                if isHoldingForInfo {
                    Color.black.opacity(0.38)
                        .allowsHitTesting(false)
                        .transition(.opacity)

                    AssetMetadataOverlay(item: item, exactFileSize: exactFileSize)
                        .padding(.horizontal, 24)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous)
                    .strokeBorder(borderHighlightColor, lineWidth: max(swipeRatio, bookmarkRatio) > 0.15 ? 1.5 : 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous))
            .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isHoldingForInfo)
            .animation(.spring(response: 0.26, dampingFraction: 0.72), value: showFavoriteBurst)
        }
        .offset(x: offset.width, y: offset.height)
        .rotationEffect(.degrees((isDraggingUp || isDraggingDown) ? 0 : Double(offset.width / 22)))
        .onTapGesture(count: 2) {
            guard !isCommitting, !isHoldingForInfo else { return }
            onToggleFavorite()
            showFavoriteBurst = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(650))
                showFavoriteBurst = false
            }
        }
        .gesture(swipeGesture)
        .simultaneousGesture(holdInfoGesture)
        .onChange(of: isHoldingForInfo) { _, holding in
            if holding {
                hapticManager.selectionChanged()
                if exactFileSize == nil {
                    onRequestSize()
                }
                if let player {
                    player.pause()
                    isPlaying = false
                }
            } else {
                if !isManuallyPaused && !isDragging && !isCommitting, let player {
                    player.play()
                    isPlaying = true
                }
            }
        }
        .onAppear {
            startLoadingImage()
            if item.isVideo {
                startLoadingVideo()
            }
        }
        .onDisappear {
            cancelImageRequest()
            tearDownVideoPlayer()
            image = nil
        }
        .onChange(of: programmaticSwipe) { _, decision in
            guard let decision else { return }
            commitCard(with: decision)
        }
    }

    // MARK: - Subviews

    private var videoControlsFooter: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Spacer()

                Button {
                    togglePlayback()
                } label: {
                    GlassPill(
                        tint: Color.black.opacity(0.62),
                        borderColor: Color.white.opacity(0.18),
                        horizontalPadding: 11,
                        verticalPadding: 6
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.caption2.weight(.bold))

                            Text(videoTimeLabel)
                                .font(.caption.weight(.semibold).monospacedDigit())
                        }
                        .foregroundStyle(Color.white)
                    }
                }
                .buttonStyle(TactileButtonStyle())
                .accessibilityLabel(isPlaying ? "Pause video" : "Play video")

                Button {
                    toggleMute()
                } label: {
                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 30, height: 30)
                        .background {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .overlay(Circle().fill(Color.black.opacity(0.62)))
                        }
                        .overlay {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        }
                }
                .buttonStyle(TactileButtonStyle())
                .accessibilityLabel(isMuted ? "Unmute video" : "Mute video")
            }
            .padding(.horizontal, 14)

            if player != nil {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.24))

                        Capsule()
                            .fill(Color.white)
                            .frame(width: max(0, proxy.size.width * playbackProgress))
                            .animation(.linear(duration: 0.2), value: playbackProgress)
                    }
                }
                .frame(height: 2.5)
                .padding(.horizontal, 14)
            }
        }
        .padding(.bottom, 12)
    }

    private var videoTimeLabel: String {
        if let remaining = remainingSeconds, remaining.isFinite {
            return Self.formatDuration(max(0, remaining))
        }
        return item.formattedDuration ?? "0:00"
    }

    private var swipeRatio: CGFloat {
        min(1, abs(offset.width) / commitThreshold)
    }

    private var bookmarkRatio: CGFloat {
        guard offset.height < 0 else { return 0 }
        return min(1, abs(offset.height) / bookmarkThreshold)
    }

    private var folderRatio: CGFloat {
        guard offset.height > 0 else { return 0 }
        return min(1, offset.height / folderThreshold)
    }

    private var isDraggingUp: Bool {
        offset.height < -24 && abs(offset.height) > abs(offset.width) * 1.1
    }

    private var isDraggingDown: Bool {
        offset.height > 24 && abs(offset.height) > abs(offset.width) * 1.1
    }

    private var borderHighlightColor: Color {
        if isDraggingUp {
            return Theme.warningAmber.opacity(Double(min(0.85, bookmarkRatio)))
        }
        if isDraggingDown {
            return Theme.accent.opacity(Double(min(0.85, folderRatio)))
        }
        if offset.width < -16 {
            return (isProtected ? Theme.accent : Theme.deleteRed).opacity(Double(min(0.85, swipeRatio)))
        }
        if offset.width > 16 {
            return Theme.keepGreen.opacity(Double(min(0.85, swipeRatio)))
        }
        return Theme.hairline
    }

    private var dragTintOverlay: some View {
        Group {
            if isDraggingUp {
                Theme.warningAmber.opacity(Double(bookmarkRatio) * 0.16)
            } else if isDraggingDown {
                Theme.accent.opacity(Double(folderRatio) * 0.16)
            } else if offset.width < 0 {
                (isProtected ? Theme.accent : Theme.deleteRed).opacity(Double(swipeRatio) * 0.20)
            } else if offset.width > 0 {
                Theme.keepGreen.opacity(Double(swipeRatio) * 0.18)
            } else {
                Color.clear
            }
        }
        .allowsHitTesting(false)
    }

    private var offlinePreviewBadge: some View {
        GlassPill(
            tint: Color.black.opacity(0.62),
            borderColor: Color.white.opacity(0.18),
            horizontalPadding: 9,
            verticalPadding: 5
        ) {
            HStack(spacing: 5) {
                Image(systemName: "icloud.slash")
                    .font(.caption2.weight(.semibold))
                Text("Preview")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(Color.white)
        }
    }

    private var iCloudBadge: some View {
        GlassPill(
            tint: Color.black.opacity(0.62),
            borderColor: Color.white.opacity(0.18),
            horizontalPadding: 10,
            verticalPadding: 6
        ) {
            HStack(spacing: 6) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.caption.weight(.semibold))
                if cloudProgress > 0 && cloudProgress < 1 {
                    Text("\(Int((cloudProgress * 100).rounded()))%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.white)
                }
            }
            .foregroundStyle(Color.white)
        }
    }

    private func stampBadge(title: String, systemImage: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
            Text(title)
                .font(.callout.weight(.heavy))
                .tracking(1.1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            (colorScheme == .dark ? Color.black : Color.white).opacity(0.85),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(color, lineWidth: 2)
        }
    }

    // MARK: - Gesture Handling

    private var holdInfoGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.25, maximumDistance: 14)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHoldingForInfo) { value, state, _ in
                switch value {
                case .second(true, _):
                    state = true
                default:
                    state = false
                }
            }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                guard !isCommitting, !isHoldingForInfo else { return }

                if !isDragging {
                    isDragging = true
                    hapticManager.prepareForSwipe()
                    if let player {
                        player.pause()
                        isPlaying = false
                    }
                }

                let dx = value.translation.width
                let rawDy = value.translation.height
                let upwardDominant = rawDy < -24 && abs(rawDy) > abs(dx) * 1.15
                let downwardDominant = rawDy > 24 && abs(rawDy) > abs(dx) * 1.15

                if upwardDominant {
                    crossedFolderThreshold = false
                    offset = CGSize(width: dx * 0.28, height: rawDy)
                    dragProgressTracker.value = min(1, abs(rawDy) / 130)
                    if rawDy <= -bookmarkThreshold {
                        if crossedDecision != .bookmark {
                            crossedDecision = .bookmark
                            hapticManager.thresholdCrossed(for: .bookmark)
                        }
                    } else if abs(rawDy) < bookmarkThreshold - 15 {
                        crossedDecision = nil
                    }
                } else if downwardDominant {
                    crossedDecision = nil
                    offset = CGSize(width: dx * 0.28, height: rawDy * 0.72)
                    dragProgressTracker.value = 0
                    if rawDy >= folderThreshold {
                        if !crossedFolderThreshold {
                            crossedFolderThreshold = true
                            hapticManager.selectionChanged()
                        }
                    } else if rawDy < folderThreshold - 15 {
                        crossedFolderThreshold = false
                    }
                } else {
                    crossedFolderThreshold = false
                    let dy = rawDy * 0.22
                    offset = CGSize(width: dx, height: dy)
                    dragProgressTracker.value = min(1, abs(dx) / 130)

                    if dx <= -commitThreshold {
                        if crossedDecision != .delete {
                            crossedDecision = .delete
                            if isProtected {
                                hapticManager.error()
                            } else {
                                hapticManager.thresholdCrossed(for: .delete)
                            }
                        }
                    } else if dx >= commitThreshold {
                        if crossedDecision != .keep {
                            crossedDecision = .keep
                            hapticManager.thresholdCrossed(for: .keep)
                        }
                    } else if abs(dx) < resetThreshold {
                        crossedDecision = nil
                    }
                }
            }
            .onEnded { value in
                let wasDragging = isDragging
                isDragging = false
                guard !isCommitting, wasDragging else { return }

                let dx = value.translation.width
                let dy = value.translation.height
                let predictedX = value.predictedEndTranslation.width
                let predictedY = value.predictedEndTranslation.height

                let upwardDominant = dy < -24 && abs(dy) > abs(dx) * 1.15
                let downwardDominant = dy > 24 && abs(dy) > abs(dx) * 1.15

                if upwardDominant && (dy <= -bookmarkThreshold || predictedY <= -bookmarkPredictedThreshold) {
                    commitCard(with: .bookmark)
                } else if downwardDominant && (dy >= folderThreshold || predictedY >= folderPredictedThreshold) {
                    crossedDecision = nil
                    crossedFolderThreshold = false
                    withAnimation(Theme.snapBackSpring) {
                        offset = .zero
                        dragProgressTracker.value = 0
                    }
                    onSwipeDownToFolder()
                } else if dx <= -commitThreshold || predictedX <= -predictedThreshold {
                    if isProtected {
                        crossedDecision = nil
                        crossedFolderThreshold = false
                        withAnimation(Theme.snapBackSpring) {
                            offset = .zero
                            dragProgressTracker.value = 0
                        }
                        onBlockedProtectedDelete()
                    } else {
                        commitCard(with: .delete)
                    }
                } else if dx >= commitThreshold || predictedX >= predictedThreshold {
                    commitCard(with: .keep)
                } else {
                    crossedDecision = nil
                    crossedFolderThreshold = false
                    withAnimation(Theme.snapBackSpring) {
                        offset = .zero
                        dragProgressTracker.value = 0
                    }
                    if !isManuallyPaused && !isHoldingForInfo, let player {
                        player.play()
                        isPlaying = true
                    }
                }
            }
    }

    private func commitCard(with decision: SwipeDecision) {
        guard !isCommitting else { return }
        isCommitting = true

        player?.pause()
        player?.isMuted = true
        isPlaying = false

        let targetOffset: CGSize
        switch decision {
        case .delete:
            targetOffset = CGSize(width: -540, height: 34)
        case .keep:
            targetOffset = CGSize(width: 540, height: 34)
        case .bookmark:
            targetOffset = CGSize(width: 0, height: -640)
        }
        withAnimation(Theme.swipeSpring) {
            offset = targetOffset
            dragProgressTracker.value = 1.0
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(190))
            onCommit(decision)
        }
    }

    // MARK: - Video Playback

    private func startLoadingVideo() {
        let assetID = item.id
        activeAssetID = assetID

        let id = photoLibraryManager.requestPlayerItem(
            for: item.asset,
            onProgress: { progress in
                guard activeAssetID == assetID else { return }
                cloudProgress = progress
                isDownloadingFromCloud = progress < 1.0
            },
            onCompletion: { playerItem in
                guard activeAssetID == assetID, !isCommitting, let playerItem else { return }
                isDownloadingFromCloud = false
                cloudProgress = 1.0
                configurePlayer(with: playerItem)
            }
        )
        videoRequestID = id
    }

    private func configurePlayer(with playerItem: AVPlayerItem) {
        tearDownObserversOnly()

        try? AVAudioSession.sharedInstance().setCategory(
            isMuted ? .ambient : .playback,
            options: isMuted ? [.mixWithOthers] : []
        )

        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.isMuted = isMuted
        avPlayer.actionAtItemEnd = .none

        let durationSeconds = playerItem.asset.duration.seconds
        if durationSeconds.isFinite && durationSeconds > 0 {
            remainingSeconds = durationSeconds
        } else if item.duration > 0 {
            remainingSeconds = item.duration
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard !isManuallyPaused, !isDragging, !isHoldingForInfo, !isCommitting else { return }
                avPlayer.seek(to: .zero)
                avPlayer.play()
                isPlaying = true
            }
        }

        let interval = CMTime(
            seconds: DevicePerformanceProfile.isConstrained ? 0.5 : 0.25,
            preferredTimescale: 600
        )
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                let total = avPlayer.currentItem?.duration.seconds ?? item.duration
                guard total.isFinite, total > 0 else { return }
                let current = max(0, time.seconds)
                let newProgress = min(1.0, max(0.0, current / total))
                if abs(newProgress - playbackProgress) >= 0.015 {
                    playbackProgress = newProgress
                }
                let newRemaining = max(0, total - current)
                if Int(newRemaining.rounded(.down)) != Int((remainingSeconds ?? -1).rounded(.down)) {
                    remainingSeconds = newRemaining
                }
            }
        }

        player = avPlayer

        if !isManuallyPaused && !isDragging && !isHoldingForInfo && !isCommitting {
            avPlayer.play()
            isPlaying = true
        }
    }

    private func togglePlayback() {
        guard let player else { return }
        hapticManager.selectionChanged()

        if isPlaying {
            player.pause()
            isPlaying = false
            isManuallyPaused = true
        } else {
            player.play()
            isPlaying = true
            isManuallyPaused = false
        }
    }

    private func toggleMute() {
        hapticManager.selectionChanged()
        isMuted.toggle()
        player?.isMuted = isMuted

        if isMuted {
            try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    private func tearDownObserversOnly() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let token = timeObserverToken, let existingPlayer = player {
            existingPlayer.removeTimeObserver(token)
            timeObserverToken = nil
        }
    }

    private func tearDownVideoPlayer() {
        if videoRequestID != PHInvalidImageRequestID {
            photoLibraryManager.cancelImageRequest(videoRequestID)
            videoRequestID = PHInvalidImageRequestID
        }
        tearDownObserversOnly()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        isManuallyPaused = false
        playbackProgress = 0
        remainingSeconds = nil
    }

    // MARK: - Image Loading

    private func startLoadingImage() {
        let assetID = item.id
        activeAssetID = assetID
        isDownloadingFromCloud = false
        isOfflinePreview = false
        cloudProgress = 0

        let id = photoLibraryManager.requestImage(
            for: item.asset,
            targetSize: targetSize,
            contentMode: useAspectFit ? .aspectFit : .aspectFill,
            onProgress: { progress in
                guard activeAssetID == assetID else { return }
                cloudProgress = progress
                isDownloadingFromCloud = progress < 1.0
            },
            onOfflineFallback: { usedFallback in
                guard activeAssetID == assetID else { return }
                isOfflinePreview = usedFallback
                if usedFallback {
                    isDownloadingFromCloud = false
                }
            },
            onUpdate: { loadedImage, isDegraded, isInCloud in
                guard activeAssetID == assetID else { return }
                if let loadedImage {
                    image = loadedImage
                }
                if isInCloud && loadedImage == nil && !isOfflinePreview {
                    isDownloadingFromCloud = true
                } else if !isDegraded {
                    isDownloadingFromCloud = false
                    cloudProgress = 1.0
                }
            }
        )
        requestID = id
    }

    private func cancelImageRequest() {
        activeAssetID = nil
        if requestID != PHInvalidImageRequestID {
            photoLibraryManager.cancelImageRequest(requestID)
            requestID = PHInvalidImageRequestID
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
