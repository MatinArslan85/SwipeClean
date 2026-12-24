import SwiftUI

/// Clean one-handed control dock below the swipe card stack — adaptive for Light and Dark Mode.
struct DeckActionBar: View {
    let canUndo: Bool
    let isDisabled: Bool
    let isProtected: Bool
    let onDelete: () -> Void
    let onUndo: () -> Void
    let onToggleProtect: () -> Void
    let onSaveToList: () -> Void
    let onKeep: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            // Quick Delete
            Button(action: onDelete) {
                Image(systemName: "trash.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isDisabled || isProtected ? Theme.textTertiary : Theme.deleteRed)
                    .frame(width: 58, height: 58)
                    .background(Theme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(
                                isDisabled || isProtected ? Theme.hairline : Theme.deleteRed.opacity(0.32),
                                lineWidth: 1
                            )
                    }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
            .disabled(isDisabled)
            .accessibilityLabel("Move to Trash Queue")

            // Undo / Rewind
            Button(action: onUndo) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(canUndo ? Theme.textPrimary : Theme.textTertiary)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(Theme.hairline, lineWidth: 0.75)
                    }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
            .disabled(!canUndo)
            .opacity(canUndo ? 1.0 : 0.50)
            .accessibilityLabel("Undo last swipe")

            // Sensitive / Protect Toggle
            Button(action: onToggleProtect) {
                Image(systemName: isProtected ? "lock.shield.fill" : "lock.shield")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isDisabled ? Theme.textTertiary : (isProtected ? Color.white : Theme.accent))
                    .frame(width: 44, height: 44)
                    .background(isProtected ? Theme.accent : Theme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(
                                isDisabled ? Theme.hairline : Theme.accent.opacity(0.32),
                                lineWidth: 0.75
                            )
                    }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
            .disabled(isDisabled)
            .accessibilityLabel(isProtected ? "Remove Protection" : "Protect Sensitive Photo")

            // Save to List
            Button(action: onSaveToList) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isDisabled ? Theme.textTertiary : Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(
                                isDisabled ? Theme.hairline : Theme.accent.opacity(0.28),
                                lineWidth: 0.75
                            )
                    }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
            .disabled(isDisabled)
            .accessibilityLabel("Save to List")

            // Quick Keep
            Button(action: onKeep) {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(isDisabled ? Theme.textTertiary : Theme.keepGreen)
                    .frame(width: 58, height: 58)
                    .background(Theme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(
                                isDisabled ? Theme.hairline : Theme.keepGreen.opacity(0.32),
                                lineWidth: 1
                            )
                    }
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
            .disabled(isDisabled)
            .accessibilityLabel("Keep photo")
        }
        .padding(.vertical, 4)
    }
}
