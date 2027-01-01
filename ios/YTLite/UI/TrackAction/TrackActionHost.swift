import SwiftUI

/// Attaches global track-action + playlist-action sheets + toast to any root content.
struct TrackActionHost<Content: View>: View {
    var libraryStore: LibraryStore?
    @StateObject private var presenter = TrackActionPresenter()
    @StateObject private var playlistPresenter = PlaylistActionPresenter()
    @ViewBuilder var content: () -> Content
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @ObservedObject private var shortcutsUI = ShortcutsUIBridge.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var renameText = ""

    private var isPresentingAdBlockingSheet: Bool {
        presenter.showActions
            || playlistPresenter.showActions
            || playlistPresenter.showRename
            || playlistPresenter.showDeleteConfirm
    }

    var body: some View {
        content()
            .environmentObject(presenter)
            .environmentObject(playlistPresenter)
            .environment(\.libraryStore, libraryStore)
            .sheet(isPresented: $presenter.showActions) {
                if let context = presenter.context {
                    TrackActionSheet(context: context)
                        .environmentObject(presenter)
                        .environmentObject(appModel)
                        .environment(\.libraryStore, libraryStore)
                        .presentationDetents(
                            YTLiteAdaptive.sheetDetents(
                                compact: [.fraction(0.72), .large],
                                sizeClass: horizontalSizeClass
                            )
                        )
                        .presentationDragIndicator(.hidden)
                        .presentationContentInteraction(.scrolls)
                        .presentationBackground(YTLiteColor.surfaceElevated)
                }
            }
            #if !targetEnvironment(macCatalyst)
            .onChange(of: presenter.showActions) { _, showing in
                if !showing {
                    MacSaveLinkCenter.shared.openTransferPageIfArmed()
                }
            }
            #endif
            .sheet(isPresented: $playlistPresenter.showActions) {
                if let context = playlistPresenter.context {
                    PlaylistActionSheet(context: context)
                        .environmentObject(playlistPresenter)
                        .environment(\.libraryStore, libraryStore)
                        .presentationDetents(
                            YTLiteAdaptive.sheetDetents(
                                compact: [.fraction(0.55), .large],
                                sizeClass: horizontalSizeClass
                            )
                        )
                        .presentationDragIndicator(.hidden)
                        .presentationContentInteraction(.scrolls)
                        .presentationBackground(YTLiteColor.surfaceElevated)
                }
            }
            .sheet(isPresented: $playlistPresenter.showRename) {
                EditPlaylistNameSheet(
                    name: $renameText,
                    onCancel: { playlistPresenter.showRename = false },
                    onSave: { commitRename() }
                )
                .presentationDetents(
                    YTLiteAdaptive.sheetDetents(
                        compact: [.height(280)],
                        regular: [.height(320), .medium],
                        sizeClass: horizontalSizeClass
                    )
                )
                .presentationDragIndicator(.hidden)
                .presentationBackground(YTLiteColor.surfaceElevated)
            }
            .onChange(of: playlistPresenter.showRename) { _, isPresented in
                if isPresented {
                    renameText = playlistPresenter.context?.title ?? ""
                }
            }
            .sheet(isPresented: $playlistPresenter.showDeleteConfirm) {
                PlaylistDeleteConfirmSheet()
                    .environmentObject(playlistPresenter)
                    .environment(\.libraryStore, libraryStore)
                    .presentationDetents(
                        YTLiteAdaptive.sheetDetents(
                            compact: [.medium],
                            sizeClass: horizontalSizeClass
                        )
                    )
                    .presentationBackground(YTLiteColor.surfaceElevated)
            }
            .onChange(of: isPresentingAdBlockingSheet) { _, blocked in
                AdSceneLifecycle.setUIBlocked("track_action_host", blocked: blocked)
            }
            .onDisappear {
                AdSceneLifecycle.setUIBlocked("track_action_host", blocked: false)
            }
            .sheet(isPresented: Binding(
                get: { presenter.showEditInfo && !presenter.showActions && !playerPresentation.isPresented },
                set: { presenter.showEditInfo = $0 }
            )) {
                if let context = presenter.context {
                    EditTrackMetadataSheet(context: context, draftTitle: presenter.editInfoDraftTitle)
                        .environmentObject(presenter)
                        .environmentObject(appModel)
                        .environmentObject(playback)
                        .environment(\.libraryStore, libraryStore)
                        .presentationDetents([.large])
                        .presentationDragIndicator(.hidden)
                        .presentationBackground(YTLiteColor.surfaceElevated)
                }
            }
            .onChange(of: shortcutsUI.editTitleToken) { _, token in
                guard token > 0, !playerPresentation.isPresented else { return }
                presentShortcutEditTitle()
            }
            .onAppear {
                if shortcutsUI.editTitleToken > 0, !playerPresentation.isPresented {
                    presentShortcutEditTitle()
                }
            }
            .ytLiteToast(
                presenter.toastMessage ?? playlistPresenter.toastMessage,
                bottomPadding: 96
            )
    }

    private func presentShortcutEditTitle() {
        guard let title = shortcutsUI.consumeEditTitle(),
              let item = playback.nowPlaying
        else { return }
        presenter.presentEditInfo(
            item: VideoItem(
                videoId: item.videoId,
                title: item.title,
                channelName: item.channelName,
                thumbnailURL: item.thumbnailURL,
                durationText: item.durationText
            ),
            draftTitle: title
        )
    }

    private func commitRename() {
        guard let context = playlistPresenter.context,
              context.canEdit,
              let playlist = libraryStore?.playlist(id: context.playlistId)
        else {
            playlistPresenter.showRename = false
            return
        }
        libraryStore?.renamePlaylist(playlist, name: renameText)
        playlistPresenter.showRename = false
        playlistPresenter.showToast(L("toast.playlist_updated"))
        playlistPresenter.notifyListsChanged()
    }
}

private struct EditPlaylistNameSheet: View {
    @Binding var name: String
    var onCancel: () -> Void
    var onSave: () -> Void

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("library.edit_playlist"))

            Text(L("common.name"))
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.bottom, 6)

            YTLiteSheetField(placeholder: L("common.name"), text: $name)

            Spacer(minLength: 20)

            VStack(spacing: 10) {
                YTLiteSheetPrimaryButton(title: L("common.save"), enabled: canSave, action: onSave)
                YTLiteSheetSecondaryButton(title: L("common.cancel"), action: onCancel)
            }
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(YTLiteColor.surfaceElevated)
    }
}

/// Isolated sheet so delete uses `libraryStore` from the environment (not a stale capture).
private struct PlaylistDeleteConfirmSheet: View {
    @Environment(\.libraryStore) private var store
    @EnvironmentObject private var playlistPresenter: PlaylistActionPresenter

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: YTLiteLayout.stackLoose) {
                Text(
                    Lf(
                        "library.delete_playlist_confirm",
                        playlistPresenter.context?.title ?? L("common.playlist_lowercase")
                    )
                )
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                Spacer()
                Button {
                    commitDelete()
                } label: {
                    Text(L("common.delete"))
                        .font(YTLiteType.labelEmphasized)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(YTLiteColor.danger)
                Button {
                    playlistPresenter.showDeleteConfirm = false
                } label: {
                    Text(L("common.cancel"))
                        .font(YTLiteType.labelEmphasized)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
            }
            .padding(YTLiteLayout.screenPadding)
            .background(YTLiteColor.surfaceElevated)
            .navigationTitle(L("library.delete_playlist_q"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func commitDelete() {
        defer {
            playlistPresenter.showDeleteConfirm = false
        }
        guard let context = playlistPresenter.context, context.canDelete else { return }
        let deleted = store?.deletePlaylist(id: context.playlistId) ?? false
        guard deleted else { return }
        playlistPresenter.showToast(L("toast.playlist_deleted"))
        playlistPresenter.notifyListsChanged()
    }
}
