import SwiftUI

/// Clean centered frosted glass metadata card revealed while pressing and holding the photo or video.
struct AssetMetadataOverlay: View {
    let item: PhotoAssetItem
    let exactFileSize: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: typeIcon)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.16), in: Circle())

                Text(typeLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.92))

                Spacer()
            }

            if let date = item.creationDate {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Color.white)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Date unavailable")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.72))
            }

            Divider()
                .overlay(Color.white.opacity(0.18))

            HStack(spacing: 16) {
                infoStat(
                    label: "SIZE",
                    value: exactFileSize.map { ByteFormatter.string(from: $0) } ?? "Calculating…"
                )

                infoStat(
                    label: "RESOLUTION",
                    value: item.resolutionText
                )
            }

            if item.isVideo, let duration = item.formattedDuration {
                infoStat(label: "DURATION", value: duration)
            }
        }
        .frame(maxWidth: 280, alignment: .leading)
        .padding(18)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.black.opacity(0.72))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
        }
        .shadow(color: Color.black.opacity(0.45), radius: 24, x: 0, y: 12)
        .allowsHitTesting(false)
    }

    private func infoStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(Color.white.opacity(0.58))

            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
        }
    }

    private var typeIcon: String {
        if item.isVideo {
            return "video.fill"
        }
        if item.isScreenshot {
            return "camera.viewfinder"
        }
        return "photo"
    }

    private var typeLabel: String {
        if item.isVideo {
            if let duration = item.formattedDuration {
                return "Video • \(duration)"
            }
            return "Video"
        }
        if item.isScreenshot {
            return "Screenshot"
        }
        return "Photo"
    }
}
