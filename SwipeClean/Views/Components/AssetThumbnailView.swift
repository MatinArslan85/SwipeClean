import Photos
import SwiftUI

/// Zero-GeometryReader, zero-animation asynchronous thumbnail loader backed by `PhotoLibraryManager`.
/// Uses `.overlay` + `.allowsHitTesting(false)` + `.contentShape(Rectangle())` so `.scaledToFill()`
/// never leaks visual bounds or touch hit-testing outside its cell, and never causes scroll jank.
struct AssetThumbnailView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager

    let asset: PHAsset?
    var targetSize: CGSize = CGSize(width: 240, height: 240)
    var fallbackSystemImage: String = "photo"

    @State private var image: UIImage?

    var body: some View {
        Theme.surface
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .allowsHitTesting(false)
                } else {
                    Image(systemName: fallbackSystemImage)
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(Theme.textTertiary)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: asset?.localIdentifier) {
                guard let asset else {
                    image = nil
                    return
                }
                let maxDim = DevicePerformanceProfile.isConstrained ? CGFloat(200) : CGFloat(320)
                let largest = max(targetSize.width, targetSize.height)
                let effectiveTargetSize: CGSize
                if largest > maxDim, largest > 0 {
                    let scale = maxDim / largest
                    effectiveTargetSize = CGSize(
                        width: targetSize.width * scale,
                        height: targetSize.height * scale
                    )
                } else {
                    effectiveTargetSize = targetSize
                }

                let loaded = await photoLibraryManager.loadThumbnail(for: asset, targetSize: effectiveTargetSize)
                guard !Task.isCancelled else { return }
                image = loaded
            }
            .onDisappear {
                image = nil
            }
    }
}
