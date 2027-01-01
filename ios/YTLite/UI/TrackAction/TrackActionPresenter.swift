import Foundation
import Combine

/// Global host for the track rich menu overlays (Android TrackActionHost).
@MainActor
final class TrackActionPresenter: ObservableObject {
    @Published var context: TrackActionContext?
    @Published var showActions = false
    @Published var showPlaylistPicker = false
    @Published var showEditInfo = false
    /// Prefills Title when a shortcut opens the editor. Cleared after the sheet reads it.
    var editInfoDraftTitle: String?
    @Published var showLyrics = false
    @Published var toastMessage: String?
    /// Bumps when lists should drop not-interested / refresh after mutations.
    @Published private(set) var listEpoch: Int = 0
    /// Bumps when all menu sheets should close (e.g. after save-to-playlist).
    @Published private(set) var menuCloseToken: Int = 0

    private var toastTask: Task<Void, Never>?
    private var dismissThenToastTask: Task<Void, Never>?

    func present(_ context: TrackActionContext) {
        self.context = context
        showActions = true
    }

    func present(
        item: VideoItem,
        playlistId: String? = nil,
        canRemoveFromPlaylist: Bool = false,
        canRemoveFromQueue: Bool = false,
        canDeleteFromLibrary: Bool = false,
        canRemoveOffline: Bool = false,
        canRemoveFromHistory: Bool = false
    ) {
        present(
            TrackActionContext(
                item: item,
                playlistId: playlistId,
                canRemoveFromPlaylist: canRemoveFromPlaylist,
                canRemoveFromQueue: canRemoveFromQueue,
                canDeleteFromLibrary: canDeleteFromLibrary,
                canRemoveOffline: canRemoveOffline,
                canRemoveFromHistory: canRemoveFromHistory
            )
        )
    }

    func dismissActions() {
        showActions = false
    }

    /// Closes rich menu + playlist picker / edit / lyrics overlays.
    func dismissAllOverlays() {
        showActions = false
        showPlaylistPicker = false
        showEditInfo = false
        showLyrics = false
    }

    func openPlaylistPicker() {
        showPlaylistPicker = true
    }

    func openEditInfo(draftTitle: String? = nil) {
        editInfoDraftTitle = draftTitle
        showEditInfo = true
    }

    /// Opens the metadata editor without the track action menu.
    func presentEditInfo(item: VideoItem, draftTitle: String) {
        context = TrackActionContext(item: item)
        showActions = false
        openEditInfo(draftTitle: draftTitle)
    }

    func openLyrics() {
        showLyrics = true
    }

    func notifyListsChanged() {
        listEpoch += 1
    }

    /// Refresh the open action-sheet context after Edit Info / metadata mutations.
    func refreshPresentedItem(using store: LibraryStore) {
        guard let current = context else { return }
        let refreshed = store.displayItem(for: current.asVideoItem)
        context = TrackActionContext(
            item: refreshed,
            playlistId: current.playlistId,
            canRemoveFromPlaylist: current.canRemoveFromPlaylist,
            canRemoveFromQueue: current.canRemoveFromQueue,
            canDeleteFromLibrary: current.canDeleteFromLibrary,
            canRemoveOffline: current.canRemoveOffline,
            canRemoveFromHistory: current.canRemoveFromHistory
        )
    }

    /// Dismiss every overlay first, then show toast after the sheet animation.
    func completePlaylistSave(toast message: String) {
        dismissAllOverlays()
        menuCloseToken += 1
        dismissThenToastTask?.cancel()
        toastTask?.cancel()
        toastMessage = nil
        dismissThenToastTask = Task {
            try? await Task.sleep(nanoseconds: 380_000_000)
            guard !Task.isCancelled else { return }
            showToast(message)
        }
    }

    /// The batch playlist sheet covers the root toast until it finishes dismissing.
    func showToastAfterSheet(_ message: String) {
        dismissThenToastTask?.cancel()
        toastTask?.cancel()
        toastMessage = nil
        dismissThenToastTask = Task {
            try? await Task.sleep(nanoseconds: 380_000_000)
            guard !Task.isCancelled else { return }
            showToast(message)
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(nanoseconds: YTLiteToastBanner.displayNanoseconds)
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }
}
