import SwiftUI

struct PlaylistPickerSheet: View {
    let item: VideoItem
    @Environment(\.libraryStore) private var store
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [LibraryPlaylist] = []
    @State private var selectedIds: Set<String> = []
    @State private var showCreate = false
    @State private var newName = ""

    var body: some View {
        Group {
            if showCreate {
                createPlaylistContent
            } else {
                playlistPickerContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(YTLiteColor.surfaceElevated)
        .onAppear { reloadPlaylists() }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(YTLiteColor.surfaceElevated)
        .interactiveDismissDisabled(showCreate)
    }

    private var playlistPickerContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitleBar(
                title: L("library.save_to"),
                trailingTitle: L("library.new_playlist"),
                trailingAction: {
                    newName = ""
                    showCreate = true
                }
            )
            Divider().overlay(YTLiteColor.surfaceVariant)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(playlists, id: \.playlistId) { playlist in
                        YTLiteSheetActionRow(
                            systemImage: playlistRowIcon(for: playlist),
                            title: displayName(playlist),
                            isSelected: selectedIds.contains(playlist.playlistId)
                        ) {
                            toggle(playlist.playlistId)
                        }
                    }
                }
                .padding(.bottom, 12)
            }

            YTLiteSheetCancelSaveBar(
                saveEnabled: !selectedIds.isEmpty,
                onCancel: { dismiss() },
                onSave: saveSelected
            )
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }

    /// Same sheet content swap — nested sheets + TextField dismiss the stack on device.
    private var createPlaylistContent: some View {
        VStack(spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("library.new_playlist"))

            Text(L("common.name"))
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.bottom, 6)

            YTLiteSheetField(placeholder: L("common.name"), text: $newName)

            Spacer(minLength: 20)

            VStack(spacing: 10) {
                YTLiteSheetPrimaryButton(
                    title: L("common.create"),
                    enabled: !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    createAndSelectPlaylist()
                }
                YTLiteSheetSecondaryButton(title: L("common.cancel")) {
                    newName = ""
                    showCreate = false
                }
            }
            .padding(.bottom, 28)
        }
    }

    private func toggle(_ playlistId: String) {
        if selectedIds.contains(playlistId) {
            selectedIds.remove(playlistId)
        } else {
            selectedIds.insert(playlistId)
        }
    }

    private func createAndSelectPlaylist() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let store else { return }
        let playlist = store.createPlaylist(name: name)
        trackActions.notifyListsChanged()
        newName = ""
        showCreate = false
        reloadPlaylists()
        selectedIds.insert(playlist.playlistId)
    }

    private func saveSelected() {
        guard let store, !selectedIds.isEmpty else { return }
        let chosen = playlists.filter { selectedIds.contains($0.playlistId) }
        guard !chosen.isEmpty else { return }
        for playlist in chosen {
            store.add(item: item, to: playlist)
        }
        trackActions.notifyListsChanged()
        trackActions.completePlaylistSave(toast: saveToast(for: chosen))
        dismiss()
    }

    private func saveToast(for playlists: [LibraryPlaylist]) -> String {
        if playlists.count == 1, let playlist = playlists.first {
            return Lf("toast.saved_to", displayName(playlist))
        }
        return Lf("toast.saved_to_n_playlists", playlists.count)
    }

    private func reloadPlaylists() {
        playlists = store?.playlistsInLibraryOrder() ?? []
    }

    private func displayName(_ playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        default: return playlist.name
        }
    }

    private func playlistRowIcon(for playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return "hand.thumbsup"
        case SystemPlaylistType.watchLater: return "clock"
        default: return "music.note.list"
        }
    }
}
