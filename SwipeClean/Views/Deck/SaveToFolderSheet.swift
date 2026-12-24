import SwiftUI

/// Sheet triggered by swiping down on a photo card in the Swipe Deck:
/// immediately lets the user create a new folder (Saved List or native Photos Album)
/// by entering its name, or pick an existing folder in one tap.
struct SaveToFolderSheet: View {
    @Environment(\.dismiss) private var dismiss

    enum FolderDestination: String, CaseIterable, Identifiable {
        case savedList = "App List"
        case photosAlbum = "Photos Album"

        var id: String { rawValue }
    }

    let savedLists: [CustomPhotoList]
    let albums: [PhotoLibraryManager.UserPhotoAlbum]
    let onCreateSavedList: (String, String) -> Void
    let onCreatePhotosAlbum: (String) -> Void
    let onSelectSavedList: (CustomPhotoList) -> Void
    let onSelectPhotosAlbum: (PhotoLibraryManager.UserPhotoAlbum) -> Void

    @State private var folderName = ""
    @State private var destination: FolderDestination = .savedList
    @State private var selectedIcon = "folder.fill"
    @FocusState private var isNameFocused: Bool

    private let iconOptions = [
        "folder.fill", "star.fill", "heart.fill", "receipt",
        "airplane", "briefcase.fill", "house.fill", "bookmark.fill"
    ]

    private var trimmedName: String {
        folderName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            List {
                // Primary instant New Folder creation right at the top
                Section {
                    TextField("Enter new folder name…", text: $folderName)
                        .focused($isNameFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            createAndSave()
                        }

                    Picker("Save As", selection: $destination) {
                        ForEach(FolderDestination.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)

                    if destination == .savedList {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(iconOptions, id: \.self) { icon in
                                    let isSelected = selectedIcon == icon
                                    Button {
                                        selectedIcon = icon
                                    } label: {
                                        Image(systemName: icon)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(isSelected ? .white : Theme.textPrimary)
                                            .frame(width: 34, height: 34)
                                            .background(
                                                isSelected ? Theme.accent : Theme.elevatedSurface,
                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    Button {
                        createAndSave()
                    } label: {
                        HStack {
                            Spacer()
                            Label("Create & Save Photo", systemImage: "folder.badge.plus")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .disabled(trimmedName.isEmpty)
                    .foregroundStyle(trimmedName.isEmpty ? Theme.textTertiary : Theme.accent)
                } header: {
                    Text("New Folder")
                } footer: {
                    Text(destination == .savedList
                         ? "Creates an in-app Saved List and files this photo inside."
                         : "Creates a native Photos album on your device and adds this photo.")
                }

                if !savedLists.isEmpty {
                    Section("Existing Saved Lists") {
                        ForEach(savedLists) { list in
                            Button {
                                onSelectSavedList(list)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: list.iconName)
                                        .foregroundStyle(Theme.accent)
                                        .frame(width: 24)
                                    Text(list.name)
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    Text("\(list.assetIDs.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                    }
                }

                if !albums.isEmpty {
                    Section("Photos Albums") {
                        ForEach(albums.prefix(20)) { album in
                            Button {
                                onSelectPhotosAlbum(album)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "rectangle.stack")
                                        .foregroundStyle(Theme.textSecondary)
                                        .frame(width: 24)
                                    Text(album.title)
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    Text("\(album.assetCount)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Save to Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                isNameFocused = true
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func createAndSave() {
        guard !trimmedName.isEmpty else { return }
        switch destination {
        case .savedList:
            onCreateSavedList(trimmedName, selectedIcon)
        case .photosAlbum:
            onCreatePhotosAlbum(trimmedName)
        }
        dismiss()
    }
}
