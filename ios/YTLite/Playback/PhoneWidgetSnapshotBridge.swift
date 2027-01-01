import AppIntents
import Combine
import Foundation
import UIKit
#if !targetEnvironment(macCatalyst)
import WidgetKit
#endif

/// Writes Now Playing into the App Group for the iPhone Home Screen / Lock Screen widget.
enum PhoneWidgetSnapshotBridge {
    private static var pendingReload: DispatchWorkItem?
    /// Follow-up reload. The reload WidgetKit starts when an App Intent returns
    /// is often coalesced with the in-app reload and keeps the old button image.
    private static var retryReload: DispatchWorkItem?
    private static let reloadLock = NSLock()
    /// Once audio stops, iOS suspends the process before WidgetKit reads the new
    /// snapshot. This lease keeps the reload (and its short retry) alive.
    private static var reloadBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private static var endReloadLease: DispatchWorkItem?
    private static let leaseLock = NSLock()

    static func publish(
        videoId: String?,
        title: String?,
        artist: String?,
        thumbnailURL: URL?,
        artwork: UIImage?,
        isPlaying: Bool,
        reloadImmediately: Bool = false,
        retry: Bool = true
    ) {
        let widgetSnapshot: PhoneWidgetPlaybackSnapshot = {
            guard let videoId, !videoId.isEmpty else {
                return .empty
            }
            let revision = resolveArtworkRevision(videoId: videoId, artwork: artwork)
            return PhoneWidgetPlaybackSnapshot(
                videoId: videoId,
                title: title?.isEmpty == false ? (title ?? "Mixtube") : "Mixtube",
                artist: artist ?? "",
                thumbnailURL: thumbnailURL?.absoluteString,
                isPlaying: isPlaying,
                updatedAt: Date().timeIntervalSince1970,
                artworkRevision: revision
            )
        }()
        PhoneWidgetPlaybackSnapshotStore.save(widgetSnapshot)
        if reloadImmediately {
            reloadTimelinesNow(retry: retry)
        } else {
            scheduleTimelineReload()
        }
    }

    /// Prefer freshly written cover bytes; otherwise reuse an on-disk cover for this videoId
    /// so title/cover stay paired while a network fetch is still in flight.
    private static func resolveArtworkRevision(videoId: String, artwork: UIImage?) -> Int {
        if let artwork, PhoneWidgetArtworkStore.save(artwork, videoId: videoId) {
            return artworkStamp()
        }
        guard PhoneWidgetArtworkStore.hasFile(videoId: videoId) else { return 0 }
        let prior = PhoneWidgetPlaybackSnapshotStore.load()
        if prior.videoId == videoId, prior.artworkRevision > 0 {
            return prior.artworkRevision
        }
        return artworkStamp()
    }

    private static func artworkStamp() -> Int {
        max(1, Int(Date().timeIntervalSince1970 * 1000) % Int.max)
    }

    /// Coalesce rapid title → cover publishes into one WidgetKit reload.
    private static func scheduleTimelineReload() {
        leaseBackgroundTimeForWidgetReload()
        reloadLock.lock()
        pendingReload?.cancel()
        let work = DispatchWorkItem {
            #if !targetEnvironment(macCatalyst)
            WidgetCenter.shared.reloadTimelines(ofKind: PhoneWidgetShared.widgetKind)
            #endif
        }
        pendingReload = work
        reloadLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private static func reloadTimelinesNow(retry shouldRetry: Bool) {
        leaseBackgroundTimeForWidgetReload()
        reloadLock.lock()
        pendingReload?.cancel()
        pendingReload = nil
        retryReload?.cancel()
        retryReload = nil
        let retry = DispatchWorkItem {
            #if !targetEnvironment(macCatalyst)
            WidgetCenter.shared.reloadTimelines(ofKind: PhoneWidgetShared.widgetKind)
            #endif
        }
        if shouldRetry {
            retryReload = retry
        }
        reloadLock.unlock()
        let reload = {
            #if !targetEnvironment(macCatalyst)
            WidgetCenter.shared.reloadTimelines(ofKind: PhoneWidgetShared.widgetKind)
            #endif
        }
        if Thread.isMainThread {
            reload()
        } else {
            DispatchQueue.main.async(execute: reload)
        }
        if shouldRetry {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: retry)
        }
    }

    /// Keep the app runnable long enough for WidgetKit to consume a background reload.
    static func leaseBackgroundTimeForWidgetReload() {
        let start = {
            leaseLock.lock()
            let needsTask = reloadBackgroundTask == .invalid
            endReloadLease?.cancel()
            leaseLock.unlock()
            if needsTask {
                // Do not hold `leaseLock` across `beginBackgroundTask` — the expiration
                // handler must end the task before it returns and may run immediately.
                let id = UIApplication.shared.beginBackgroundTask(withName: "ytlite.widget.reload") {
                    endReloadBackgroundLease()
                }
                leaseLock.lock()
                if reloadBackgroundTask == .invalid {
                    reloadBackgroundTask = id
                } else if id != .invalid {
                    UIApplication.shared.endBackgroundTask(id)
                }
                leaseLock.unlock()
            }
            let work = DispatchWorkItem {
                endReloadBackgroundLease()
            }
            leaseLock.lock()
            endReloadLease = work
            leaseLock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        }
        if Thread.isMainThread {
            start()
        } else {
            DispatchQueue.main.async(execute: start)
        }
    }

    private static func endReloadBackgroundLease() {
        leaseLock.lock()
        endReloadLease?.cancel()
        endReloadLease = nil
        let id = reloadBackgroundTask
        reloadBackgroundTask = .invalid
        leaseLock.unlock()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

/// Consumes pending commands written by iPhone Widget App Intents.
@MainActor
final class PhoneWidgetCommandBridge {
    static let shared = PhoneWidgetCommandBridge()

    private weak var playback: PlaybackController?
    private var darwinObserverInstalled = false

    private init() {}

    func start(playback: PlaybackController) {
        self.playback = playback
        PhoneWidgetIntentDispatcher.handler = { [weak self] command in
            self?.apply(command)
        }
        installDarwinObserverIfNeeded()
        consumePending()
    }

    func consumePending() {
        guard let command = PhoneWidgetCommandQueue.consume() else { return }
        apply(command)
    }

    private func apply(_ command: PhoneWidgetCommand) {
        guard let playback else {
            // Not bound yet — stash for the next start/active cycle.
            PhoneWidgetCommandQueue.enqueue(command)
            return
        }
        switch command {
        case .togglePlayPause:
            // May call `playCurrentQueueItem()` without flipping `isPlaying` immediately;
            // surface sync + a short follow-up cover both the instant and settled states.
            playback.togglePlayPause()
            playback.publishNowPlaying()
            playback.publishPhoneWidgetSnapshot(force: true)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                playback.publishPhoneWidgetSnapshot(force: true)
            }
        case .next:
            playback.playNext()
            playback.publishNowPlaying()
            playback.publishPhoneWidgetSnapshot(force: true)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                playback.publishPhoneWidgetSnapshot(force: true)
            }
        case .previous:
            playback.playPrevious()
            playback.publishNowPlaying()
            playback.publishPhoneWidgetSnapshot(force: true)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                playback.publishPhoneWidgetSnapshot(force: true)
            }
        }
    }

    private func installDarwinObserverIfNeeded() {
        guard !darwinObserverInstalled else { return }
        darwinObserverInstalled = true
        let name = PhoneWidgetShared.darwinNotifyName
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let bridge = Unmanaged<PhoneWidgetCommandBridge>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    bridge.consumePending()
                }
            },
            name,
            nil,
            .deliverImmediately
        )
    }
}

/// User-visible failures for Mixtube Shortcuts and Siri.
enum ShortcutsError: Error, CustomLocalizedStringResourceConvertible {
    case notReady
    case nothingPlaying
    case emptyPlaylist
    case emptyHistory
    case emptyQuery
    case emptyTitle
    case cannotSwitchMode
    case musicModeLimit

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady:
            "Mixtube is still starting. Try again in a moment."
        case .nothingPlaying:
            "Nothing is playing in Mixtube."
        case .emptyPlaylist:
            "That playlist has no songs."
        case .emptyHistory:
            "History is empty."
        case .emptyQuery:
            "Say what to search for."
        case .emptyTitle:
            "Say the new song title."
        case .cannotSwitchMode:
            "This song cannot switch between Audio and Video."
        case .musicModeLimit:
            "Audio mode needs VIP after the free songs are used."
        }
    }
}

enum ShortcutsPlaybackMode: String, AppEnum {
    case audio = "audio"
    case video = "video"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Playback Mode")
    static var caseDisplayRepresentations: [ShortcutsPlaybackMode: DisplayRepresentation] = [
        .audio: "Audio",
        .video: "Video",
    ]
}

enum ShortcutsRepeatMode: String, AppEnum {
    case off = "off"
    case all = "all"
    case one = "one"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Repeat")
    static var caseDisplayRepresentations: [ShortcutsRepeatMode: DisplayRepresentation] = [
        .off: "Off",
        .all: "All",
        .one: "One",
    ]

    var queueMode: QueueRepeatMode {
        switch self {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }

    init(_ mode: QueueRepeatMode) {
        switch mode {
        case .off: self = .off
        case .all: self = .all
        case .one: self = .one
        }
    }
}

enum ShortcutsSleepTimer: String, AppEnum {
    case off = "off"
    case minutes15 = "15"
    case minutes30 = "30"
    case minutes45 = "45"
    case minutes60 = "60"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Sleep Timer")
    static var caseDisplayRepresentations: [ShortcutsSleepTimer: DisplayRepresentation] = [
        .off: "Off",
        .minutes15: "15 minutes",
        .minutes30: "30 minutes",
        .minutes45: "45 minutes",
        .minutes60: "60 minutes",
    ]

    var minutes: Int? {
        switch self {
        case .off: nil
        case .minutes15: 15
        case .minutes30: 30
        case .minutes45: 45
        case .minutes60: 60
        }
    }
}

/// Shared playback / library access for App Intents, including cold launches.
@MainActor
final class ShortcutsRuntime {
    static let shared = ShortcutsRuntime()

    private(set) weak var playback: PlaybackController?
    private(set) weak var libraryStore: LibraryStore?

    private init() {}

    func bind(playback: PlaybackController) {
        self.playback = playback
    }

    func bind(libraryStore: LibraryStore) {
        self.libraryStore = libraryStore
        MixtubeAppShortcuts.updateAppShortcutParameters()
    }

    func requirePlayback() async throws -> PlaybackController {
        try await waitUntilReady(needsLibrary: false)
        guard let playback else { throw ShortcutsError.notReady }
        return playback
    }

    func requireLibrary() async throws -> (PlaybackController, LibraryStore) {
        try await waitUntilReady(needsLibrary: true)
        guard let playback, let libraryStore else { throw ShortcutsError.notReady }
        return (playback, libraryStore)
    }

    private func waitUntilReady(needsLibrary: Bool) async throws {
        for _ in 0..<50 {
            if playback != nil, !needsLibrary || libraryStore != nil {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ShortcutsError.notReady
    }
}

/// UI requests that must wait until RootView is on screen.
@MainActor
final class ShortcutsUIBridge: ObservableObject {
    static let shared = ShortcutsUIBridge()

    @Published var searchQuery: String?
    @Published var openPlayerToken = 0
    @Published var editTitle: String?
    @Published var editTitleToken = 0

    private init() {}

    func requestSearch(_ query: String) {
        searchQuery = query
    }

    func consumeSearch() -> String? {
        let query = searchQuery
        searchQuery = nil
        return query
    }

    func requestOpenPlayer() {
        openPlayerToken += 1
    }

    func requestEditTitle(_ title: String) {
        editTitle = title
        editTitleToken += 1
    }

    func consumeEditTitle() -> String? {
        let title = editTitle
        editTitle = nil
        return title
    }
}

struct PlaylistEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Playlist")
    static var defaultQuery = PlaylistEntityQuery()

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct PlaylistEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [PlaylistEntity] {
        let all = await loadPlaylists()
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func suggestedEntities() async throws -> [PlaylistEntity] {
        await loadPlaylists()
    }

    func entities(matching string: String) async throws -> [PlaylistEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = await loadPlaylists()
        guard !needle.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(needle) }
    }

    @MainActor
    private func loadPlaylists() async -> [PlaylistEntity] {
        do {
            let (_, store) = try await ShortcutsRuntime.shared.requireLibrary()
            return Self.playablePlaylists(in: store)
        } catch {
            return []
        }
    }

    @MainActor
    static func playablePlaylists(in store: LibraryStore) -> [PlaylistEntity] {
        var items = store.playlistsInLibraryOrder()
        if let imported = store.importedPlaylist() {
            if let likedIndex = items.firstIndex(where: { $0.systemType == SystemPlaylistType.favorites }) {
                items.insert(imported, at: likedIndex + 1)
            } else {
                items.insert(imported, at: 0)
            }
        }
        let importedCount = store.offlinePlaylistTracks().count
        var playlists: [PlaylistEntity] = []
        for playlist in items {
            let count = playlist.systemType == SystemPlaylistType.imported
                ? importedCount
                : store.resolvedTrackCount(for: playlist)
            guard count > 0 else { continue }
            playlists.append(PlaylistEntity(id: playlist.playlistId, name: displayName(for: playlist)))
        }
        return playlists
    }

    @MainActor
    static func displayName(for playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites:
            L("library.liked")
        case SystemPlaylistType.watchLater:
            L("library.watch_later")
        case SystemPlaylistType.imported:
            L("import.list.title")
        default:
            playlist.name
        }
    }

    @MainActor
    static func tracks(for playlist: LibraryPlaylist, store: LibraryStore) -> [VideoItem] {
        let metaById = Dictionary(uniqueKeysWithValues: store.allMetadata().map { ($0.trackId, $0) })
        if playlist.systemType == SystemPlaylistType.imported {
            return store.offlinePlaylistTracks().map {
                store.displayItem(for: $0.asVideoItem, metaById: metaById)
            }
        }
        let live = store.liveTracksByIdentifier()
        return playlist.entries
            .sorted { $0.position < $1.position }
            .compactMap { entry -> VideoItem? in
                guard let track = store.storedTrack(for: entry, live: live) else { return nil }
                return store.displayItem(for: track.asVideoItem, metaById: metaById)
            }
    }
}

// MARK: - Playback

struct TogglePlayPauseIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play or Pause"
    static var description = IntentDescription("Play or pause the current Mixtube song.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil, !playback.queue.isEmpty else {
            throw ShortcutsError.nothingPlaying
        }
        playback.togglePlayPause()
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct PlayIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play"
    static var description = IntentDescription("Resume playback in Mixtube.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil, !playback.queue.isEmpty else {
            throw ShortcutsError.nothingPlaying
        }
        if !playback.isPlaying {
            playback.togglePlayPause()
        }
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct PauseIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Pause"
    static var description = IntentDescription("Pause Mixtube playback.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        playback.pause()
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct NextTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Next Song"
    static var description = IntentDescription("Skip to the next song in Mixtube.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard !playback.queue.isEmpty else { throw ShortcutsError.nothingPlaying }
        playback.playNext()
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct PreviousTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Previous Song"
    static var description = IntentDescription("Go to the previous song in Mixtube.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard !playback.queue.isEmpty else { throw ShortcutsError.nothingPlaying }
        playback.playPrevious()
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct ContinuePlayingIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Continue Playing"
    static var description = IntentDescription("Continue the last Mixtube queue.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil, !playback.queue.isEmpty else {
            throw ShortcutsError.nothingPlaying
        }
        if !playback.isPlaying {
            playback.togglePlayPause()
        }
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Playlist"
    static var description = IntentDescription("Play a Mixtube playlist.")
    static var openAppWhenRun = false

    @Parameter(title: "Playlist", requestDisambiguationDialog: "Which playlist?")
    var playlist: PlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$playlist)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let (playback, store) = try await ShortcutsRuntime.shared.requireLibrary()
        guard let libraryPlaylist = store.playlist(id: playlist.id) else {
            throw ShortcutsError.emptyPlaylist
        }
        let items = PlaylistEntityQuery.tracks(for: libraryPlaylist, store: store)
        guard !items.isEmpty else { throw ShortcutsError.emptyPlaylist }
        playback.playPlaylist(
            items: items,
            sourcePlaylistId: libraryPlaylist.playlistId,
            analyticsSource: "shortcuts"
        )
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct PlayHistoryIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play History"
    static var description = IntentDescription("Play songs from Mixtube History.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let (playback, store) = try await ShortcutsRuntime.shared.requireLibrary()
        let items = store.historyVideos().map { store.displayItem(for: $0) }
        guard !items.isEmpty else { throw ShortcutsError.emptyHistory }
        playback.play(items: items, startAt: 0, analyticsSource: "shortcuts_history")
        playback.publishNowPlaying()
        playback.publishPhoneWidgetSnapshot(force: true)
        return .result()
    }
}

struct GetNowPlayingIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Now Playing"
    static var description = IntentDescription("Return the current Mixtube song title and artist.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard let item = playback.nowPlaying else { throw ShortcutsError.nothingPlaying }
        let artist = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = artist.isEmpty ? item.title : "\(item.title) — \(artist)"
        return .result(value: value, dialog: IntentDialog(stringLiteral: value))
    }
}

// MARK: - Phase 2

struct SetSleepTimerIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Sleep Timer"
    static var description = IntentDescription("Start or clear the Mixtube sleep timer.")
    static var openAppWhenRun = false

    @Parameter(title: "Timer", requestDisambiguationDialog: "When should playback stop?")
    var timer: ShortcutsSleepTimer

    static var parameterSummary: some ParameterSummary {
        Summary("Set sleep timer to \(\.$timer)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        playback.setSleepTimer(minutes: timer.minutes)
        return .result()
    }
}

struct SetShuffleIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Shuffle"
    static var description = IntentDescription("Turn shuffle on or off in Mixtube.")
    static var openAppWhenRun = false

    @Parameter(
        title: "Shuffle",
        displayName: Bool.IntentDisplayName(true: "On", false: "Off")
    )
    var enabled: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Set shuffle \(\.$enabled)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        if playback.shuffleEnabled != enabled {
            _ = playback.toggleShuffle()
        }
        return .result()
    }
}

struct SetRepeatModeIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Repeat"
    static var description = IntentDescription("Set Mixtube repeat to Off, All, or One.")
    static var openAppWhenRun = false

    @Parameter(title: "Repeat", requestDisambiguationDialog: "Which repeat mode?")
    var mode: ShortcutsRepeatMode

    static var parameterSummary: some ParameterSummary {
        Summary("Set repeat to \(\.$mode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        while playback.repeatMode != mode.queueMode {
            _ = playback.cycleRepeatMode()
        }
        return .result()
    }
}

struct LikeCurrentSongIntent: AppIntent {
    static var title: LocalizedStringResource = "Like Current Song"
    static var description = IntentDescription("Add the current Mixtube song to Liked.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let (playback, store) = try await ShortcutsRuntime.shared.requireLibrary()
        guard let item = playback.nowPlaying else { throw ShortcutsError.nothingPlaying }
        if !store.isFavorite(videoId: item.videoId) {
            playback.toggleFavorite()
        }
        return .result()
    }
}

struct SetPlaybackModeIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Audio or Video"
    static var description = IntentDescription("Switch the current song between Audio and Video.")
    static var openAppWhenRun = false

    @Parameter(title: "Mode", requestDisambiguationDialog: "Audio or Video?")
    var mode: ShortcutsPlaybackMode

    static var parameterSummary: some ParameterSummary {
        Summary("Switch to \(\.$mode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil else { throw ShortcutsError.nothingPlaying }
        guard playback.canToggleAudioVideo else { throw ShortcutsError.cannotSwitchMode }
        let wantsAudio = mode == .audio
        if playback.playsAudioOnly != wantsAudio {
            playback.toggleAudioVideo()
            if playback.playsAudioOnly != wantsAudio {
                throw ShortcutsError.musicModeLimit
            }
        }
        return .result()
    }
}

// MARK: - Foreground / voice

struct OpenPlayerIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Player"
    static var description = IntentDescription("Open the Mixtube player.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil else { throw ShortcutsError.nothingPlaying }
        ShortcutsUIBridge.shared.requestOpenPlayer()
        return .result()
    }
}

struct SearchInMixtubeIntent: AppIntent {
    static var title: LocalizedStringResource = "Search"
    static var description = IntentDescription("Open Search and look up a song, artist, or video.")
    static var openAppWhenRun = true

    @Parameter(title: "Query", requestValueDialog: "What should I search for?")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Search for \(\.$query)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            text = try await $query.requestValue("What should I search for?")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { throw ShortcutsError.emptyQuery }
        ShortcutsUIBridge.shared.requestSearch(text)
        return .result()
    }
}

struct RenameCurrentSongTitleIntent: AppIntent {
    static var title: LocalizedStringResource = "Rename Current Song"
    static var description = IntentDescription("Open song info and fill in a new title.")
    static var openAppWhenRun = true

    @Parameter(title: "Title", requestValueDialog: "What should the new title be?")
    var newTitle: String

    static var parameterSummary: some ParameterSummary {
        Summary("Rename current song to \(\.$newTitle)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let playback = try await ShortcutsRuntime.shared.requirePlayback()
        guard playback.nowPlaying != nil else { throw ShortcutsError.nothingPlaying }
        var text = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            text = try await $newTitle.requestValue("What should the new title be?")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { throw ShortcutsError.emptyTitle }
        ShortcutsUIBridge.shared.requestEditTitle(text)
        return .result()
    }
}

struct MixtubeAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TogglePlayPauseIntent(),
            phrases: [
                "Play or pause \(.applicationName)",
                "Pause \(.applicationName)",
            ],
            shortTitle: "Play or Pause",
            systemImageName: "playpause.fill"
        )
        AppShortcut(
            intent: NextTrackIntent(),
            phrases: [
                "Next song in \(.applicationName)",
            ],
            shortTitle: "Next Song",
            systemImageName: "forward.fill"
        )
        AppShortcut(
            intent: PreviousTrackIntent(),
            phrases: [
                "Previous song in \(.applicationName)",
            ],
            shortTitle: "Previous Song",
            systemImageName: "backward.fill"
        )
        AppShortcut(
            intent: ContinuePlayingIntent(),
            phrases: [
                "Continue playing \(.applicationName)",
            ],
            shortTitle: "Continue Playing",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                "Play a playlist in \(.applicationName)",
            ],
            shortTitle: "Play Playlist",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: PlayHistoryIntent(),
            phrases: [
                "Play history in \(.applicationName)",
            ],
            shortTitle: "Play History",
            systemImageName: "clock"
        )
        AppShortcut(
            intent: OpenPlayerIntent(),
            phrases: [
                "Open the player in \(.applicationName)",
            ],
            shortTitle: "Open Player",
            systemImageName: "play.rectangle"
        )
        AppShortcut(
            intent: GetNowPlayingIntent(),
            phrases: [
                "What's playing in \(.applicationName)",
            ],
            shortTitle: "Now Playing",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: SearchInMixtubeIntent(),
            phrases: [
                "Search in \(.applicationName)",
            ],
            shortTitle: "Search",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: RenameCurrentSongTitleIntent(),
            phrases: [
                "Rename the current song in \(.applicationName)",
            ],
            shortTitle: "Rename Song",
            systemImageName: "pencil"
        )
    }
}
