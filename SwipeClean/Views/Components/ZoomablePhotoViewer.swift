import Photos
import SwiftUI
import UIKit

/// Context passed into `ZoomablePhotoViewer` when long-pressing a photo tile.
struct ZoomInspectContext: Identifiable {
    let id: String
    let item: PhotoAssetItem
    let exactFileSize: Int64?
    let badgeTitle: String?
    let badgeColor: Color

    init(
        item: PhotoAssetItem,
        exactFileSize: Int64? = nil,
        badgeTitle: String? = nil,
        badgeColor: Color = Theme.accent
    ) {
        self.id = item.id
        self.item = item
        self.exactFileSize = exactFileSize
        self.badgeTitle = badgeTitle
        self.badgeColor = badgeColor
    }
}

/// Full-screen native `UIScrollView`-backed pinch-to-zoom and double-tap photo inspector.
struct ZoomablePhotoViewer: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(\.dismiss) private var dismiss

    let context: ZoomInspectContext
    var primaryActionTitle: String? = nil
    var primaryActionIcon: String? = nil
    var primaryActionTint: Color = Theme.accent
    var onPrimaryAction: (() -> Void)? = nil

    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID
    @State private var activeAssetID: String?
    @State private var isDownloadingFromCloud = false
    @State private var cloudProgress: Double = 0
    @State private var showChrome = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image {
                ZoomableImageScrollView(image: image) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showChrome.toggle()
                    }
                }
                .ignoresSafeArea()
            } else {
                ProgressView()
                    .tint(.white)
            }

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            startLoadingFullImage()
        }
        .onDisappear {
            cancelRequest()
            image = nil
        }
    }

    // MARK: - Subviews

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 38, height: 38)
                    .background(Color.black.opacity(0.62), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    }
            }
            .buttonStyle(TactileButtonStyle())
            .accessibilityLabel("Close")

            VStack(alignment: .leading, spacing: 2) {
                if let badgeTitle = context.badgeTitle {
                    Text(badgeTitle)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(context.badgeColor)
                }

                if let date = context.item.creationDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.85))
                } else {
                    Text("Photo Details")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
            }

            Spacer()

            if isDownloadingFromCloud {
                GlassPill(
                    tint: Color.black.opacity(0.62),
                    borderColor: Color.white.opacity(0.2),
                    horizontalPadding: 10,
                    verticalPadding: 6
                ) {
                    HStack(spacing: 5) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.caption2.weight(.semibold))
                        if cloudProgress > 0 && cloudProgress < 1 {
                            Text("\(Int((cloudProgress * 100).rounded()))%")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(Color.white)
                }
            } else if let primaryActionTitle, let onPrimaryAction {
                Button(action: onPrimaryAction) {
                    HStack(spacing: 5) {
                        if let primaryActionIcon {
                            Image(systemName: primaryActionIcon)
                                .font(.caption.weight(.semibold))
                        }
                        Text(primaryActionTitle)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(primaryActionTint, in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background {
            LinearGradient(
                colors: [Color.black.opacity(0.78), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let size = context.exactFileSize, size > 0 {
                    infoChip(systemImage: "internaldrive", label: ByteFormatter.string(from: size))
                }

                infoChip(systemImage: "aspectratio", label: context.item.resolutionText)

                infoChip(systemImage: typeIcon, label: typeLabel)
            }

            Text("Pinch or double-tap to zoom")
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .background {
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.78)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private func infoChip(systemImage: String, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.72))

            Text(label)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.14), in: Capsule())
    }

    private var typeIcon: String {
        if context.item.isVideo { return "video.fill" }
        if context.item.isScreenshot { return "camera.viewfinder" }
        return "photo"
    }

    private var typeLabel: String {
        if context.item.isVideo {
            if let duration = context.item.formattedDuration {
                return "Video • \(duration)"
            }
            return "Video"
        }
        return context.item.isScreenshot ? "Screenshot" : "Photo"
    }

    // MARK: - Full-Resolution Image Loading

    private func startLoadingFullImage() {
        let assetID = context.item.id
        activeAssetID = assetID
        isDownloadingFromCloud = false
        cloudProgress = 0

        let id = photoLibraryManager.requestImage(
            for: context.item.asset,
            targetSize: DevicePerformanceProfile.zoomViewerMaxPixelSize,
            contentMode: .aspectFit,
            onProgress: { progress in
                guard activeAssetID == assetID else { return }
                cloudProgress = progress
                isDownloadingFromCloud = progress < 1.0
            },
            onUpdate: { loadedImage, isDegraded, isInCloud in
                guard activeAssetID == assetID else { return }
                if let loadedImage {
                    image = loadedImage
                }
                if isInCloud && isDegraded && loadedImage == nil {
                    isDownloadingFromCloud = true
                } else if !isDegraded {
                    isDownloadingFromCloud = false
                    cloudProgress = 1.0
                }
            }
        )
        requestID = id
    }

    private func cancelRequest() {
        activeAssetID = nil
        if requestID != PHInvalidImageRequestID {
            photoLibraryManager.cancelImageRequest(requestID)
            requestID = PHInvalidImageRequestID
        }
    }
}

// MARK: - Native UIScrollView Pinch-to-Zoom

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTap: onSingleTap)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 6.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap)
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onSingleTap: () -> Void

        init(onSingleTap: @escaping () -> Void) {
            self.onSingleTap = onSingleTap
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
            let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
            scrollView.contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
        }

        @objc func handleSingleTap() {
            onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView, let imageView else { return }
            if scrollView.zoomScale > 1.01 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let targetScale: CGFloat = 2.75
                let point = recognizer.location(in: imageView)
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let rect = CGRect(
                    x: point.x - width * 0.5,
                    y: point.y - height * 0.5,
                    width: width,
                    height: height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
