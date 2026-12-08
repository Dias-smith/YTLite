import SwiftUI
import PhotosUI
import UIKit

/// Playlist detail — mirrors Android `PlaylistDetailScreen`.
struct PlaylistDetailView: View {
    let playlist: LibraryPlaylist
    var onChange: () -> Void

    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @EnvironmentObject private var playlistActions: PlaylistActionPresenter
    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var sort: PlaylistTrackSort
    @State private var showSortSheet = false
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var orderedTrackIds: [String] = []

    /// Cached snapshot — rebuilt only on appear / library epochs / sort / reorder.
    @State private var cachedTracks: [PlaylistDetailTrack] = []
    @State private var tracksVersion = 0
    @State private var coverURLs: [URL] = []
    @State private var totalDurationSeconds = 0
    @State private var trackCount = 0
    @State private var cachedPlaylistId = ""
    @State private var cachedName = ""
    @State private var cachedSystemType: String?
    @State private var isSelectionMode = false
    @State private var selectedIds: Set<String> = []
    @State private var showBatchPlaylistPicker = false
    @State private var showRemoveConfirm = false
    @State private var showDeleteConfirm = false

    init(playlist: LibraryPlaylist, onChange: @escaping () -> Void) {
        self.playlist = playlist
        self.onChange = onChange
        _sort = State(initialValue: PlaylistTrackSort.stored(for: playlist.playlistId))
    }

    private var canEdit: Bool { cachedSystemType == nil }
    private var canReorder: Bool { sort == .manual }

    private var isThisPlaylistActive: Bool {
        playback.sourcePlaylistId == cachedPlaylistId && !playback.queue.isEmpty
    }

    private var showPause: Bool { isThisPlaylistActive && playback.isPlaying }

    var body: some View {
        List {
            Section {
                header
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)

                sortRow
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)
            }

            Section {
                if cachedTracks.isEmpty {
                    Text(L("library.empty_playlist"))
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                        .listRowBackground(YTLiteColor.background)
                        .listRowSeparator(.hidden)
                } else {
                    // `tracksVersion` + row Equatable keep List cells stable across playback publishes.
                    ForEach(Array(cachedTracks.enumerated()), id: \.element.trackId) { index, row in
                        PlaylistDetailTrackRow(
                            row: row,
                            isSelectionMode: isSelectionMode,
                            isSelected: selectedIds.contains(row.trackId),
                            onPlay: {
                                if isSelectionMode {
                                    toggleSelection(row.trackId)
                                } else {
                                    play(at: index)
                                }
                            },
                            onMore: {
                                trackActions.present(
                                    item: row.item,
                                    playlistId: cachedPlaylistId,
                                    canRemoveFromPlaylist: true,
                                    canDeleteFromLibrary: true
                                )
                            }
                        )
                        .equatable()
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                        .listRowBackground(YTLiteColor.background)
                        .id("\(tracksVersion)-\(row.trackId)")
                    }
                    .onMove(perform: canReorder && !isSelectionMode ? moveTracks : nil)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(YTLiteColor.background)
        .ytLiteMiniPlayerScrollInset()
        .environment(\.editMode, .constant(canReorder && !isSelectionMode && !cachedTracks.isEmpty ? .active : .inactive))
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("")
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(YTLiteColor.background, for: .navigationBar)
        .onAppear { reloadTracks(resetOrder: orderedTrackIds.isEmpty) }
        .onChange(of: sort) { _, selected in
            reloadTracks(resetOrder: selected == .manual && orderedTrackIds.isEmpty)
        }
        .onChange(of: trackActions.listEpoch) { _, _ in
            reloadTracks(resetOrder: false)
            onChange()
            if store?.playlist(id: playlist.playlistId) == nil {
                dismiss()
            }
        }
        .onChange(of: playlistActions.listEpoch) { _, _ in
            reloadTracks(resetOrder: false)
            onChange()
            if store?.playlist(id: playlist.playlistId) == nil {
                dismiss()
            }
        }
        .sheet(isPresented: $showSortSheet) {
            PlaylistSortSheet(current: sort, onSelect: { selected in
                sort = selected
                selected.persist(for: playlist.playlistId)
                showSortSheet = false
            })
            .presentationDetents([.height(320)])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showBatchPlaylistPicker) {
            LibraryPlaylistPickSheet(
                playlists: batchTargetPlaylists,
                title: L("library.add_to_playlist"),
                displayName: playlistDisplayName,
                onSelect: { target in
                    addSelected(to: target)
                    showBatchPlaylistPicker = false
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showRemoveConfirm) {
            VStack(spacing: 0) {
                YTLiteSheetGrabHandle()
                YTLiteSheetTitle(title: L("action.remove_from_playlist"))
                Text(Lf("library.remove_n_from_playlist", selectedIds.count))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                Spacer(minLength: 20)
                VStack(spacing: 10) {
                    YTLiteSheetPrimaryButton(title: L("action.remove_from_playlist"), destructive: true) {
                        removeSelectedFromPlaylist()
                        showRemoveConfirm = false
                    }
                    YTLiteSheetSecondaryButton(title: L("common.cancel")) {
                        showRemoveConfirm = false
                    }
                }
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(YTLiteColor.surfaceElevated)
            .presentationDetents([.height(260)])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showDeleteConfirm) {
            VStack(spacing: 0) {
                YTLiteSheetGrabHandle()
                YTLiteSheetTitle(title: L("action.delete_from_library"))
                Text(Lf("library.remove_songs", selectedIds.count))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                Spacer(minLength: 20)
                VStack(spacing: 10) {
                    YTLiteSheetPrimaryButton(title: L("common.delete"), destructive: true) {
                        deleteSelectedFromLibrary()
                        showDeleteConfirm = false
                    }
                    YTLiteSheetSecondaryButton(title: L("common.cancel")) {
                        showDeleteConfirm = false
                    }
                }
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(YTLiteColor.surfaceElevated)
            .presentationDetents([.height(260)])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            // Clear selection first so a duplicate onChange cannot delete the cover just written.
            photoItem = nil
            Task { await applyPhotoCover(item) }
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                PlaylistDetailCoverArt(
                    coverURLs: coverURLs,
                    systemType: cachedSystemType
                )
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 220)

                if canEdit {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onSurface)
                        .frame(width: 32, height: 32)
                        .background(YTLiteColor.surfaceElevated.opacity(0.92), in: Circle())
                        .padding(10)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                guard canEdit else { return }
                showPhotoPicker = true
            }
            .accessibilityAddTraits(canEdit ? .isButton : [])
            .accessibilityLabel(canEdit ? "Change cover" : "Playlist cover")

            Text(displayTitle)
                .font(.title2.bold())
                .foregroundStyle(YTLiteColor.onSurface)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Text(statsText)
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)

            HStack(spacing: 28) {
                if canEdit {
                    circleIconButton(systemName: "pencil") {
                        presentRename()
                    }
                } else {
                    Color.clear.frame(width: 48, height: 48)
                }

                Button(action: playOrToggle) {
                    Image(systemName: showPause ? "pause.fill" : "play.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onAccent)
                        .frame(width: 72, height: 72)
                        .background(YTLiteColor.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(cachedTracks.isEmpty && !isThisPlaylistActive)

                circleIconButton(systemName: "ellipsis") {
                    presentPlaylistMore()
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.vertical, 8)
    }

    private var sortRow: some View {
        HStack(spacing: 8) {
            if isSelectionMode {
                Button {
                    exitSelectionMode()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onSurface)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                Text(Lf("common.n_selected", selectedIds.count))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(1)
                Spacer(minLength: 8)
                selectionIconButton("checklist") {
                    selectedIds = Set(cachedTracks.map(\.trackId))
                }
                selectionIconButton("checklist.unchecked", disabled: selectedIds.isEmpty) {
                    selectedIds.removeAll()
                }
                selectionIconButton("text.badge.plus", disabled: selectedIds.isEmpty) {
                    showBatchPlaylistPicker = true
                }
                .accessibilityLabel(L("library.add_to_playlist"))
                selectionIconButton("text.badge.minus", disabled: selectedIds.isEmpty) {
                    showRemoveConfirm = true
                }
                .accessibilityLabel(L("action.remove_from_playlist"))
                #if targetEnvironment(macCatalyst)
                selectionIconButton("arrow.down.circle", disabled: selectedIds.isEmpty) {
                    downloadSelected()
                }
                .accessibilityLabel(L("mac.cache.download"))
                #endif
                selectionIconButton("trash", disabled: selectedIds.isEmpty) {
                    showDeleteConfirm = true
                }
                .accessibilityLabel(L("action.delete_from_library"))
            } else {
                Button {
                    showSortSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 16, weight: .medium))
                        Text(sort.label)
                            .font(YTLiteType.body)
                    }
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
                if !cachedTracks.isEmpty {
                    selectionIconButton("checkmark.circle") {
                        enterSelectionMode()
                    }
                }
            }
        }
    }

    private func selectionIconButton(
        _ systemName: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var batchTargetPlaylists: [LibraryPlaylist] {
        (store?.allPlaylists() ?? []).filter { playlist in
            playlist.playlistId != cachedPlaylistId
                && (playlist.systemType == nil || playlist.systemType == SystemPlaylistType.favorites)
        }
    }

    private func playlistDisplayName(_ playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        default: return playlist.name
        }
    }

    private func enterSelectionMode() {
        selectedIds = []
        isSelectionMode = true
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedIds = []
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    #if targetEnvironment(macCatalyst)
    private func downloadSelected() {
        let items = cachedTracks
            .filter { selectedIds.contains($0.trackId) }
            .map(\.item)
        guard !items.isEmpty else { return }
        MacSongCacheDownloads.start(items: items, libraryStore: store, playback: playback)
    }
    #endif

    private func addSelected(to playlist: LibraryPlaylist) {
        guard let store else { return }
        let chosen = cachedTracks.filter { selectedIds.contains($0.trackId) }
        for row in chosen {
            store.add(item: row.item, to: playlist, persist: false)
        }
        store.save()
        trackActions.showToast(Lf("toast.saved_to", playlistDisplayName(playlist)))
        trackActions.notifyListsChanged()
        exitSelectionMode()
    }

    private func removeSelectedFromPlaylist() {
        guard let store, let playlist = store.playlist(id: cachedPlaylistId) else { return }
        for id in selectedIds {
            store.remove(trackId: id, from: playlist)
        }
        trackActions.showToast(L("toast.removed_from_playlist"))
        trackActions.notifyListsChanged()
        onChange()
        exitSelectionMode()
    }

    private func deleteSelectedFromLibrary() {
        let ids = Array(selectedIds)
        guard !ids.isEmpty else { return }
        store?.removeTracksFromLocalLibrary(trackIds: ids)
        playback.removeFromQueue(videoIds: Set(ids))
        trackActions.showToast(L("toast.song_deleted"))
        trackActions.notifyListsChanged()
        onChange()
        exitSelectionMode()
    }

    private func circleIconButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(YTLiteColor.onSurface)
                .frame(width: 48, height: 48)
                .background(YTLiteColor.surfaceVariant, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var displayTitle: String {
        switch cachedSystemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        default: return cachedName
        }
    }

    private var statsText: String {
        let tracksLabel = trackCount == 1 ? "1 track" : "\(trackCount) tracks"
        guard totalDurationSeconds > 0 else { return tracksLabel }
        let minutes = totalDurationSeconds / 60
        let seconds = totalDurationSeconds % 60
        return "\(tracksLabel) • \(minutes) minutes, \(seconds) seconds"
    }

    private var coverKind: PlaylistActionContext.CoverKind {
        switch cachedSystemType {
        case SystemPlaylistType.favorites: return .liked
        case SystemPlaylistType.watchLater: return .watchLater
        default: return .custom
        }
    }

    /// Rebuild track snapshot once — batch metadata, no per-row SwiftData hits.
    private func reloadTracks(resetOrder: Bool) {
        let playlistModel = store?.playlist(id: playlist.playlistId) ?? playlist
        cachedPlaylistId = playlistModel.playlistId
        cachedName = playlistModel.name
        cachedSystemType = playlistModel.systemType

        let metaById: [String: UserTrackMetadata] = {
            guard let store else { return [:] }
            return Dictionary(uniqueKeysWithValues: store.allMetadata().map { ($0.trackId, $0) })
        }()

        let liveTracks = store?.liveTracksByIdentifier() ?? [:]
        let rows: [PlaylistDetailTrack] = playlistModel.entries.compactMap { entry in
            guard let store, let track = store.storedTrack(for: entry, live: liveTracks) else { return nil }
            let raw = track.asVideoItem
            let item = store.displayItem(for: raw, metaById: metaById)
            return PlaylistDetailTrack(
                trackId: track.trackId,
                item: item,
                position: entry.position,
                addedAt: entry.createdAt
            )
        }

        trackCount = rows.count
        totalDurationSeconds = rows.reduce(0) { partial, row in
            let seconds = DurationFormat.seconds(from: row.item.durationText)
            return partial + (seconds > 0 ? seconds : 0)
        }

        if let url = PlaylistCoverStorage.resolveURL(playlistModel.coverUrlOrPath) {
            coverURLs = [url]
        } else {
            coverURLs = Array(
                rows.sorted { $0.position < $1.position }
                    .compactMap(\.item.thumbnailURL)
                    .prefix(4)
            )
        }

        if resetOrder || orderedTrackIds.isEmpty {
            orderedTrackIds = rows.sorted { $0.position < $1.position }.map(\.trackId)
        }

        let displayed = sortedTracks(from: rows)
        if displayed.map(\.trackId) != cachedTracks.map(\.trackId)
            || displayed.map(\.item.title) != cachedTracks.map(\.item.title)
            || displayed.map(\.item.channelName) != cachedTracks.map(\.item.channelName)
        {
            tracksVersion &+= 1
        }
        cachedTracks = displayed
    }

    private func sortedTracks(from rows: [PlaylistDetailTrack]) -> [PlaylistDetailTrack] {
        switch sort {
        case .manual:
            if orderedTrackIds.isEmpty {
                return rows.sorted { $0.position < $1.position }
            }
            let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.trackId, $0) })
            let ordered = orderedTrackIds.compactMap { byId[$0] }
            let missing = rows.filter { !orderedTrackIds.contains($0.trackId) }
                .sorted { $0.position < $1.position }
            return ordered + missing
        case .recentlyAdded:
            return rows.sorted { $0.addedAt > $1.addedAt }
        case .title:
            return rows.sorted {
                $0.item.title.localizedCaseInsensitiveCompare($1.item.title) == .orderedAscending
            }
        }
    }

    private func moveTracks(from source: IndexSet, to destination: Int) {
        guard canReorder else { return }
        var ids = cachedTracks.map(\.trackId)
        ids.move(fromOffsets: source, toOffset: destination)
        orderedTrackIds = ids
        let live = store?.playlist(id: playlist.playlistId) ?? playlist
        store?.reorderPlaylistTracks(live, orderedTrackIds: ids)
        // Local reorder without a full store round-trip.
        let byId = Dictionary(uniqueKeysWithValues: cachedTracks.map { ($0.trackId, $0) })
        cachedTracks = ids.compactMap { byId[$0] }
        tracksVersion &+= 1
        onChange()
    }

    private func playOrToggle() {
        if isThisPlaylistActive {
            playback.togglePlayPause()
            return
        }
        play(at: 0)
    }

    private func play(at index: Int) {
        let items = cachedTracks.map(\.item)
        guard !items.isEmpty else { return }
        playback.play(
            items: items,
            startAt: index,
            sourcePlaylistId: cachedPlaylistId
        )
    }

    private func presentRename() {
        let live = store?.playlist(id: playlist.playlistId) ?? playlist
        playlistActions.presentRename(
            .from(playlist: live, title: displayTitle, coverKind: coverKind)
        )
    }

    private func presentPlaylistMore() {
        let live = store?.playlist(id: playlist.playlistId) ?? playlist
        playlistActions.present(
            .from(playlist: live, title: displayTitle, coverKind: coverKind)
        )
    }

    private func applyPhotoCover(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data)
            else {
                await MainActor.run {
                    playlistActions.showToast(L("error.cover_update"))
                }
                return
            }
            await MainActor.run {
                let live = store?.playlist(id: playlist.playlistId) ?? playlist
                store?.setPlaylistCoverImage(live, image: image)
                reloadTracks(resetOrder: false)
                onChange()
                playlistActions.showToast(L("toast.cover_updated"))
            }
        } catch {
            await MainActor.run {
                playlistActions.showToast(L("error.cover_update"))
            }
        }
    }
}

// MARK: - Track row (Equatable — skips body on playback publish storms)

private struct PlaylistDetailTrackRow: View, Equatable {
    let row: PlaylistDetailTrack
    var isSelectionMode: Bool = false
    var isSelected: Bool = false
    let onPlay: () -> Void
    let onMore: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row.trackId == rhs.row.trackId
            && lhs.row.item.title == rhs.row.item.title
            && lhs.row.item.channelName == rhs.row.item.channelName
            && lhs.row.item.durationText == rhs.row.item.durationText
            && lhs.row.item.thumbnailURL == rhs.row.item.thumbnailURL
            && lhs.isSelectionMode == rhs.isSelectionMode
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        HStack(spacing: 12) {
            if isSelectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? YTLiteColor.accent : YTLiteColor.onSurfaceVariant)
            }
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    VideoThumbnail(
                        url: row.item.thumbnailURL,
                        durationText: nil,
                        width: 48,
                        height: 48,
                        cornerRadius: 4,
                        badgePadding: 0
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.item.title)
                            .font(YTLiteType.rowTitleMedium)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .lineLimit(1)
                        SongSubtitleLine(
                            videoId: row.trackId,
                            text: subtitle,
                            font: YTLiteType.meta,
                            color: YTLiteColor.onSurfaceVariant
                        )
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            #if targetEnvironment(macCatalyst)
            if isSelectionMode {
                MacSongCacheButton(
                    videoId: row.trackId,
                    thumbnailURL: row.item.thumbnailURL,
                    isLive: row.item.isLive
                )
            } else {
                trackMenu
            }
            #else
            if !isSelectionMode {
                trackMenu
            }
            #endif
        }
        .padding(.vertical, 2)
    }

    private var trackMenu: some View {
        MacSongCacheSlot(
            videoId: row.trackId,
            thumbnailURL: row.item.thumbnailURL,
            isLive: row.item.isLive
        ) {
            Button(action: onMore) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }

    private var subtitle: String {
        let artist = row.item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = row.item.durationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty, !duration.isEmpty { return "\(artist) • \(duration)" }
        if !artist.isEmpty { return artist }
        return duration
    }
}

// MARK: - Models

private struct PlaylistDetailTrack: Identifiable, Hashable {
    var id: String { trackId }
    let trackId: String
    let item: VideoItem
    let position: Int
    let addedAt: Date
}

private enum PlaylistTrackSort: String, CaseIterable, Identifiable {
    case manual
    case recentlyAdded
    case title

    var id: String { rawValue }

    var label: String {
        switch self {
        case .manual: return L("library.sort.custom")
        case .recentlyAdded: return L("library.sort.recently_saved")
        case .title: return L("library.sort.title_asc")
        }
    }

    private static func storageKey(_ playlistId: String) -> String {
        "library.playlistTrackSort.\(playlistId)"
    }

    /// Newest added first until this playlist has its own saved rule.
    static func stored(for playlistId: String) -> PlaylistTrackSort {
        guard let raw = UserDefaults.standard.string(forKey: storageKey(playlistId)),
              let sort = PlaylistTrackSort(rawValue: raw)
        else { return .recentlyAdded }
        return sort
    }

    func persist(for playlistId: String) {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey(playlistId))
    }
}

// MARK: - Cover

private struct PlaylistDetailCoverArt: View {
    let coverURLs: [URL]
    let systemType: String?

    var body: some View {
        Group {
            switch systemType {
            case SystemPlaylistType.favorites:
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(red: 0.31, green: 0.76, blue: 0.97),
                            Color(red: 0.91, green: 0.12, blue: 0.39),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "hand.thumbsup.fill")
                        .font(.system(size: 48, weight: .semibold))
                        .foregroundStyle(.white)
                }
            case SystemPlaylistType.watchLater:
                ZStack {
                    YTLiteColor.accent
                    Image(systemName: "clock.fill")
                        .font(.system(size: 48, weight: .semibold))
                        .foregroundStyle(.white)
                }
            default:
                if coverURLs.count >= 4 {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            collageCell(coverURLs[0])
                            collageCell(coverURLs[1])
                        }
                        HStack(spacing: 0) {
                            collageCell(coverURLs[2])
                            collageCell(coverURLs[3])
                        }
                    }
                } else if let url = coverURLs.first {
                    RemoteImage(url: url)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    ZStack {
                        YTLiteColor.surfaceVariant
                        Image(systemName: "music.note.list")
                            .font(.system(size: 40, weight: .medium))
                            .foregroundStyle(YTLiteColor.onSurface)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func collageCell(_ url: URL) -> some View {
        RemoteImage(url: url)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }
}

// MARK: - Sort sheet

private struct PlaylistSortSheet: View {
    let current: PlaylistTrackSort
    var onSelect: (PlaylistTrackSort) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("library.sort_by"))
            Divider().overlay(YTLiteColor.surfaceVariant)

            ForEach(PlaylistTrackSort.allCases) { option in
                YTLiteSheetActionRow(
                    systemImage: "arrow.up.arrow.down",
                    title: option.label,
                    isSelected: option == current
                ) {
                    onSelect(option)
                }
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(YTLiteColor.surfaceElevated)
    }
}
