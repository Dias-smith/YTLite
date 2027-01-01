import SwiftUI

struct TrackActionSheet: View {
    let context: TrackActionContext
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var isLiked = false
    @State private var isNotInterested = false
    @State private var showShareSheet = false
    /// Bumps after Edit Info so header artwork reloads even when the file path is unchanged.
    @State private var headerRevision: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            YTLiteSheetGrabHandle()

            header
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.bottom, YTLiteLayout.stackLoose)

            Divider().overlay(YTLiteColor.surfaceVariant)

            ScrollView {
                VStack(spacing: 0) {
                    actionRow(
                        systemImage: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup",
                        title: isLiked ? L("player.unlike") : L("player.like")
                    ) { toggleLike() }

                    actionRow(systemImage: "text.insert", title: L("action.play_next")) {
                        playback.insertNext(context.asVideoItem)
                        trackActions.showToast(L("toast.playing_next"))
                        dismiss()
                    }

                    actionRow(systemImage: "text.append", title: L("action.add_to_queue")) {
                        playback.appendToQueue(context.asVideoItem)
                        trackActions.showToast(L("toast.added_to_queue"))
                        dismiss()
                    }

                    actionRow(systemImage: "plus.circle", title: L("action.save_to_library")) {
                        trackActions.openPlaylistPicker()
                    }

                    #if !targetEnvironment(macCatalyst)
                    if canImportFromMac {
                        actionRow(systemImage: "arrow.down.circle", title: L("import.mac.menu")) {
                            beginMacImport()
                        }
                    }
                    #endif

                    actionRow(systemImage: "pencil", title: L("action.edit_info")) {
                        trackActions.openEditInfo()
                    }

                    // Lyrics entry hidden for now (feature not ready in this sheet).
                    // actionRow(systemImage: "text.alignleft", title: L("action.view_lyrics")) {
                    //     trackActions.openLyrics()
                    // }

                    actionRow(systemImage: "square.and.arrow.up", title: L("common.share")) {
                        showShareSheet = true
                    }

                    actionRow(
                        systemImage: isNotInterested ? "eye" : "eye.slash",
                        title: isNotInterested ? L("action.undo_not_interested") : L("action.not_interested")
                    ) { toggleNotInterested() }

                    if context.canRemoveFromQueue
                        || context.canRemoveFromPlaylist
                        || context.canDeleteFromLibrary
                        || context.canRemoveOffline
                        || context.canRemoveFromHistory
                    {
                        Divider().overlay(YTLiteColor.surfaceVariant)
                            .padding(.vertical, 4)
                    }

                    if context.canRemoveFromQueue {
                        actionRow(systemImage: "trash", title: L("player.remove_from_queue")) {
                            playback.removeFromQueue(videoIds: [context.videoId])
                            trackActions.showToast(L("toast.removed_from_queue"))
                            dismiss()
                        }
                    }

                    if context.canRemoveFromPlaylist, let playlistId = context.playlistId {
                        actionRow(systemImage: "text.badge.minus", title: L("action.remove_from_playlist")) {
                            if let playlist = store?.playlist(id: playlistId) {
                                store?.remove(trackId: context.videoId, from: playlist)
                                trackActions.notifyListsChanged()
                                trackActions.showToast(L("toast.removed_from_playlist"))
                            }
                            dismiss()
                        }
                    }

                    if context.canRemoveFromHistory {
                        actionRow(
                            systemImage: "clock.arrow.circlepath",
                            title: L("action.remove_from_history"),
                            destructive: true
                        ) {
                            store?.removeLastPlayed(trackIds: [context.videoId])
                            trackActions.notifyListsChanged()
                            trackActions.showToast(L("toast.removed_from_history"))
                            dismiss()
                        }
                    }

                    if context.canDeleteFromLibrary {
                        actionRow(systemImage: "trash", title: L("action.delete_from_library"), destructive: true) {
                            store?.removeTracksFromLocalLibrary(trackIds: [context.videoId])
                            playback.removeFromQueue(videoIds: [context.videoId])
                            trackActions.notifyListsChanged()
                            trackActions.showToast(L("toast.song_deleted"))
                            dismiss()
                        }
                    }

                    if context.canRemoveOffline {
                        actionRow(systemImage: "airplane", title: L("action.remove_offline"), destructive: true) {
                            let videoId = context.videoId
                            Task {
                                await store?.removeFromOfflinePlaylist(trackId: videoId)
                                trackActions.notifyListsChanged()
                            }
                            trackActions.showToast(L("toast.offline_removed"))
                            dismiss()
                        }
                    }
                }
                .padding(.top, YTLiteLayout.stackDefault)
                // Extra bottom inset so the last row clears the sheet corner / home indicator.
                .padding(.bottom, 28)
            }
        }
        .background(YTLiteColor.surfaceElevated)
        .onAppear { refreshState() }
        .onChange(of: trackActions.listEpoch) { _, _ in
            refreshState()
            headerRevision &+= 1
        }
        .sheet(isPresented: $showShareSheet) {
            SystemShareSheet(items: [context.watchURL])
                .ignoresSafeArea()
        }
        .sheet(isPresented: $trackActions.showPlaylistPicker) {
            PlaylistPickerSheet(item: context.asVideoItem)
                .environmentObject(trackActions)
                .environment(\.libraryStore, store)
        }
        .sheet(isPresented: $trackActions.showEditInfo) {
            EditTrackMetadataSheet(context: context, draftTitle: trackActions.editInfoDraftTitle)
                .environmentObject(trackActions)
                .environmentObject(appModel)
                .environment(\.libraryStore, store)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $trackActions.showLyrics) {
            TrackLyricsSheet(videoId: context.videoId)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: YTLiteLayout.stackLoose) {
            RemoteImage(url: displayThumbnailURL)
                .id("track-action-thumb-\(context.videoId)-\(headerRevision)")
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 4) {
                Text(displayTitle)
                    .font(YTLiteType.rowTitle)
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(1)
                Text(displayChannel)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var displayTitle: String {
        store?.metadata(for: context.videoId)?.customTitle ?? context.title
    }

    private var displayChannel: String {
        store?.metadata(for: context.videoId)?.customArtistName ?? context.channelName
    }

    private var displayThumbnailURL: URL? {
        if let raw = store?.metadata(for: context.videoId)?.customThumbnailUrl,
           let url = TrackThumbnailStorage.resolveURL(raw)
        {
            return url
        }
        return context.thumbnailURL
    }

    private func actionRow(
        systemImage: String,
        title: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            actionRowLabel(systemImage: systemImage, title: title, destructive: destructive)
        }
        .buttonStyle(.plain)
    }

    private func actionRowLabel(systemImage: String, title: String, destructive: Bool = false) -> some View {
        HStack(spacing: YTLiteLayout.stackLoose) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(destructive ? YTLiteColor.danger : YTLiteColor.onSurface)
                .frame(width: 28, alignment: .center)
            Text(title)
                .font(YTLiteType.body)
                .foregroundStyle(destructive ? YTLiteColor.danger : YTLiteColor.onSurface)
            Spacer()
        }
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    /// Catalog songs that are not already stored as a local audio file.
    private var canImportFromMac: Bool {
        guard let store else { return false }
        let id = context.videoId
        guard MacSaveHTTP.isSafeTrackID(id), !LocalTrackID.isLocal(id) else { return false }
        return !store.hasLocalAudioFile(videoId: id)
    }

    #if !targetEnvironment(macCatalyst)
    private func beginMacImport() {
        let item = context.asVideoItem
        let library = store
        let connected = MacSaveLinkCenter.shared.isConnected
        MacSaveProbe.log("menu", "id=\(item.videoId) connected=\(connected ? 1 : 0) title=\(item.title)")
        if connected {
            dismiss()
            MacSingleImportBoard.shared.start(item: item, store: library)
        } else {
            MacSaveLinkCenter.shared.armTransferPageAfterMenuDismiss()
            dismiss()
        }
    }
    #endif

    private func refreshState() {
        isLiked = store?.isFavorite(videoId: context.videoId) ?? false
        isNotInterested = store?.isNotInterested(videoId: context.videoId) ?? false
    }

    private func toggleLike() {
        guard let store else { return }
        if store.isNotInterested(videoId: context.videoId) {
            store.removeNotInterested(videoId: context.videoId)
        }
        store.toggleFavorite(item: context.asVideoItem)
        if context.videoId == playback.nowPlaying?.videoId {
            playback.refreshFavoriteState()
        }
        let liked = store.isFavorite(videoId: context.videoId)
        isLiked = liked
        trackActions.showToast(liked ? L("toast.liked") : L("toast.unliked"))
        trackActions.notifyListsChanged()
        dismiss()
    }

    private func toggleNotInterested() {
        guard let store else { return }
        if store.isFavorite(videoId: context.videoId) {
            store.toggleFavorite(item: context.asVideoItem)
        }
        let nowBlocked = store.toggleNotInterested(videoId: context.videoId)
        isNotInterested = nowBlocked
        if context.videoId == playback.nowPlaying?.videoId {
            playback.refreshFavoriteState()
        }
        trackActions.showToast(
            nowBlocked ? L("toast.not_interested") : L("toast.remove_not_interested")
        )
        trackActions.notifyListsChanged()
        dismiss()
    }
}
