import SwiftUI
import PhotosUI
import UIKit

/// Playlist detail — mirrors Android `PlaylistDetailScreen`.
struct PlaylistDetailView: View {
    let playlist: LibraryPlaylist
    var onChange: () -> Void

    @Environment(\.playbackCatalog) private var playbackCatalog
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @EnvironmentObject private var playlistActions: PlaylistActionPresenter
    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var sort: PlaylistTrackSort
    @State private var showSortSheet = false
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var orderedTrackIds: [String] = []

    /// Saved snapshot — rebuilt only on appear / library epochs / sort / reorder.
    @State private var savedTracks: [PlaylistDetailTrack] = []
    @State private var tracksVersion = 0
    @State private var coverURLs: [URL] = []
    @State private var totalDurationSeconds = 0
    @State private var trackCount = 0
    @State private var savedPlaylistId = ""
    @State private var savedName = ""
    @State private var savedSystemType: String?
    @State private var isSelectionMode = false
    @State private var selectedIds: Set<String> = []
    @State private var showBatchPlaylistPicker = false
    @State private var showRemoveConfirm = false
    @State private var showDeleteConfirm = false
    /// Long-press arms drag handles. They stay off while the list is just scrolling.
    @State private var isReorderArmed = false
    @State private var reorderEditMode: EditMode = .inactive
    @State private var scrollBridge = PlaylistDetailScrollBridge()
    /// Extra space under a short song list so the header can still finish collapsing.
    @State private var collapseFillHeight: CGFloat = 0
    @State private var showsPause = false
    @State private var playlistPlaybackActive = false
    /// Current song id only. The list does not observe playback progress.
    @State private var playingVideoId: String?

    init(playlist: LibraryPlaylist, onChange: @escaping () -> Void) {
        self.playlist = playlist
        self.onChange = onChange
        _sort = State(initialValue: PlaylistTrackSort.stored(for: playlist.playlistId))
    }

    private var canEdit: Bool { savedSystemType == nil }
    /// Handles appear after a long press, and go away when the drag ends or the user taps done.
    private var canReorder: Bool { isReorderArmed && !isSelectionMode && savedTracks.count > 1 }

    var body: some View {
        GeometryReader { geo in
            let expanded = expandedHeaderHeight(width: geo.size.width)
            let distance = max(1, expanded - PlaylistCollapsingHeader.compactHeight)
            ZStack(alignment: .top) {
                trackList(spacerHeight: expanded, collapseDistance: distance)
                PlaylistDetailStickyChrome(
                    bridge: scrollBridge,
                    expanded: expanded,
                    width: geo.size.width,
                    coverURLs: coverURLs,
                    systemType: savedSystemType,
                    title: displayTitle,
                    stats: statsText,
                    canEdit: canEdit,
                    showPause: showsPause,
                    playDisabled: savedTracks.isEmpty && !playlistPlaybackActive,
                    onCover: { showPhotoPicker = true },
                    onRename: presentRename,
                    onPlay: playOrToggle,
                    onMore: presentPlaylistMore,
                    sort: sortRow
                )
            }
            .coordinateSpace(name: "playlistDetail")
        }
        .background(YTLiteColor.background)
        .background {
            PlaylistPauseWatcher(playlistId: savedPlaylistId) { active, pause, videoId in
                if playlistPlaybackActive != active { playlistPlaybackActive = active }
                if showsPause != pause { showsPause = pause }
                if playingVideoId != videoId { playingVideoId = videoId }
            }
        }
    }

    private func expandedHeaderHeight(width: CGFloat) -> CGFloat {
        let cover = min(220, max(0, width - 32))
        // Top pad, cover, gaps, one title line, stats, button-row inset, play button, bottom pad.
        return 8 + cover + 12 + 28 + 12 + 16 + 12 + 8 + 72 + 8
    }

    private func trackList(spacerHeight: CGFloat, collapseDistance: CGFloat) -> some View {
        List {
            Section {
                Color.clear
                    .frame(height: spacerHeight)
                    .overlay {
                        GeometryReader { proxy in
                            let cover = min(220, max(0, proxy.size.width - YTLiteLayout.screenPadding * 2))
                            Color.clear
                                .frame(width: cover, height: cover)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard canEdit else { return }
                                    showPhotoPicker = true
                                }
                                .position(x: proxy.size.width / 2, y: 8 + cover / 2)
                                .allowsHitTesting(canEdit)
                        }
                    }
                    .accessibilityHidden(true)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)

                sortRow
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)
            }

            if savedTracks.isEmpty {
                Section {
                    Text(L("library.empty_playlist"))
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                        .listRowBackground(YTLiteColor.background)
                        .listRowSeparator(.hidden)
                }
            } else {
                Section {
                    // `tracksVersion` + row Equatable keep List cells stable across playback publishes.
                    ForEach(savedTracks) { row in
                        PlaylistDetailTrackRow(
                            row: row,
                            isSelectionMode: isSelectionMode,
                            isReordering: isReorderArmed,
                            isSelected: selectedIds.contains(row.trackId),
                            isCurrent: playingVideoId == row.trackId,
                            onPlay: {
                                if isSelectionMode {
                                    toggleSelection(row.trackId)
                                } else if let index = savedTracks.firstIndex(where: { $0.trackId == row.trackId }) {
                                    play(at: index)
                                    playerPresentation.present()
                                }
                            },
                            onMore: {
                                trackActions.present(
                                    item: row.item,
                                    playlistId: savedPlaylistId,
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
                    .onMove(perform: canReorder ? moveTracks : nil)
                }
            }

            if collapseFillHeight > 0.5 {
                Color.clear
                    .frame(height: collapseFillHeight)
                    .accessibilityHidden(true)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .listSectionSpacing(0)
        .background(YTLiteColor.background)
        .background(
            PlaylistDetailScrollOffsetReader(
                bridge: scrollBridge,
                collapseDistance: collapseDistance,
                onFillHeight: { height in
                    if abs(collapseFillHeight - height) > 0.5 {
                        collapseFillHeight = height
                    }
                }
            ) { offset in
                scrollBridge.setHeaderOffset(offset)
            }
        )
        .ytLiteMiniPlayerScrollInset()
        .environment(\.editMode, $reorderEditMode)
        .onChange(of: canReorder) { _, enabled in
            reorderEditMode = enabled ? .active : .inactive
        }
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
                },
                onPlayNext: {
                    playSelectedNext()
                    showBatchPlaylistPicker = false
                },
                onAddToQueue: {
                    addSelectedToQueue()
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
                    selectedIds = Set(savedTracks.map(\.trackId))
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
                .accessibilityLabel(L("mac.save.download"))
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
                if isReorderArmed {
                    Button {
                        isReorderArmed = false
                    } label: {
                        Text(L("common.done"))
                            .font(YTLiteType.body)
                            .foregroundStyle(YTLiteColor.accent)
                    }
                    .buttonStyle(.plain)
                } else if savedTracks.count > 1 {
                    selectionIconButton("line.3.horizontal") {
                        isReorderArmed = true
                    }
                    .accessibilityLabel(L("library.reorder_songs"))
                }
                if !savedTracks.isEmpty {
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
            playlist.playlistId != savedPlaylistId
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
        isReorderArmed = false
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
        let items = savedTracks
            .filter { selectedIds.contains($0.trackId) }
            .map(\.item)
        guard !items.isEmpty else { return }
        playbackCatalog.downloadToMac(items: items, libraryStore: store)
    }
    #endif

    private func playSelectedNext() {
        let items = savedTracks.filter { selectedIds.contains($0.trackId) }.map(\.item)
        guard !items.isEmpty else { return }
        playbackCatalog.insertNext(items)
        trackActions.showToastAfterSheet(L("toast.playing_next"))
        exitSelectionMode()
    }

    private func addSelectedToQueue() {
        let items = savedTracks.filter { selectedIds.contains($0.trackId) }.map(\.item)
        guard !items.isEmpty else { return }
        playbackCatalog.appendToQueue(items)
        trackActions.showToastAfterSheet(L("toast.added_to_queue"))
        exitSelectionMode()
    }

    private func addSelected(to playlist: LibraryPlaylist) {
        guard let store else { return }
        let chosen = savedTracks.filter { selectedIds.contains($0.trackId) }
        for row in chosen {
            store.add(item: row.item, to: playlist, persist: false)
        }
        store.save()
        trackActions.showToastAfterSheet(Lf("toast.saved_to", playlistDisplayName(playlist)))
        trackActions.notifyListsChanged()
        exitSelectionMode()
    }

    private func removeSelectedFromPlaylist() {
        guard let store, let playlist = store.playlist(id: savedPlaylistId) else { return }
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
        playbackCatalog.removeFromQueue(videoIds: Set(ids))
        trackActions.showToast(L("toast.song_deleted"))
        trackActions.notifyListsChanged()
        onChange()
        exitSelectionMode()
    }

    private var displayTitle: String {
        switch savedSystemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        default: return savedName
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
        switch savedSystemType {
        case SystemPlaylistType.favorites: return .liked
        case SystemPlaylistType.watchLater: return .watchLater
        default: return .custom
        }
    }

    /// Rebuild track snapshot once — batch metadata, no per-row SwiftData hits.
    private func reloadTracks(resetOrder: Bool) {
        let playlistModel = store?.playlist(id: playlist.playlistId) ?? playlist
        savedPlaylistId = playlistModel.playlistId
        savedName = playlistModel.name
        savedSystemType = playlistModel.systemType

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
        if displayed.map(\.trackId) != savedTracks.map(\.trackId)
            || displayed.map(\.item.title) != savedTracks.map(\.item.title)
            || displayed.map(\.item.channelName) != savedTracks.map(\.item.channelName)
            || displayed.map(\.item.thumbnailURL) != savedTracks.map(\.item.thumbnailURL)
        {
            tracksVersion &+= 1
        }
        savedTracks = displayed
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
        var ids = savedTracks.map(\.trackId)
        ids.move(fromOffsets: source, toOffset: destination)
        orderedTrackIds = ids
        // A drag is an explicit order, so later sorts don't put the songs back.
        if sort != .manual {
            sort = .manual
            sort.persist(for: playlist.playlistId)
        }
        let live = store?.playlist(id: playlist.playlistId) ?? playlist
        store?.reorderPlaylistTracks(live, orderedTrackIds: ids)
        let byId = Dictionary(uniqueKeysWithValues: savedTracks.map { ($0.trackId, $0) })
        savedTracks = ids.compactMap { byId[$0] }
        onChange()
    }

    private func playOrToggle() {
        if playlistPlaybackActive {
            playbackCatalog.togglePlayPause()
            return
        }
        play(at: 0)
    }

    private func play(at index: Int) {
        let items = savedTracks.map(\.item)
        guard !items.isEmpty else { return }
        playbackCatalog.play(
            items: items,
            startAt: index,
            sourcePlaylistId: savedPlaylistId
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
    var isReordering: Bool = false
    var isSelected: Bool = false
    var isCurrent: Bool = false
    let onPlay: () -> Void
    let onMore: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row.trackId == rhs.row.trackId
            && lhs.row.item.title == rhs.row.item.title
            && lhs.row.item.channelName == rhs.row.item.channelName
            && lhs.row.item.durationText == rhs.row.item.durationText
            && lhs.row.item.thumbnailURL == rhs.row.item.thumbnailURL
            && lhs.isSelectionMode == rhs.isSelectionMode
            && lhs.isReordering == rhs.isReordering
            && lhs.isSelected == rhs.isSelected
            && lhs.isCurrent == rhs.isCurrent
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
                        url: PlaybackSavedCover.resolvedThumbnail(
                            videoId: row.trackId,
                            remote: row.item.thumbnailURL
                        ),
                        durationText: nil,
                        width: 48,
                        height: 48,
                        cornerRadius: 4,
                        badgePadding: 0
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.item.title)
                            .font(YTLiteType.rowTitleMedium)
                            .foregroundStyle(isCurrent ? YTLiteColor.accent : YTLiteColor.onSurface)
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
            .playableSongAccessibility(
                title: row.item.title,
                artist: row.item.channelName,
                duration: row.item.durationText,
                isLive: row.item.isLive
            )

            if !isReordering {
                #if targetEnvironment(macCatalyst)
                if isSelectionMode {
                    MacSongSaveButton(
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
        }
        .padding(.vertical, 2)
    }

    private var trackMenu: some View {
        MacSongSaveSlot(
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
            .accessibilityLabel(L("common.more"))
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
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            // Expanded covers stay near 48pt. The collapsed 44pt cover needs a smaller glyph.
            let icon = min(48, max(16, side * 0.36))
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
                            .font(.system(size: icon, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                case SystemPlaylistType.watchLater:
                    ZStack {
                        YTLiteColor.accent
                        Image(systemName: "clock.fill")
                            .font(.system(size: icon, weight: .semibold))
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
                                .font(.system(size: min(40, max(14, side * 0.32)), weight: .medium))
                                .foregroundStyle(YTLiteColor.onSurface)
                        }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func collageCell(_ url: URL) -> some View {
        RemoteImage(url: url)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }
}

// MARK: - Collapsing header

/// Pinned hero that shrinks from the cover stack into a single row as the list scrolls.
private struct PlaylistCollapsingHeader: View {
    static let compactHeight: CGFloat = 64

    enum Face {
        case expanded
        case compact
    }

    let face: Face
    let coverURLs: [URL]
    let systemType: String?
    let title: String
    let stats: String
    let canEdit: Bool
    let showPause: Bool
    let playDisabled: Bool
    let onCover: () -> Void
    let onRename: () -> Void
    let onPlay: () -> Void
    let onMore: () -> Void

    var body: some View {
        GeometryReader { geo in
            let coverSide = min(220, max(0, geo.size.width - YTLiteLayout.screenPadding * 2))
            Group {
                if face == .expanded {
                    expandedHero(coverSide: coverSide)
                } else {
                    compactHero
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .background(YTLiteColor.background)
        }
    }

    /// Full hero. Cover stays square.
    private func expandedHero(coverSide: CGFloat) -> some View {
        VStack(spacing: 12) {
            squareCover(side: coverSide, showsCamera: true)
            Text(title)
                .font(.title2.bold())
                .foregroundStyle(YTLiteColor.onSurface)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(stats)
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .lineLimit(1)
            HStack(spacing: 28) {
                if canEdit {
                    roundButton(systemName: "pencil", side: 48, icon: 18, label: L("library.edit_playlist"), action: onRename)
                } else {
                    Color.clear.frame(width: 48, height: 48)
                }
                playButton(side: 72, icon: 28)
                roundButton(systemName: "ellipsis", side: 48, icon: 18, label: L("common.more"), action: onMore)
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.vertical, 8)
    }

    /// One row under the navigation bar. Cover stays a square beside the title.
    private var compactHero: some View {
        HStack(spacing: 10) {
            squareCover(side: 44, showsCamera: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(1)
                Text(stats)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if canEdit {
                    roundButton(systemName: "pencil", side: 32, icon: 15, label: L("library.edit_playlist"), action: onRename)
                }
                playButton(side: 36, icon: 16)
                roundButton(systemName: "ellipsis", side: 32, icon: 15, label: L("common.more"), action: onMore)
            }
        }
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .frame(height: Self.compactHeight)
    }

    private func squareCover(side: CGFloat, showsCamera: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            PlaylistDetailCoverArt(coverURLs: coverURLs, systemType: systemType)
                .aspectRatio(1, contentMode: .fill)
                .frame(width: side, height: side)
                .clipped()
            if showsCamera && canEdit {
                Image(systemName: "camera.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(YTLiteColor.onSurface)
                    .frame(width: 32, height: 32)
                    .background(YTLiteColor.surfaceElevated.opacity(0.92), in: Circle())
                    .padding(8)
            }
        }
        .frame(width: side, height: side)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            guard canEdit else { return }
            onCover()
        }
        .accessibilityAddTraits(canEdit ? .isButton : [])
        .accessibilityLabel(canEdit ? L("a11y.change_cover") : L("a11y.playlist_cover"))
    }

    private func playButton(side: CGFloat, icon: CGFloat) -> some View {
        Button(action: onPlay) {
            Image(systemName: showPause ? "pause.fill" : "play.fill")
                .font(.system(size: icon, weight: .semibold))
                .foregroundStyle(YTLiteColor.onAccent)
                .frame(width: side, height: side)
                .background(YTLiteColor.accent, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(playDisabled)
        .accessibilityLabel(showPause ? L("common.pause") : L("common.play"))
    }

    private func roundButton(
        systemName: String,
        side: CGFloat,
        icon: CGFloat,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: icon, weight: .medium))
                .foregroundStyle(YTLiteColor.onSurface)
                .frame(width: side, height: side)
                .background(YTLiteColor.surfaceVariant, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct PlaylistDetailStickyChrome<Sort: View>: UIViewRepresentable {
    let bridge: PlaylistDetailScrollBridge
    let expanded: CGFloat
    let width: CGFloat
    let coverURLs: [URL]
    let systemType: String?
    let title: String
    let stats: String
    let canEdit: Bool
    let showPause: Bool
    let playDisabled: Bool
    let onCover: () -> Void
    let onRename: () -> Void
    let onPlay: () -> Void
    let onMore: () -> Void
    let sort: Sort

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PlaylistStickyChromeView {
        let view = PlaylistStickyChromeView()
        configure(view, context: context)
        return view
    }

    func updateUIView(_ view: PlaylistStickyChromeView, context: Context) {
        configure(view, context: context)
    }

    static func dismantleUIView(_ uiView: PlaylistStickyChromeView, coordinator: Coordinator) {
        coordinator.bridge?.onHeaderOffset = nil
        uiView.detachHosts()
        _ = uiView
    }

    private func configure(_ view: PlaylistStickyChromeView, context: Context) {
        _ = width
        view.expandedHeight = expanded
        view.expandedHost.rootView = AnyView(header(face: .expanded))
        view.compactHost.rootView = AnyView(header(face: .compact))
        view.sortHost.rootView = AnyView(
            sort
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YTLiteColor.background)
        )
        view.needsSortMeasure = true
        context.coordinator.attach(bridge: bridge, view: view)
        view.apply(offset: bridge.headerOffset)
    }

    private func header(face: PlaylistCollapsingHeader.Face) -> some View {
        PlaylistCollapsingHeader(
            face: face,
            coverURLs: coverURLs,
            systemType: systemType,
            title: title,
            stats: stats,
            canEdit: canEdit,
            showPause: showPause,
            playDisabled: playDisabled,
            onCover: onCover,
            onRename: onRename,
            onPlay: onPlay,
            onMore: onMore
        )
    }

    final class Coordinator {
        weak var bridge: PlaylistDetailScrollBridge?

        func attach(bridge: PlaylistDetailScrollBridge, view: PlaylistStickyChromeView) {
            self.bridge = bridge
            bridge.onHeaderOffset = { [weak view] offset in
                view?.apply(offset: offset)
            }
        }
    }
}

/// Hosts the expanded and compact heroes once. Scroll only moves frames and opacity.
private final class PlaylistStickyChromeView: UIView {
    let clip = UIView()
    let expandedHost = UIHostingController(rootView: AnyView(EmptyView()))
    let compactHost = UIHostingController(rootView: AnyView(EmptyView()))
    let sortHost = UIHostingController(rootView: AnyView(EmptyView()))
    var expandedHeight: CGFloat = 0
    var headerOffset: CGFloat = 0
    var sortHeight: CGFloat = 44
    var needsSortMeasure = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clip.clipsToBounds = true
        clip.backgroundColor = .clear
        addSubview(clip)
        for host in [expandedHost, compactHost] {
            host.view.backgroundColor = .clear
            host.safeAreaRegions = []
            clip.addSubview(host.view)
        }
        sortHost.view.backgroundColor = .clear
        sortHost.safeAreaRegions = []
        addSubview(sortHost.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(offset: CGFloat) {
        headerOffset = offset
        positionSubviews()
    }

    func detachHosts() {
        for host in [expandedHost, compactHost, sortHost] {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let parent = nearestViewController else { return }
        for host in [expandedHost, compactHost, sortHost] where host.parent == nil {
            parent.addChild(host)
            host.didMove(toParent: parent)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if needsSortMeasure, bounds.width > 0 {
            let size = sortHost.sizeThatFits(in: CGSize(
                width: bounds.width,
                height: UIView.layoutFittingCompressedSize.height
            ))
            sortHeight = max(36, size.height)
            needsSortMeasure = false
        }
        positionSubviews()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        clip.frame.contains(point) || sortHost.view.frame.contains(point)
    }

    private func positionSubviews() {
        let width = bounds.width
        guard width > 0, expandedHeight > 0 else { return }
        let distance = max(1, expandedHeight - PlaylistCollapsingHeader.compactHeight)
        let scrolled = min(max(0, headerOffset), distance)
        let progress = scrolled / distance
        let visible = expandedHeight - scrolled
        clip.frame = CGRect(x: 0, y: 0, width: width, height: visible)
        let full = CGRect(x: 0, y: 0, width: width, height: expandedHeight)
        expandedHost.view.frame = full
        compactHost.view.frame = full
        expandedHost.view.alpha = CGFloat(max(0, 1 - progress / 0.55))
        compactHost.view.alpha = CGFloat(max(0, (progress - 0.2) / 0.8))
        expandedHost.view.isUserInteractionEnabled = progress < 0.45
        compactHost.view.isUserInteractionEnabled = progress >= 0.45
        sortHost.view.frame = CGRect(x: 0, y: visible, width: width, height: sortHeight)
    }

    private var nearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let controller = next as? UIViewController { return controller }
            responder = next
        }
        return nil
    }
}

/// Pause and “this playlist is playing” without subscribing the song list to buffering.
private struct PlaylistPauseWatcher: View {
    @EnvironmentObject private var playback: PlaybackController
    let playlistId: String
    let onChange: (_ active: Bool, _ showsPause: Bool, _ playingVideoId: String?) -> Void

    private var isActive: Bool {
        playback.sourcePlaylistId == playlistId && !playback.queue.isEmpty
    }

    private var showsPause: Bool { isActive && playback.isPlaying }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: isActive, initial: true) { _, _ in
                publish()
            }
            .onChange(of: showsPause) { _, _ in
                publish()
            }
            .onChange(of: playback.nowPlaying?.videoId, initial: true) { _, _ in
                publish()
            }
    }

    private func publish() {
        onChange(isActive, showsPause, playback.nowPlaying?.videoId)
    }
}

/// Remembers where the playlist list rests so the header collapse starts at zero.
private final class PlaylistDetailScrollBridge {
    /// How far the list has moved. The sticky header applies this as a layer frame.
    var headerOffset: CGFloat = 0
    var onHeaderOffset: ((CGFloat) -> Void)?
    /// Distance from the full hero to the one-row header. Updated with the list width.
    var collapseDistance: CGFloat = 0

    func setHeaderOffset(_ value: CGFloat) {
        guard abs(value - headerOffset) > 0.5 else { return }
        headerOffset = value
        onHeaderOffset?(value)
    }

    /// +1 while the list is moving up (collapsing), −1 while it is moving down.
    private(set) var lastDirection: CGFloat = 0
    private var restOffset: CGFloat?
    private var lastRaw: CGFloat?

    func displayedOffset(of scrollView: UIScrollView) -> CGFloat {
        let raw = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        if restOffset == nil {
            restOffset = raw
        }
        if let lastRaw, abs(raw - lastRaw) > 0.5 {
            lastDirection = raw > lastRaw ? 1 : -1
        }
        lastRaw = raw
        return max(0, raw - (restOffset ?? 0))
    }

    func contentOffsetY(forDisplayed displayed: CGFloat, scrollView: UIScrollView) -> CGFloat {
        let raw = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let current = max(0, raw - (restOffset ?? raw))
        return scrollView.contentOffset.y + (displayed - current)
    }

    /// How far this list can scroll, ignoring any collapse fill already added under the songs.
    func maxDisplayedOffset(of scrollView: UIScrollView, excludingFill fill: CGFloat) -> CGFloat {
        _ = displayedOffset(of: scrollView)
        let contentHeight = max(0, scrollView.contentSize.height - max(0, fill))
        let maxOffsetY = contentHeight - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        let maxRaw = maxOffsetY + scrollView.adjustedContentInset.top
        return max(0, maxRaw - (restOffset ?? 0))
    }
}

/// Reads the playlist list's content offset. Lives on the list, not inside a recycled row.
private struct PlaylistDetailScrollOffsetReader: UIViewRepresentable {
    let bridge: PlaylistDetailScrollBridge
    var collapseDistance: CGFloat
    var onFillHeight: (CGFloat) -> Void
    var onChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.onFillHeight = onFillHeight
        context.coordinator.bridge = bridge
        bridge.collapseDistance = collapseDistance
        context.coordinator.attach(from: uiView)
        context.coordinator.refreshCollapseFill()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(bridge: bridge, onChange: onChange, onFillHeight: onFillHeight)
    }

    final class Coordinator: NSObject {
        var bridge: PlaylistDetailScrollBridge
        var onChange: (CGFloat) -> Void
        var onFillHeight: (CGFloat) -> Void
        private weak var observed: UIScrollView?
        private var token: NSKeyValueObservation?
        private var sizeToken: NSKeyValueObservation?
        private var boundsToken: NSKeyValueObservation?
        /// Bottom spacer currently reserved so a short list can still finish the header collapse.
        private var collapseFillHeight: CGFloat = 0
        private var fingerDown = false
        private var gestureID = 0
        /// Captured when the finger lifts. +1 collapses, −1 expands.
        private var releaseCollapsing = true
        private var applyingSnap = false
        private var displayLink: CADisplayLink?
        private var snapStartY: CGFloat = 0
        private var snapTargetY: CGFloat = 0
        private var snapStartTime: CFTimeInterval = 0
        private var snapDuration: CFTimeInterval = 0.32
        private var settleWork: DispatchWorkItem?

        init(
            bridge: PlaylistDetailScrollBridge,
            onChange: @escaping (CGFloat) -> Void,
            onFillHeight: @escaping (CGFloat) -> Void
        ) {
            self.bridge = bridge
            self.onChange = onChange
            self.onFillHeight = onFillHeight
        }

        deinit {
            displayLink?.invalidate()
            settleWork?.cancel()
        }

        func attach(from view: UIView) {
            guard observed == nil else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                self?.attachLater(from: view, attemptsLeft: 8)
            }
        }

        private func attachLater(from view: UIView?, attemptsLeft: Int) {
            guard observed == nil, let view else { return }
            if let scroll = Self.findCollectionView(from: view) {
                observed = scroll
                token = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                    guard let self else { return }
                    let y = self.bridge.displayedOffset(of: scroll)
                    let deliver = {
                        self.onChange(y)
                        self.noteSettled(scroll, displayed: y)
                    }
                    if Thread.isMainThread {
                        deliver()
                    } else {
                        DispatchQueue.main.async(execute: deliver)
                    }
                }
                scroll.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
                sizeToken = scroll.observe(\.contentSize, options: [.new]) { [weak self] scroll, _ in
                    self?.refreshCollapseFill(scroll)
                }
                boundsToken = scroll.observe(\.bounds, options: [.new]) { [weak self] scroll, _ in
                    self?.refreshCollapseFill(scroll)
                }
                onChange(bridge.displayedOffset(of: scroll))
                refreshCollapseFill(scroll)
                return
            }
            guard attemptsLeft > 0 else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                self?.attachLater(from: view, attemptsLeft: attemptsLeft - 1)
            }
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let scroll = pan.view as? UIScrollView else { return }
            switch pan.state {
            case .began, .changed:
                fingerDown = true
                gestureID += pan.state == .began ? 1 : 0
                stopSnap()
            case .ended, .cancelled, .failed:
                fingerDown = false
                let velocity = -pan.velocity(in: scroll).y
                if velocity > 40 {
                    releaseCollapsing = true
                } else if velocity < -40 {
                    releaseCollapsing = false
                } else {
                    releaseCollapsing = bridge.lastDirection >= 0
                }
                let generation = gestureID
                DispatchQueue.main.async { [weak self, weak scroll] in
                    guard let self, let scroll, !self.fingerDown, self.gestureID == generation else { return }
                    self.snapToEnd(scroll)
                }
            default:
                break
            }
        }

        func refreshCollapseFill(_ scroll: UIScrollView? = nil) {
            guard let scroll = scroll ?? observed else { return }
            let apply = { [weak self, weak scroll] in
                guard let self, let scroll else { return }
                self.updateCollapseFill(scroll)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }

        /// Short playlists cannot scroll far enough to pin the compact header. Leave that missing
        /// distance under the songs so the list can still sit against the top bar.
        private func updateCollapseFill(_ scroll: UIScrollView) {
            let distance = bridge.collapseDistance
            guard distance > 1, scroll.bounds.height > 1 else { return }
            let maxDisplayed = bridge.maxDisplayedOffset(of: scroll, excludingFill: collapseFillHeight)
            let fill = max(0, distance - maxDisplayed)
            guard abs(fill - collapseFillHeight) > 0.5 else { return }
            collapseFillHeight = fill
            onFillHeight(fill)
        }

        /// If the list coasts to a stop between the two header forms, finish the snap.
        private func noteSettled(_ scroll: UIScrollView, displayed: CGFloat) {
            settleWork?.cancel()
            guard !fingerDown, !applyingSnap else { return }
            let distance = bridge.collapseDistance
            guard distance > 1, displayed > 6, displayed < distance - 6 else { return }
            let work = DispatchWorkItem { [weak self, weak scroll] in
                guard let self, let scroll, !self.fingerDown, !self.applyingSnap else { return }
                self.snapToEnd(scroll)
            }
            settleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        }

        /// Finger is up and the hero is between its two forms. Finish the collapse or the expand.
        private func snapToEnd(_ scroll: UIScrollView) {
            guard !applyingSnap else { return }
            updateCollapseFill(scroll)
            let distance = bridge.collapseDistance
            guard distance > 1 else { return }
            let displayed = bridge.displayedOffset(of: scroll)
            guard displayed > 6, displayed < distance - 6 else { return }

            let targetDisplayed: CGFloat = releaseCollapsing ? distance : 0
            var targetY = bridge.contentOffsetY(forDisplayed: targetDisplayed, scrollView: scroll)
            let minY = -scroll.adjustedContentInset.top
            let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            targetY = min(max(targetY, minY), maxY)
            guard abs(targetY - scroll.contentOffset.y) > 1 else { return }

            let pan = scroll.panGestureRecognizer
            pan.isEnabled = false
            pan.isEnabled = true
            scroll.setContentOffset(scroll.contentOffset, animated: false)

            applyingSnap = true
            snapStartY = scroll.contentOffset.y
            snapTargetY = targetY
            snapStartTime = CACurrentMediaTime()
            let remaining = abs(targetY - snapStartY)
            snapDuration = min(0.38, max(0.22, remaining / 900))
            displayLink?.invalidate()
            let link = CADisplayLink(target: self, selector: #selector(stepSnap))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func stepSnap() {
            guard let scroll = observed, !fingerDown else {
                stopSnap()
                return
            }
            let t = min(1, (CACurrentMediaTime() - snapStartTime) / snapDuration)
            let eased = 1 - pow(1 - t, 3)
            let y = snapStartY + (snapTargetY - snapStartY) * eased
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
            if t >= 1 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: snapTargetY), animated: false)
                stopSnap()
            }
        }

        private func stopSnap() {
            applyingSnap = false
            displayLink?.invalidate()
            displayLink = nil
        }

        private static func findCollectionView(from view: UIView) -> UIScrollView? {
            var node: UIView? = view
            var hops = 0
            while let current = node, hops < 10 {
                if let found = collectionView(in: current) {
                    return found
                }
                node = current.superview
                hops += 1
            }
            return nil
        }

        private static func collectionView(in view: UIView) -> UIScrollView? {
            if let collection = view as? UICollectionView {
                return collection
            }
            for subview in view.subviews {
                if let found = collectionView(in: subview) {
                    return found
                }
            }
            return nil
        }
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
