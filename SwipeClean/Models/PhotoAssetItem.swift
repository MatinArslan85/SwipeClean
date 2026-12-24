import CoreGraphics
import Foundation
import Photos

/// Lightweight value wrapper around `PHAsset` containing snapshot metadata and cached size.
struct PhotoAssetItem: Identifiable, Hashable, @unchecked Sendable {
    let asset: PHAsset
    let id: String
    let creationDate: Date?
    let pixelWidth: Int
    let pixelHeight: Int
    let mediaType: PHAssetMediaType
    let mediaSubtypes: PHAssetMediaSubtype
    let duration: TimeInterval
    var fileSizeBytes: Int64?

    init(asset: PHAsset, fileSizeBytes: Int64? = nil) {
        self.asset = asset
        self.id = asset.localIdentifier
        self.creationDate = asset.creationDate
        self.pixelWidth = asset.pixelWidth
        self.pixelHeight = asset.pixelHeight
        self.mediaType = asset.mediaType
        self.mediaSubtypes = asset.mediaSubtypes
        self.duration = asset.duration
        self.fileSizeBytes = fileSizeBytes
    }

    var isScreenshot: Bool {
        mediaSubtypes.contains(.photoScreenshot)
    }

    var isVideo: Bool {
        mediaType == .video
    }

    var resolutionText: String {
        "\(pixelWidth) × \(pixelHeight)"
    }

    var formattedDuration: String? {
        guard isVideo, duration > 0 else { return nil }
        let totalSeconds = Int(duration.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    var aspectRatio: CGFloat {
        guard pixelHeight > 0 else { return 1.0 }
        return CGFloat(pixelWidth) / CGFloat(pixelHeight)
    }

    static func == (lhs: PhotoAssetItem, rhs: PhotoAssetItem) -> Bool {
        lhs.id == rhs.id && lhs.fileSizeBytes == rhs.fileSizeBytes
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
