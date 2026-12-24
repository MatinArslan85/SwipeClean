import Photos
import SwiftUI

/// Minimal, high-trust Photo Library access screen supporting Light & Dark Mode seamlessly.
struct PermissionView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(\.colorScheme) private var colorScheme
    @State private var isRequesting = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 24)

                cardStackIllustration
                    .padding(.bottom, 40)

                VStack(alignment: .leading, spacing: 14) {
                    Text("Clean your library,\none swipe at a time.")
                        .font(.system(size: 32, weight: .bold))
                        .tracking(-0.6)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                        .lineSpacing(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)

                VStack(alignment: .leading, spacing: 16) {
                    privacyRow(
                        systemImage: "lock.shield",
                        text: "100% on-device. Photos never leave your device."
                    )
                    privacyRow(
                        systemImage: "hand.draw",
                        text: "Swipe left to trash, right to keep."
                    )
                    privacyRow(
                        systemImage: "checkmark.shield",
                        text: "Review your queue before anything is deleted."
                    )
                }
                .padding(.horizontal, 28)
                .padding(.top, 28)

                Spacer(minLength: 32)

                actionFooter
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
            }
        }
    }

    // MARK: - Subviews

    private var cardStackIllustration: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.surface)
                .frame(width: 144, height: 184)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75)
                }
                .rotationEffect(.degrees(-8))
                .offset(x: -26, y: 10)

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.surface)
                .frame(width: 144, height: 184)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75)
                }
                .rotationEffect(.degrees(8))
                .offset(x: 26, y: 10)

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(colorScheme == .dark ? Theme.elevatedSurface : Color(uiColor: .systemBackground))
                .frame(width: 152, height: 194)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75)
                }
                .overlay {
                    VStack(spacing: 14) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(Theme.accent)

                        HStack(spacing: 18) {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Theme.deleteRed)
                                .frame(width: 30, height: 30)
                                .background(Theme.deleteRed.opacity(0.14), in: Circle())

                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Theme.keepGreen)
                                .frame(width: 30, height: 30)
                                .background(Theme.keepGreen.opacity(0.14), in: Circle())
                        }
                    }
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.12),
                    radius: 20,
                    x: 0,
                    y: 10
                )
        }
        .accessibilityHidden(true)
    }

    private func privacyRow(systemImage: String, text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.accent)
                .frame(width: 24, alignment: .center)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var actionFooter: some View {
        switch photoLibraryManager.authorizationStatus {
        case .denied:
            VStack(spacing: 12) {
                Label("Photo access is turned off in Settings.", systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)

                Button {
                    photoLibraryManager.openSystemSettings()
                } label: {
                    Text("Open Settings")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.ctaForeground)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Theme.ctaBackground, in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
            }

        case .restricted:
            VStack(spacing: 10) {
                Label("Photo Library access is restricted", systemImage: "lock.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)

                Text("Access is limited by Screen Time or device management policies. You can adjust this in iOS Settings.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }

        default:
            VStack(spacing: 12) {
                Button {
                    guard !isRequesting else { return }
                    isRequesting = true
                    Task {
                        _ = await photoLibraryManager.requestAuthorization()
                        isRequesting = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isRequesting {
                            ProgressView()
                                .tint(Theme.ctaForeground)
                        } else {
                            Text("Allow Photo Access")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .foregroundStyle(Theme.ctaForeground)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Theme.ctaBackground, in: Capsule())
                }
                .buttonStyle(TactileButtonStyle())
                .disabled(isRequesting)

                Text("Deleted items move to Recently Deleted (recoverable for 30 days).")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private var subtitleText: String {
        switch photoLibraryManager.authorizationStatus {
        case .denied:
            return "Enable photo access so SwipeClean can sort your screenshots, large videos, and camera roll."
        case .restricted:
            return "SwipeClean needs permission to read your Photo Library on this device."
        default:
            return "Fast, private sorting for screenshots, heavy videos, and forgotten camera roll clutter."
        }
    }
}
