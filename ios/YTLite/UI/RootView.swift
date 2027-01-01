import SwiftUI
import SwiftData
import UIKit

struct RootView: View {
    @EnvironmentObject private var auth: AuthService
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var review: ReviewPromptCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @ObservedObject private var musicModeQuota = MusicModeQuota.shared
    @State private var showMusicModeVip = false
    @Environment(\.modelContext) private var modelContext
    @StateObject private var playerPresentation = PlayerPresentation()
    @ObservedObject private var coldStartVip = ColdStartVipOffer.shared
    @State private var selectedTab: AppTab = .restored
    /// Survives leaving the Search tab so the query and results are still there.
    @StateObject private var searchModel = SearchViewModel()
    @ObservedObject private var shortcutsUI = ShortcutsUIBridge.shared
    /// Survives leaving the You tab so the last shelves stay on screen.
    @StateObject private var youModel = YouViewModel()
    @State private var libraryStore: LibraryStore?
    @State private var syncService: LibrarySyncService?
    @State private var isKeyboardVisible = false
    @State private var playbackCatalog = PlaybackCatalog()

    var body: some View {
        #if targetEnvironment(macCatalyst)
        MacMiniPlayerHost {
            mainInterface
        }
        #else
        mainInterface
        #endif
    }

    private var mainInterface: some View {
        TrackActionHost(libraryStore: libraryStore) {
            AppChrome(
                selectedTab: $selectedTab,
                isAuthenticated: auth.isAuthenticated,
                isKeyboardVisible: isKeyboardVisible
            ) {
                ZStack {
                    Group {
                        switch selectedTab {
                        case .home:
                            HomeView()
                        case .search:
                            Color.clear
                        case .you:
                            Color.clear
                        case .library:
                            LibraryView()
                        case .importMusic:
                            ImportTabView()
                        case .sendToIPhone:
                            #if targetEnvironment(macCatalyst)
                            MacSaveSendSheet(showsCloseButton: false)
                            #else
                            ImportTabView()
                            #endif
                        case .settings:
                            #if targetEnvironment(macCatalyst)
                            NavigationStack {
                                SettingsView()
                            }
                            #else
                            Color.clear
                            #endif
                        }
                    }
                    SearchView(viewModel: searchModel, isActive: selectedTab == .search)
                        .opacity(selectedTab == .search ? 1 : 0)
                        .allowsHitTesting(selectedTab == .search)
                        .accessibilityHidden(selectedTab != .search)
                        .zIndex(selectedTab == .search ? 1 : 0)
                    YouView(viewModel: youModel)
                        .opacity(isYouTabVisible ? 1 : 0)
                        .allowsHitTesting(isYouTabVisible)
                        .accessibilityHidden(!isYouTabVisible)
                        .zIndex(isYouTabVisible ? 1 : 0)
                }
            }
            .environment(\.selectAppTab) { tab in
                selectedTab = tab
                AdSceneLifecycle.recordFirstInteraction(source: "tab")
            }
            .onChange(of: shortcutsUI.searchQuery) { _, query in
                applyShortcutSearch(query)
            }
            .onChange(of: shortcutsUI.openPlayerToken) { _, token in
                guard token > 0, playback.nowPlaying != nil else { return }
                playerPresentation.present()
            }
            .onAppear {
                applyShortcutSearch(shortcutsUI.searchQuery)
                if shortcutsUI.openPlayerToken > 0, playback.nowPlaying != nil {
                    playerPresentation.present()
                }
            }
            .onChange(of: selectedTab) { _, tab in
                tab.persist()
                AdSceneLifecycle.recordFirstInteraction(source: "tab")
                #if DEBUG
                AppDebugSessionState.shared.setTab(Self.debugTabName(tab), viewID: "tab.\(Self.debugTabName(tab))")
                #endif
            }
            .debugView("tab.\(Self.debugTabName(selectedTab))")
            .debugAction("tab.home") { selectedTab = .home }
            .debugAction("tab.search") { selectedTab = .search }
            .debugAction("tab.you") { selectedTab = .you }
            .debugAction("tab.library") { selectedTab = .library }
            .debugAction("tab.import") { selectedTab = .importMusic }
            .debugAction("player.open") { playerPresentation.isPresented = true }
            .debugAction("player.close") { playerPresentation.isPresented = false }
            .background {
                RootPlaybackBridge(
                    libraryStore: $libraryStore,
                    syncService: $syncService,
                    selectedTab: $selectedTab,
                    catalog: playbackCatalog
                )
            }
            .environment(\.playbackCatalog, playbackCatalog)
            .ytLiteAppBackground()
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                isKeyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                isKeyboardVisible = false
            }
            .onChange(of: auth.hasResolvedSession) { _, resolved in
                guard resolved, let libraryStore else { return }
                youModel.restoreSaveIfNeeded(userId: auth.userId)
                ColdStartVipOffer.shared.updateLibrary(
                    count: libraryStore.savedLibrarySongCount(),
                    sessionResolved: true,
                    isAuthenticated: auth.isAuthenticated
                )
            }
            .onChange(of: auth.session?.user.id) { previous, next in
                appModel.syncAuth(auth)
                youModel.restoreSaveIfNeeded(userId: auth.userId)
                guard let libraryStore else { return }

                Task {
                    // Any auth transition (login / logout / switch) shows Library spinner.
                    let t0 = SyncProbe.now()
                    let trace = SyncProbe.newTraceId()
                    SyncProbe.currentTrace = trace
                    let source: String
                    if next == nil {
                        source = "root_user_to_guest"
                    } else if previous == nil {
                        source = "root_guest_to_user"
                    } else if previous != next {
                        source = "root_user_switch"
                    } else {
                        source = "root_user_same"
                    }
                    SyncProbe.logTrace("sync.start", "source=\(source)")
                    AppAnalytics.librarySyncStart(source: "login")
                    let userDidSignIn = auth.consumeUserInitiatedSignIn()
                    appModel.beginLibrarySync(presentsModal: userDidSignIn)
                    defer {
                        let ms = SyncProbe.ms(since: t0)
                        SyncProbe.logTrace("sync.end", "source=\(source) total_ms=\(ms)")
                        AppAnalytics.librarySyncEnd(ok: true, ms: ms)
                        appModel.endLibrarySync()
                        ColdStartVipOffer.shared.noteInitialSyncFinished(
                            count: libraryStore.savedLibrarySongCount()
                        )
                    }

                    guard let next else {
                        // Sign out → guest bucket (keep prior user buckets).
                        libraryStore.setOwnerKey(OwnerKeyStore.stableGuestOwnerKey)
                        WatchLibraryHost.shared.refresh()
                        AdEligibility.refreshInventoryIfEligible()
                        await DailyListenNotificationScheduler.refresh(using: libraryStore)
                        return
                    }

                    let userKey = OwnerKeyStore.userOwnerKey(userId: next.uuidString)
                    let guestKey = OwnerKeyStore.stableGuestOwnerKey

                    if previous == nil {
                        // Guest → User: merge guest into this user, then sync.
                        await syncService?.mergeGuestIntoUserAndSync(
                            store: libraryStore,
                            guestKey: guestKey,
                            userKey: userKey
                        )
                    } else if previous != next {
                        // User A → User B: switch bucket only (keep A stored).
                        libraryStore.setOwnerKey(userKey)
                        await syncService?.syncBidirectional(store: libraryStore)
                    } else {
                        libraryStore.setOwnerKey(userKey)
                        await syncService?.syncBidirectional(store: libraryStore)
                    }
                    AdEligibility.refreshInventoryIfEligible()
                    await DailyListenNotificationScheduler.refresh(using: libraryStore)
                    WatchLibraryHost.shared.refresh()
                }
            }
            .onChange(of: appModel.isLibrarySyncing) { _, syncing in
                review.setBusy("librarySync", syncing)
            }
            .onChange(of: auth.isBusy) { _, busy in
                review.setBusy("auth", busy)
            }
            .sheet(isPresented: $review.showSheet) {
                ReviewPromptSheet()
                    .presentationDetents([.height(280)])
                    .presentationDragIndicator(.hidden)
                    .presentationBackground(YTLiteColor.surfaceElevated)
            }
            .sheet(isPresented: $appModel.showLocaleSetupSheet) {
                LocaleSetupSheet(
                    languageCode: appModel.languageCode,
                    regionCode: appModel.contentRegionCode
                )
                .environmentObject(appModel)
            }
            .sheet(isPresented: $appModel.showFeatureIntroSheet) {
                FeatureIntroSheet()
                    .environmentObject(appModel)
            }
            .onChange(of: appModel.showLocaleSetupSheet) { _, showing in
                if !showing { ColdStartVipOffer.shared.consider() }
            }
            .onChange(of: appModel.showFeatureIntroSheet) { _, showing in
                if !showing { ColdStartVipOffer.shared.consider() }
            }
            .fullScreenCover(isPresented: $coldStartVip.isPresented, onDismiss: {
                ColdStartVipOffer.shared.paywallDidFinishDismissing()
            }) {
                VipView()
                    .environmentObject(appModel)
            }
            .fullScreenCover(isPresented: $showMusicModeVip, onDismiss: {
                playback.applyPreferredMusicModeIfAllowed()
            }) {
                VipView()
                    .environmentObject(appModel)
            }
            .onChange(of: musicModeQuota.vipPromptToken) { _, token in
                // Player detail is already a sheet. Its own cover sits above it.
                guard token > 0, !coldStartVip.isPresented, !playerPresentation.isPresented else { return }
                showMusicModeVip = true
            }
        }
        // Must wrap TrackActionHost so AppChrome itself (not only its children) receives it.
        .environmentObject(playerPresentation)
        .onAppear {
            youModel.restoreSaveIfNeeded(userId: auth.userId)
        }
    }

    private var isYouTabVisible: Bool {
        if selectedTab == .you { return true }
        #if !targetEnvironment(macCatalyst)
        return selectedTab == .settings
        #else
        return false
        #endif
    }
}

enum AppTab: String, Hashable {
    case home, search, you, library, importMusic, sendToIPhone, settings

    private static let storageKey = "selected_app_tab"

    static var restored: AppTab {
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let tab = AppTab(rawValue: raw)
        else { return .home }
        return tab
    }

    func persist() {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey)
    }
}

extension RootView {
    fileprivate func applyShortcutSearch(_ query: String?) {
        guard let query else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            _ = shortcutsUI.consumeSearch()
            return
        }
        if playerPresentation.isPresented {
            playerPresentation.dismiss()
        }
        selectedTab = .search
        searchModel.requestShortcutSearch(trimmed)
        _ = shortcutsUI.consumeSearch()
    }

    fileprivate static func debugTabName(_ tab: AppTab) -> String {
        switch tab {
        case .home: return "home"
        case .search: return "search"
        case .you: return "you"
        case .library: return "library"
        case .importMusic: return "import"
        case .sendToIPhone: return "sendToIPhone"
        case .settings: return "settings"
        }
    }
}

private struct LibraryStoreKey: EnvironmentKey {
    static let defaultValue: LibraryStore? = nil
}

private struct SelectAppTabKey: EnvironmentKey {
    static let defaultValue: ((AppTab) -> Void)? = nil
}

/// Forwards play and queue commands without subscribing the caller to playback publishes.
@MainActor
final class PlaybackCatalog {
    weak var controller: PlaybackController?

    func bind(_ controller: PlaybackController) {
        self.controller = controller
    }

    func play(
        items: [VideoItem],
        startAt index: Int = 0,
        sourcePlaylistId: String? = nil,
        analyticsSource: String = "unknown"
    ) {
        controller?.play(
            items: items,
            startAt: index,
            sourcePlaylistId: sourcePlaylistId,
            analyticsSource: analyticsSource
        )
    }

    func insertNext(_ items: [VideoItem]) {
        controller?.insertNext(items)
    }

    func appendToQueue(_ items: [VideoItem]) {
        controller?.appendToQueue(items)
    }

    func refreshSubscribeState() {
        controller?.refreshSubscribeState()
    }

    func refreshSubscribeStateIfPlaying(channelId: String) {
        guard controller?.nowPlaying?.channelId == channelId else { return }
        controller?.refreshSubscribeState()
    }

    func togglePlayPause() { controller?.togglePlayPause() }
    func playNext() { controller?.playNext() }
    func playPrevious() { controller?.playPrevious() }
    func cycleRepeatMode() { _ = controller?.cycleRepeatMode() }
    func playQueueIndex(_ index: Int) { controller?.playQueueIndex(index) }

    func removeFromQueue(videoIds: Set<String>) {
        controller?.removeFromQueue(videoIds: videoIds)
    }

    var isPlaying: Bool { controller?.isPlaying == true }

    func resumeAfterSystemPicker() {
        controller?.resumeAfterSystemPickerIfNeeded(wasPlaying: true)
    }

    #if targetEnvironment(macCatalyst)
    func downloadToMac(items: [VideoItem], libraryStore: LibraryStore?) {
        guard let controller else { return }
        MacSongSaveDownloads.start(items: items, libraryStore: libraryStore, playback: controller)
    }

    func downloadToMac(videoId: String, thumbnailURL: URL?, libraryStore: LibraryStore?) {
        guard let controller else { return }
        let isCurrent = controller.nowPlaying?.videoId == videoId
        MacSongSaveDownloads.start(
            videoId: videoId,
            thumbnailURL: thumbnailURL,
            libraryStore: libraryStore,
            playingSource: isCurrent ? controller.macPlaybackStreamSource() : nil
        )
    }
    #endif
}

private enum PlaybackCatalogFallback {
    static let value: PlaybackCatalog = MainActor.assumeIsolated { PlaybackCatalog() }
}

private struct PlaybackCatalogKey: EnvironmentKey {
    static var defaultValue: PlaybackCatalog { PlaybackCatalogFallback.value }
}

extension EnvironmentValues {
    var playbackCatalog: PlaybackCatalog {
        get { self[PlaybackCatalogKey.self] }
        set { self[PlaybackCatalogKey.self] = newValue }
    }
}

/// Holds the playback subscription that used to sit on the tab root.
private struct RootPlaybackBridge: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var auth: AuthService
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @Environment(\.modelContext) private var modelContext
    @Binding var libraryStore: LibraryStore?
    @Binding var syncService: LibrarySyncService?
    @Binding var selectedTab: AppTab
    let catalog: PlaybackCatalog

    var body: some View {
        let _ = catalog.bind(playback)
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .debugAction("playback.toggle") { catalog.togglePlayPause() }
            .debugAction("playback.next") { catalog.playNext() }
            .debugAction("playback.previous") { catalog.playPrevious() }
            .debugAction("playback.cycle_repeat") { catalog.cycleRepeatMode() }
            .debugAction("queue.play_next_index") {
                let target = playback.queueIndex + 1
                guard playback.queue.indices.contains(target) else { return }
                playback.playQueueIndex(target)
            }
            .onAppear {
                #if DEBUG
                AppDebugSessionState.shared.setTab(
                    RootView.debugTabName(selectedTab),
                    viewID: "tab.\(RootView.debugTabName(selectedTab))"
                )
                AppDebugSessionState.shared.returnToRoot = {
                    playerPresentation.isPresented = false
                    selectedTab = .home
                }
                AppDebugSessionState.shared.extraSnapshot = {
                    [
                        "playback": playback.debugStateSnapshot(),
                        "auth": [
                            "isAuthenticated": auth.isAuthenticated,
                        ] as [String: Any],
                        "playerPresented": playerPresentation.isPresented,
                    ]
                }
                #endif
                configureLibraryIfNeeded()
            }
    }

    private func configureLibraryIfNeeded() {
        StreamResolver.shared.warm()
        guard libraryStore == nil else { return }
        let ownerKey = OwnerKeyStore.current(auth: auth)
        let store = LibraryStore(modelContext: modelContext, ownerKey: ownerKey)
        libraryStore = store
        playback.libraryStore = store
        ShortcutsRuntime.shared.bind(libraryStore: store)
        AdEligibility.bind(libraryStore: store)
        ColdStartVipOffer.shared.updateLibrary(
            count: store.savedLibrarySongCount(),
            sessionResolved: auth.hasResolvedSession,
            isAuthenticated: auth.isAuthenticated
        )
        appModel.bumpLibraryRevision()
        Task { await DailyListenNotificationScheduler.refresh(using: store) }
        playback.consumePendingDailyListenIfNeeded()
        let sync = LibrarySyncService(auth: auth)
        syncService = sync
        store.onOfflinePlaylistChanged = {
            appModel.bumpLibraryRevision()
        }
        store.onMutate = {
            Task {
                await sync.pushAll(store: store)
                AdEligibility.refreshInventoryIfEligible()
            }
        }
        store.onLastPlayedProgressSync = {
            Task { await sync.pushLastPlayedProgress(store: store) }
        }
        WatchLibraryHost.shared.start(store: store, playback: playback, auth: auth)
        store.onUnsubscribeChannel = { channelId in
            Task { await sync.deleteSubscribedChannel(channelId: channelId) }
        }
        Task { @MainActor in
            await Task.yield()
            if store.repairPlaceholderTitlesLocally() > 0 {
                playback.reenrichTitlesFromLibrary()
                appModel.bumpLibraryRevision()
            }
            if await store.repairPlaceholderTitlesFromNetwork() > 0 {
                playback.reenrichTitlesFromLibrary()
                appModel.bumpLibraryRevision()
            }
            if store.pruneMissingImportedTracks() > 0 {
                appModel.bumpLibraryRevision()
            }
        }
        guard auth.isAuthenticated else { return }
        Task {
            let t0 = SyncProbe.now()
            let trace = SyncProbe.newTraceId()
            SyncProbe.currentTrace = trace
            SyncProbe.logTrace("sync.start", "source=root_appear")
            AppAnalytics.librarySyncStart(source: "appear")
            appModel.beginLibrarySync()
            defer {
                let ms = SyncProbe.ms(since: t0)
                SyncProbe.logTrace("sync.end", "source=root_appear total_ms=\(ms)")
                AppAnalytics.librarySyncEnd(ok: true, ms: ms)
                appModel.endLibrarySync()
                ColdStartVipOffer.shared.noteInitialSyncFinished(
                    count: store.savedLibrarySongCount()
                )
            }
            await sync.syncBidirectional(store: store)
            if store.repairPlaceholderTitlesLocally() > 0 {
                playback.reenrichTitlesFromLibrary()
            }
            if await store.repairPlaceholderTitlesFromNetwork() > 0 {
                playback.reenrichTitlesFromLibrary()
            }
            if store.pruneMissingImportedTracks() > 0 {
                appModel.bumpLibraryRevision()
            }
            AdEligibility.refreshInventoryIfEligible()
            await DailyListenNotificationScheduler.refresh(using: store)
        }
    }
}

/// Reloads a page when subscribe state changes, without subscribing that page to playback.
struct PlaybackSubscribeWatcher: View {
    @EnvironmentObject private var playback: PlaybackController
    let onChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: playback.isChannelSubscribed) { _, _ in
                onChange()
            }
    }
}

extension EnvironmentValues {
    var libraryStore: LibraryStore? {
        get { self[LibraryStoreKey.self] }
        set { self[LibraryStoreKey.self] = newValue }
    }

    var selectAppTab: ((AppTab) -> Void)? {
        get { self[SelectAppTabKey.self] }
        set { self[SelectAppTabKey.self] = newValue }
    }
}
