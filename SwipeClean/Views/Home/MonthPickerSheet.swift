import SwiftUI

/// Native adaptive sheet listing the user's photo library grouped cleanly by Month and Year.
struct MonthPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SmartListsStore.self) private var smartListsStore

    let totalCount: Int
    let estimatedBytes: Int64
    let monthGroups: [MonthGroup]
    let onSelect: (MonthGroup?) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        dismiss()
                        onSelect(nil)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("All Photos")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)

                                Text(ByteFormatter.string(from: estimatedBytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Theme.textSecondary)
                            }

                            Spacer()

                            Text("\(totalCount)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !monthGroups.isEmpty {
                    Section("By Month") {
                        ForEach(monthGroups) { group in
                            let progress = smartListsStore.monthCompletionProgress(
                                monthID: group.id,
                                totalCount: group.assetCount
                            )

                            Button {
                                dismiss()
                                onSelect(group)
                            } label: {
                                HStack(spacing: 12) {
                                    Text(group.title)
                                        .font(.body)
                                        .foregroundStyle(Theme.textPrimary)

                                    Spacer()

                                    if progress >= 0.999 {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(Theme.keepGreen)
                                    } else if progress > 0 {
                                        Text("\(Int((progress * 100).rounded()))%")
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(Theme.accent)
                                    }

                                    Text("\(group.assetCount)")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(Theme.textSecondary)

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("All Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
