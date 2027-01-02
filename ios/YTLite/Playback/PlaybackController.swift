import Foundation
import AVFoundation
import Combine
import MediaPlayer
import UIKit

/// Music mode (Audio) is a VIP feature. Each account may play 3 songs in it for free.
@MainActor
final class MusicModeQuota: ObservableObject {
    static let shared = MusicModeQuota()
    static let freeSongLimit = 3

    /// Bumped when music mode is refused so the VIP page can be shown.
    @Published private(set) var vipPromptToken = 0

    private var ownerKey = OwnerKeyStore.stableGuestOwnerKey
    private var usedSongIDs: [String] = []
    /// Automatic song changes prompt once after the free songs are used.
    private var promptedAfterQuota = false

    private init() {
        #if DEBUG
        // Debug cold starts get the full free allowance again.
        resetStoredCounts()
        #endif
        reload()
    }

    func setOwnerKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ownerKey else { return }
        ownerKey = trimmed
        promptedAfterQuota = false
        reload()
    }

    func allows(_ videoId: String) -> Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        if VipStore.shared.isVipActive { return true }
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }
        if usedSongIDs.contains(id) { return true }
        return usedSongIDs.count < Self.freeSongLimit
        #endif
    }

    /// Count a song that is playing in music mode. Replaying a counted song stays free.
    func record(_ videoId: String) {
        #if targetEnvironment(macCatalyst)
        return
        #else
        guard !VipStore.shared.isVipActive else { return }
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !usedSongIDs.contains(id) else { return }
        guard usedSongIDs.count < Self.freeSongLimit else { return }
        usedSongIDs.append(id)
        UserDefaults.standard.set(usedSongIDs, forKey: storageKey)
        #endif
    }

    func noteBlocked(userInitiated: Bool) {
        if userInitiated || !promptedAfterQuota {
            promptedAfterQuota = true
            vipPromptToken &+= 1
        }
    }

    func noteMusicModeTurnedOff() {
        promptedAfterQuota = false
    }

    private var storageKey: String {
        "music_mode.free_song_ids.\(ownerKey)"
    }

    #if DEBUG
    private func resetStoredCounts() {
        let defaults = UserDefaults.standard
        let prefix = "music_mode.free_song_ids."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
        usedSongIDs = []
        promptedAfterQuota = false
    }
    #endif

    private func reload() {
        let stored = UserDefaults.standard.stringArray(forKey: storageKey) ?? []
        var unique: [String] = []
        for id in stored where !id.isEmpty && !unique.contains(id) {
            unique.append(id)
            if unique.count == Self.freeSongLimit { break }
        }
        usedSongIDs = unique
    }
}

@MainActor
final class PlaybackController: ObservableObject {
    @Published private(set) var nowPlaying: NowPlayingItem? {
        didSet {
            guard nowPlaying?.videoId != oldValue?.videoId, let item = nowPlaying else { return }
            YTLiteAccessibility.announce(Lf("a11y.announce.now_playing", item.title))
        }
    }
    @Published private(set) var queue: [VideoItem] = [] {
        didSet { refreshQueuePresentationToken(from: oldValue) }
    }
    @Published private(set) var queueIndex: Int = 0
    /// Changes when queue membership, order, or displayed titles change. Buffering does not.
    private(set) var queuePresentationToken: Int = 0
    /// Playlist that loaded the current queue (Android `sourcePlaylistId`); nil for ad-hoc queues.
    @Published private(set) var sourcePlaylistId: String?
    @Published private(set) var shuffleEnabled: Bool = true
    @Published private(set) var repeatMode: QueueRepeatMode = .all
    @Published private(set) var isPlaying: Bool = false
    @Published var playbackSpeed: Float = 1.0 {
        didSet {
            applySpeed()
            UserDefaults.standard.set(playbackSpeed, forKey: Self.speedKey)
            updateNowPlayingInfo()
        }
    }
    /// When true, advance to the next queue item after resolve / stream failure.
    @Published var autoSkipOnFailure: Bool = true {
        didSet {
            UserDefaults.standard.set(autoSkipOnFailure, forKey: Self.autoSkipOnFailureKey)
        }
    }
    /// When true, the restored last song starts at 0. Default on.
    @Published var startLastSongFromBeginning: Bool = true {
        didSet {
            UserDefaults.standard.set(startLastSongFromBeginning, forKey: Self.startLastSongFromBeginningKey)
            applyRestoredStartPreference()
        }
    }
    /// Progress clock lives here so list tabs observing `PlaybackController` are not
    /// invalidated every 0.5s. Inject `progress` as its own `environmentObject`.
    let progress = PlaybackProgressModel()

    @Published private(set) var isBuffering: Bool = false {
        didSet {
            guard isBuffering != oldValue else { return }
            noteSpinnerFlagChanged()
        }
    }
    @Published var lastError: String? {
        didSet {
            guard let lastError, lastError != oldValue else { return }
            YTLiteAccessibility.announce(lastError)
        }
    }
    /// True when resolve failed because catalog asked for a signed-in session.
    @Published private(set) var needsLoginForPlayback: Bool = false
    /// Short reason shown after a resolve failure or an automatic skip.
    @Published var playbackNotice: String?
    @Published private(set) var isFavorite: Bool = false
    /// Local Not interested (Android player dislike) — mutually exclusive with Like.
    @Published private(set) var isDisliked: Bool = false
    @Published private(set) var isChannelSubscribed: Bool = false
    @Published private(set) var captionTracks: [CaptionTrack] = []
    /// HLS live quality ladder (empty for progressive / non-HLS).
    @Published private(set) var hlsVariants: [HLSVariant] = []
    /// `nil` = Auto (master playlist). Otherwise a variant id from `hlsVariants`.
    @Published private(set) var selectedHLSVariantID: String?
    @Published private(set) var isLoadingHLSVariants: Bool = false
    @Published private(set) var hlsVariantsLoadFailed: Bool = false
    /// Wall-clock end for session sleep timer; nil when inactive.
    @Published private(set) var sleepTimerEndsAt: Date?
    /// Preset minutes that started the current timer (`nil` = Off).
    @Published private(set) var sleepTimerMinutes: Int?

    /// Preset / custom EQ (VOD only — disabled for live HLS).
    let equalizerStore = PlaybackEqualizerStore()

    static let speedOptions: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 5, 8]
    private static let speedKey = "playback_speed"
    private static let playerVolumeKey = "playback_player_volume"
    private static let autoSkipOnFailureKey = "playback_auto_skip_on_failure"
    private static let startLastSongFromBeginningKey = "playback_start_last_song_from_beginning"
    private static let prefersAudioKey = "playback_prefers_audio"

    /// App-relative AVPlayer volume 0…1 (Watch remote + local). Multiplies with system output volume.
    @Published private(set) var playerVolume: Float = 1.0
    /// The detail overlay can switch the cover. It does not depend on itag 141/140/139.
    @Published private(set) var canToggleAudioVideo = false
    /// True while the surface shows the cover instead of the video. The open stream stays the same.
    @Published private(set) var playsAudioOnly = false
    /// Last Audio/Video choice. Restored on the next launch and applied to every track.
    @Published private(set) var prefersAudio = false
    private var resolvedFormats: [StreamFormat] = []
    private var resolvedHLSManifestURL: URL?
    /// Position to restore if an audio open ends before the song has actually played.
    private var audioResumePosition: Double = 0
    /// Seek applied only after the audio item reports a real duration.
    private var pendingAudioSeek: Double?
    /// Resume position applied only after the item is ready. Seeking earlier leaves AVPlayer waiting.
    private var pendingStartSeek: Double?
    /// Immediate end notifications while the audio container duration is still wrong.
    private var spuriousAudioEndCount = 0
    /// Which 141/140/139 candidate is open. The next one is tried before giving up.
    private var audioCandidateIndex = 0
    /// Adaptive audio URLs often refuse everything past the first minute. The muxed file is then
    /// served through the audio loader so the cover stays up and the song can still be seeked.
    private var audioFedFromMuxed = false
    /// Kept alive for the current audio item. AVAssetResourceLoader does not retain its delegate.
    private var audioLoader: AudioResourceLoader?
    /// Invisible layer so removing the on-screen video surface does not pause audio mode.
    private var audioSurfaceAnchor: AudioSurfaceAnchor?
    /// One resume after the visible layer is removed, per item. End-of-track must not restart.
    private var audioLayerResumeItemID: ObjectIdentifier?
    /// Bumped on every item swap so a stale audio restart cannot seek the next item.
    private var audioRecoveryGeneration = 0

    /// Forwards to `progress` without publishing on this object.
    var positionSeconds: Double {
        get { progress.positionSeconds }
        set { progress.setPosition(newValue) }
    }

    var durationSeconds: Double {
        get { progress.durationSeconds }
        set { progress.setDuration(newValue) }
    }

    private(set) var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var resolveTask: Task<Void, Never>?
    private var hlsVariantsTask: Task<Void, Never>?
    private var nextPrepareScheduleTask: Task<Void, Never>?
    /// Next id already handed to the resolver. A later ready callback must not cancel that work.
    private var scheduledNextPrepareVideoId: String?
    private var nearEndPrepareVerifiedVideoId: String?
    private var lastNearEndPrepareCheckAt: Date?
    private var currentHLSMasterURL: URL?
    /// True when the current AVPlayer item came from `PlaybackPreparer` (one-shot retry on fail).
    private var playingFromPrepare = false
    /// Prevents infinite prepare→fail→resolve loops.
    private var preparePlaybackRetryUsed = false
    /// One-shot re-resolve when googlevideo open times out (-1001) on cold/non-prepare play.
    private var streamTimeoutReresolveUsed = false
    /// One-shot re-resolve when AVPlayer opens but fails to decode/play (non-timeout).
    private var streamOpenReresolveUsed = false
    /// Resolved duration from the latest successful resolve (for history on first audible frame).
    private var pendingResolvedDurationSeconds: Int = 0
    /// Prevents duplicate successful-play bookkeeping for the same queue item.
    private var successfulPlaybackRecordedVideoId: String?
    /// Active listen used for local play / complete / skip totals.
    private var listenStatsVideoId: String?
    private var listenStatsTickAt: Date?
    private var listenStatsListenedMs: Int64 = 0
    private var listenStatsMaxPosition: Double = 0
    private var listenStatsSourceKind: String = ImportSourceKind.youtube.rawValue
    /// Product analytics: where the current play request came from.
    private var analyticsPlaySource: String = "unknown"
    private var analyticsResolveStartedAt: CFAbsoluteTime?
    /// Probe-only: when current stream open began / which URL is loading.
    private var probeStreamStartedAt: CFAbsoluteTime?
    private var probeStreamURL: URL?
    private var probeStreamSource: String = "cold"
    private var sleepTimerCancellable: AnyCancellable?
    /// Pre-shuffle queue snapshot (Android `originalOrder`).
    private var originalOrder: [VideoItem]?
    /// Saved `PersistedQueueItem` maps — position-only session writes skip remapping 1000+ rows.
    private var savedPersistedQueueIds: [String] = []
    private var savedPersistedItems: [PersistedQueueItem] = []
    private var savedPersistedOriginalIds: [String] = []
    private var savedPersistedOriginal: [PersistedQueueItem]?
    /// Skips rewriting the queue file when membership and order are unchanged.
    private var lastSnapshotSignature: SessionSnapshotSignature?
    /// Seek target after cold-start restore + resolve.
    private var pendingSeekSeconds: Double = 0
    /// Restored queue is waiting for the first play. Position writes keep the saved resume point.
    private var restoredSessionPendingFirstPlay = false
    private var restoredSessionPositionSeconds: Double = 0
    #if !targetEnvironment(macCatalyst)
    /// Restored session has no player. The next play drops prepare/prime and resolves again.
    private var coldStartNeedsFreshResolve = false
    /// That play stays on the restored song if the resume seek fails before any audio.
    private var coldStartHoldSong = false
    #endif
    /// While true, time-observer must not overwrite `positionSeconds` with stale `currentTime`.
    private var isSeekInProgress = false
    /// Observe-only: this play began with no AVPlayer (cold restore). Does not affect playback.
    private var spinnerProbeCold = false
    /// Observe-only snapshot if the spinner is still up after the item should have started.
    private var spinnerWatchTask: Task<Void, Never>?
    /// Bumps on each `seek(to:)` so superseded completion handlers are ignored.
    private var seekGeneration: Int = 0
    /// Bumps on each `playCurrentQueueItem` so stale resolve callbacks cannot mutate UI.
    private var resolveGeneration: Int = 0
    private var artworkImage: UIImage?
    private var artworkVideoId: String?
    /// Thumbnail URL that produced `artworkImage` — reload when resolve swaps the URL.
    private var artworkSourceURL: URL?
    private var artworkTask: Task<Void, Never>?
    private var artworkGeneration: Int = 0
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var secondaryAudioHintObserver: NSObjectProtocol?
    private var fullScreenAdDismissObserver: NSObjectProtocol?
    private var fullScreenAdPresentObserver: NSObjectProtocol?
    private var fullScreenAdKeepaliveCancellable: AnyCancellable?
    /// True only while our muted full-screen ad hold is active (mixWithOthers).
    private var isFullScreenAdAudioHold = false
    /// Resume after interruption only if we were playing when interrupted.
    private var resumeAfterInterruption = false
    /// `intentionalPlayGeneration` when the current interruption began.
    private var interruptionPlayGeneration = 0
    /// Resume after another app's audio ends (secondary-audio silence hint).
    private var resumeAfterSecondaryAudioSilence = false
    /// Confirms a system pause (other app took audio) before flipping the widget.
    private var externalPauseSyncTask: Task<Void, Never>?
    /// One resume attempt per pause streak, so an app switch does not loop setActive.
    private var didAttemptBackgroundResume = false
    #if targetEnvironment(macCatalyst)
    private var macTerminationDisabled = false
    #endif
    /// Rechecks after backgrounding, once the other app has had time to start.
    private var otherAppYieldTask: Task<Void, Never>?
    /// Defers releasing the session until an interruption is clearly sustained.
    private var interruptionYieldTask: Task<Void, Never>?
    /// `setActive(false)` can post interruption `.ended` immediately. Ignore that echo.
    private var suppressInterruptionResumeUntil: Date?
    /// First moment `isOtherAudioPlaying` stayed true while we were backgrounded.
    private var otherAudioPlayingSince: Date?
    /// Ignore other-app audio briefly after the user explicitly starts playback.
    private var ignoreOtherAudioUntil: Date?
    /// Bumped when we explicitly ask AVPlayer to play, so a brief `.paused` is ignored.
    private var intentionalPlayGeneration: Int = 0
    /// Avoid spamming WidgetKit reloads on every elapsed tick.
    private var lastPhoneWidgetSignature: String?
    /// Lock screen elapsed time is written about once a second, not every progress tick.
    private var lastNowPlayingElapsedWrite: Date = .distantPast
    /// Playback position is stored on its own, separate from the full queue snapshot.
    private var lastPositionPersistAt: Date = .distantPast
    /// Keeps Lock Screen / Home Screen widget aligned with `nowPlaying` + `isPlaying`.
    private var playbackSurfaceSyncCancellables = Set<AnyCancellable>()
    /// Throttle History progress writes (Android ticks every 1s; SwiftData is coarser).
    private var lastHistoryProgressPersistAt: Date = .distantPast
    private var lastHistoryProgressVideoId: String?
    /// Progressive URL open for the song that is playing, so a local save can reuse it.
    private struct PlaybackStoreContext {
        let videoId: String
        let streamURL: URL
        let itag: Int
        let mimeType: String
    }
    private var playbackStoreContext: PlaybackStoreContext?
    /// Set once the current song has passed the save threshold, or is already a local file.
    private var playbackStoreThresholdMet = false
    /// How many songs in a row failed with `consecutiveAutoSkipError`.
    private var consecutiveAutoSkipFailures = 0
    /// Error kind of the current auto-skip streak. A different kind starts over.
    private var consecutiveAutoSkipError: String?
    /// User-visible resolve failures per video. The second one skips.
    private var resolveFailureCounts: [String: Int] = [:]
    /// Login-required failure happened; ask after the song now playing finishes.
    private var loginPromptAfterSongEnds = false
    /// Song ended and the queue is held until the login prompt is dismissed.
    private var loginPromptPausedQueue = false
    private var loginRequiredVideoId: String?
    private var playbackNoticeTask: Task<Void, Never>?

    var hasNextInQueue: Bool {
        if queueIndex + 1 < queue.count { return true }
        return repeatMode == .all && !queue.isEmpty
    }

    var hasPreviousInQueue: Bool {
        if queueIndex > 0 { return true }
        return repeatMode == .all && !queue.isEmpty
    }

    /// True when the current item is playing via HLS (live quality menu eligible).
    var isPlayingHLS: Bool {
        currentHLSMasterURL != nil
    }

    var selectedHLSQualityLabel: String {
        if let id = selectedHLSVariantID,
           let variant = hlsVariants.first(where: { $0.id == id })
        {
            return variant.displayLabel
        }
        return L("player.quality.auto")
    }

    var sleepTimerRemaining: TimeInterval? {
        guard let sleepTimerEndsAt else { return nil }
        _ = progress.sleepTimerTick
        return max(0, sleepTimerEndsAt.timeIntervalSinceNow)
    }

    weak var libraryStore: LibraryStore? {
        didSet {
            // Session restore runs in init before the store is injected — enrich once it arrives.
            enrichRestoredPlaybackFromLibrary()
            bindLibraryPlaylistRemovalSync()
        }
    }
    var onPlaybackStarted: ((NowPlayingItem) -> Void)?

    /// True when `nowPlaying` was restored but AVPlayer has not loaded a stream yet.
    var needsStreamResume: Bool { nowPlaying != nil && player == nil && !isBuffering }

    private func refreshQueuePresentationToken(from previous: [VideoItem]) {
        if previous.count != queue.count {
            queuePresentationToken &+= 1
            return
        }
        for (old, new) in zip(previous, queue) {
            if old.videoId != new.videoId
                || old.title != new.title
                || old.channelName != new.channelName
                || old.thumbnailURL != new.thumbnailURL
                || old.durationText != new.durationText
            {
                queuePresentationToken &+= 1
                return
            }
        }
    }

    /// Snapshot for AppDebugKit `/state` (DEBUG regression).
    func debugStateSnapshot() -> [String: Any] {
        let next = nextPrepareQueueItem()
        let nextId = next?.videoId
        let prepareReady: Bool = {
            guard let nextId else { return false }
            return PlaybackPreparer.shared.peekReady(videoId: nextId) != nil
        }()
        return [
            "videoId": nowPlaying?.videoId as Any,
            "title": nowPlaying?.title as Any,
            "isPlaying": isPlaying,
            "isBuffering": isBuffering,
            "queueCount": queue.count,
            "queueIndex": queueIndex,
            "repeatMode": repeatMode.rawValue,
            "shuffle": shuffleEnabled,
            "lastError": lastError as Any,
            "queueVideoIds": queue.map(\.videoId),
            "nextPrepareVideoId": nextId as Any,
            "primeReadyVideoId": NextTrackPrimer.shared.readyVideoId as Any,
            "prepareReady": prepareReady,
            "streamReady": player?.currentItem?.status == .readyToPlay,
        ]
    }

    init() {
        PlaybackNetworkReachability.prepare()
        let stored = UserDefaults.standard.object(forKey: Self.speedKey) as? Float
        if let stored, Self.speedOptions.contains(stored) {
            playbackSpeed = stored
        }
        if let storedVolume = UserDefaults.standard.object(forKey: Self.playerVolumeKey) as? Float {
            playerVolume = min(max(storedVolume, 0), 1)
        }
        if UserDefaults.standard.object(forKey: Self.autoSkipOnFailureKey) != nil {
            autoSkipOnFailure = UserDefaults.standard.bool(forKey: Self.autoSkipOnFailureKey)
        }
        if UserDefaults.standard.object(forKey: Self.startLastSongFromBeginningKey) != nil {
            startLastSongFromBeginning = UserDefaults.standard.bool(forKey: Self.startLastSongFromBeginningKey)
        }
        if UserDefaults.standard.object(forKey: Self.prefersAudioKey) != nil {
            prefersAudio = UserDefaults.standard.bool(forKey: Self.prefersAudioKey)
        }
        activatePlaybackAudioSession()
        configureAudioInterruptions()
        configureFullScreenAdObservers()
        configureRemoteCommands()
        restoreSession()
        refreshRemoteCommandEnabled()
        installPlaybackSurfaceSync()
    }

    /// Song or play/pause changes. `@Published` emits in `willSet`, so the push
    /// waits until the new value is stored. Covers phone, Watch, widget, and
    /// lock-screen commands — whoever started the change.
    private func installPlaybackSurfaceSync() {
        let song = $nowPlaying
            .map { item -> String in
                guard let item else { return "|" }
                return "\(item.videoId)|\(item.title)|\(item.channelName)|\(item.thumbnailURL?.absoluteString ?? "")"
            }
            .removeDuplicates()
            .dropFirst()
            .map { _ in () }
        let playing = $isPlaying
            .removeDuplicates()
            .dropFirst()
            .map { _ in () }
        Publishers.Merge(song, playing)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.pushPlaybackSurfaces()
                }
            }
            .store(in: &playbackSurfaceSyncCancellables)
    }

    /// Lock screen / Control Center, Home Screen widget, and Watch.
    private func pushPlaybackSurfaces() {
        updateNowPlayingInfo()
        publishPhoneWidgetSnapshot(force: true)
    }

    /// Entered playback: claim the session, then push the playing state.
    private func syncPlayingState() {
        activatePlaybackAudioSession(allowMixWithOthers: isFullScreenAdAudioHold)
        updateMacAutomaticTermination()
        pushPlaybackSurfaces()
    }

    /// Entered pause: push the paused state, then release the session.
    /// Now Playing is ignored once the session is inactive, so the push comes first.
    private func syncPausedState() {
        updateMacAutomaticTermination()
        pushPlaybackSurfaces()
        deactivatePlaybackAudioSession()
    }

    /// While music is playing, macOS must not quit this windowless app on its own.
    /// The Swift API is hidden from Catalyst, but the Mac process still implements it.
    private func updateMacAutomaticTermination() {
        #if targetEnvironment(macCatalyst)
        let process = ProcessInfo.processInfo as NSObject
        let disable = NSSelectorFromString("disableAutomaticTermination:")
        let enable = NSSelectorFromString("enableAutomaticTermination:")
        guard process.responds(to: disable), process.responds(to: enable) else { return }
        let reason = "MixtubePlayback"
        if isPlaying, !macTerminationDisabled {
            process.perform(disable, with: reason)
            macTerminationDisabled = true
        } else if !isPlaying, macTerminationDisabled {
            process.perform(enable, with: reason)
            macTerminationDisabled = false
        }
        #endif
    }

    func play(items: [VideoItem], startAt index: Int = 0, sourcePlaylistId: String? = nil, analyticsSource: String = "unknown") {
        guard !items.isEmpty else { return }
        let start = index.clamped(to: 0...(items.count - 1))
        let selectedItem = items[start]

        // Opening the currently loaded video must not rebuild its queue, re-resolve
        // the stream, or reset progress. Only resume it when it is paused.
        if nowPlaying?.videoId == selectedItem.videoId {
            resumeCurrentPlaybackIfNeeded()
            return
        }

        analyticsPlaySource = analyticsSource
        resetAutoSkipStreak()
        self.sourcePlaylistId = sourcePlaylistId
        originalOrder = items
        PlaybackPreparer.shared.clear()
        cancelScheduledNextPrepare()
        if shuffleEnabled {
            // In-place remove + shuffle — avoids `enumerated().filter` temp arrays on 1000+ queues.
            var rest = items
            let current = rest.remove(at: start)
            rest.shuffle()
            queue = [current] + rest
            queueIndex = 0
        } else {
            queue = items
            queueIndex = start
        }
        pendingSeekSeconds = 0
        playCurrentQueueItem()
        persistSession(immediate: true)
    }

    /// Start a library playlist from the player. If the first song is already loaded,
    /// keep that playback and still replace Up Next with this playlist.
    func playPlaylist(
        items: [VideoItem],
        sourcePlaylistId: String,
        analyticsSource: String = "player_playlist"
    ) {
        guard !items.isEmpty else { return }
        if nowPlaying?.videoId == items[0].videoId {
            analyticsPlaySource = analyticsSource
            self.sourcePlaylistId = sourcePlaylistId
            originalOrder = items
            if shuffleEnabled {
                var rest = items
                let current = rest.remove(at: 0)
                rest.shuffle()
                queue = [current] + rest
                queueIndex = 0
            } else {
                queue = items
                queueIndex = 0
            }
            persistSession(immediate: true)
            resumeCurrentPlaybackIfNeeded()
            return
        }
        play(
            items: items,
            startAt: 0,
            sourcePlaylistId: sourcePlaylistId,
            analyticsSource: analyticsSource
        )
    }

    /// Consume a song queued by tapping the daily listen notification.
    func consumePendingDailyListenIfNeeded() {
        guard let item = PendingDailyListenPlayback.consume() else { return }
        AppAnalytics.dailyListenTap()
        // Prefer the full library list so Up next stays useful after the jump.
        if let store = libraryStore {
            let songs = store.successfullyPlayedSongs()
            if let index = songs.firstIndex(where: { $0.videoId == item.videoId }) {
                play(items: songs, startAt: index, analyticsSource: "notification")
                return
            }
        }
        play(items: [item], startAt: 0, analyticsSource: "notification")
    }

    /// Jump within the existing Up next queue without rebuilding or reshuffling the list.
    func playQueueIndex(_ index: Int) {
        guard !queue.isEmpty else { return }
        let target = index.clamped(to: 0...(queue.count - 1))
        let item = queue[target]
        if nowPlaying?.videoId == item.videoId, queueIndex == target {
            resumeCurrentPlaybackIfNeeded()
            return
        }
        let fromId = nowPlaying?.videoId ?? ""
        AppAnalytics.playSkip(fromId: fromId, toId: item.videoId, reason: "queue")
        resetAutoSkipStreak()
        analyticsPlaySource = "queue"
        queueIndex = target
        pendingSeekSeconds = 0
        playCurrentQueueItem()
        persistSession(immediate: true)
    }

    /// Play the queue row the user tapped. The row is identified by video id because
    /// shuffle and later appends move items while reused list cells can still hold
    /// the offset from before that reorder.
    func playQueueVideoId(_ videoId: String) {
        guard !videoId.isEmpty,
              let index = queue.firstIndex(where: { $0.videoId == videoId })
        else { return }
        playQueueIndex(index)
    }

    private func resumeCurrentPlaybackIfNeeded() {
        guard !isPlaying else { return }
        // An in-flight resolve starts playback when it completes.
        guard !isBuffering else { return }
        if lastError != nil || player == nil || player?.currentItem == nil {
            guard nowPlaying != nil, !queue.isEmpty else { return }
            playCurrentQueueItem()
        } else {
            noteIntentionalPlay()
            isPlaying = true
            syncPlayingState()
            resumePlayback()
            persistSession(immediate: true)
        }
    }

    func playSearchItem(_ item: SearchVideoItem) {
        play(items: [item], startAt: 0, analyticsSource: "search")
    }

    /// Manual skip — advances even in Repeat One (Android detail `skipToNext`).
    func playNext(reason: String = "next") {
        guard !queue.isEmpty else { return }
        let fromId = nowPlaying?.videoId ?? ""
        if reason != "auto_fail" {
            resetAutoSkipStreak()
        }
        if queueIndex + 1 < queue.count {
            queueIndex += 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: reason)
            if reason != "auto_fail" {
                analyticsPlaySource = "queue"
            }
            pendingSeekSeconds = 0
            playCurrentQueueItem()
            return
        }
        // Automatic skips stop on the last song. Manual next can still loop.
        if repeatMode == .all, reason != "auto_fail" {
            queueIndex = 0
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: reason)
            if reason != "auto_fail" {
                analyticsPlaySource = "queue"
            }
            pendingSeekSeconds = 0
            playCurrentQueueItem()
        }
    }

    /// Auto-advance after a terminal play failure. Cancels any in-flight resolve first.
    /// Stops on the last song, and after three songs fail with the same error.
    @discardableResult
    private func tryAutoSkipOnFailure(failedVideoId: String?, errorKind: String) -> Bool {
        guard autoSkipOnFailure else { return false }
        guard queueIndex + 1 < queue.count else { return false }

        let kind = errorKind.isEmpty ? "playback_failed" : errorKind
        if consecutiveAutoSkipError == kind {
            consecutiveAutoSkipFailures += 1
        } else {
            consecutiveAutoSkipError = kind
            consecutiveAutoSkipFailures = 1
        }
        if consecutiveAutoSkipFailures >= 3 {
            PlayProbe.log(
                "play.auto_skip_on_fail.halt",
                videoId: failedVideoId,
                "streak=\(consecutiveAutoSkipFailures) kind=\(kind) queue=\(queue.count)"
            )
            return false
        }

        // Drop the failed track's resolve / prepare work before starting the next item.
        resolveTask?.cancel()
        resolveTask = nil
        hlsVariantsTask?.cancel()
        hlsVariantsTask = nil
        cancelScheduledNextPrepare()
        if let failedVideoId, !failedVideoId.isEmpty {
            PlaybackPreparer.shared.invalidate(videoId: failedVideoId)
            NextTrackPrimer.shared.invalidate(videoId: failedVideoId)
        }

        PlayProbe.log(
            "play.auto_skip_on_fail",
            videoId: failedVideoId,
            "streak=\(consecutiveAutoSkipFailures) kind=\(kind)"
        )
        lastError = nil
        needsLoginForPlayback = false
        analyticsPlaySource = "auto_skip_on_fail"
        finalizeListenStats(completed: false, skipped: false)
        playNext(reason: "auto_fail")
        return true
    }

    /// A song that needs sign-in should not cover a song that can play.
    /// Skip to the next one, then offer sign-in after that song ends.
    private func noteLoginRequiredFailure(videoId: String) {
        loginRequiredVideoId = videoId
        let reason = lastError ?? L("player.sign_in_to_play")
        if autoSkipOnFailure, hasNextInQueue {
            loginPromptAfterSongEnds = true
            showPlaybackNotice(reason)
            if tryAutoSkipOnFailure(failedVideoId: videoId, errorKind: "login_required") {
                return
            }
            loginPromptAfterSongEnds = false
        }
        needsLoginForPlayback = true
        showPlaybackNotice(reason)
        syncPausedState()
        refreshRemoteCommandEnabled()
    }

    func dismissPlaybackLoginPrompt() {
        if needsLoginForPlayback {
            AppAnalytics.playbackLoginDismiss()
        }
        needsLoginForPlayback = false
        let resume = loginPromptPausedQueue
        loginPromptPausedQueue = false
        loginPromptAfterSongEnds = false
        guard resume else { return }
        advanceAfterPlaybackEnded()
    }

    /// After Google sign-in, replay the track that asked for an account.
    func retryPlaybackAfterLogin() {
        needsLoginForPlayback = false
        loginPromptPausedQueue = false
        loginPromptAfterSongEnds = false
        if let videoId = loginRequiredVideoId,
           let index = queue.firstIndex(where: { $0.videoId == videoId }) {
            loginRequiredVideoId = nil
            resolveFailureCounts[videoId] = nil
            playQueueIndex(index)
            return
        }
        retryCurrentAfterAuth()
    }

    private func showPlaybackNotice(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playbackNotice = trimmed
        playbackNoticeTask?.cancel()
        playbackNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            if playbackNotice == trimmed {
                playbackNotice = nil
            }
        }
    }

    /// Manual skip to the previous queue item (does not restart the current track).
    func playPrevious() {
        guard !queue.isEmpty else { return }
        resetAutoSkipStreak()
        let fromId = nowPlaying?.videoId ?? ""
        if queueIndex > 0 {
            queueIndex -= 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: "previous")
            analyticsPlaySource = "queue"
            pendingSeekSeconds = 0
            playCurrentQueueItem()
            return
        }
        if repeatMode == .all {
            queueIndex = queue.count - 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: "previous")
            analyticsPlaySource = "queue"
            pendingSeekSeconds = 0
            playCurrentQueueItem()
        }
    }

    @discardableResult
    func toggleShuffle() -> Bool {
        let previousPrepareTargetId = nextPrepareQueueItem()?.videoId
        shuffleEnabled.toggle()
        if shuffleEnabled {
            originalOrder = originalOrder ?? queue
            let currentId = nowPlaying?.videoId
                ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].videoId : nil)
            let current = currentId.flatMap { id in queue.first { $0.videoId == id } }
            let tail = queue.filter { $0.videoId != current?.videoId }.shuffled()
            queue = [current].compactMap { $0 } + tail
            queueIndex = 0
        } else {
            let restored = originalOrder ?? queue
            let currentId = nowPlaying?.videoId
                ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].videoId : nil)
            queue = restored
            if let currentId, let idx = restored.firstIndex(where: { $0.videoId == currentId }) {
                queueIndex = idx
            } else {
                queueIndex = queueIndex.clamped(to: 0...max(0, restored.count - 1))
            }
        }
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
        rescheduleNextTrackPreparation(previousTargetId: previousPrepareTargetId)
        return shuffleEnabled
    }

    @discardableResult
    func cycleRepeatMode() -> QueueRepeatMode {
        let previousPrepareTargetId = nextPrepareQueueItem()?.videoId
        repeatMode.cycle()
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
        rescheduleNextTrackPreparation(previousTargetId: previousPrepareTargetId)
        return repeatMode
    }

    func toggleFavorite() {
        guard let item = nowPlaying, let store = libraryStore else { return }
        let video = VideoItem(
            videoId: item.videoId,
            title: item.title,
            channelName: item.channelName,
            thumbnailURL: item.thumbnailURL
        )
        if store.isFavorite(videoId: item.videoId) {
            store.toggleFavorite(item: video)
        } else {
            store.toggleFavorite(item: video)
            if store.isNotInterested(videoId: item.videoId) {
                store.removeNotInterested(videoId: item.videoId)
            }
        }
        refreshFavoriteState()
    }

    /// Android `toggleDislike` — local Not interested; clears Like when enabling.
    func toggleDislike() {
        guard let item = nowPlaying, let store = libraryStore else { return }
        if store.isNotInterested(videoId: item.videoId) {
            store.removeNotInterested(videoId: item.videoId)
        } else {
            _ = store.toggleNotInterested(videoId: item.videoId)
            if store.isFavorite(videoId: item.videoId) {
                store.toggleFavorite(
                    item: VideoItem(
                        videoId: item.videoId,
                        title: item.title,
                        channelName: item.channelName,
                        thumbnailURL: item.thumbnailURL
                    )
                )
            }
        }
        refreshFavoriteState()
    }

    /// Insert after the currently playing item (Android "Play next").
    func insertNext(_ item: VideoItem) {
        if queue.isEmpty {
            play(items: [item], startAt: 0)
            return
        }
        let previousNextId = nextPrepareQueueItem()?.videoId
        let insertAt = min(queueIndex + 1, queue.count)
        if let existing = queue.firstIndex(where: { $0.videoId == item.videoId }) {
            guard existing != queueIndex else { return }
            var next = queue
            next.remove(at: existing)
            let adjusted = existing < insertAt ? insertAt - 1 : insertAt
            next.insert(item, at: min(adjusted, next.count))
            if existing < queueIndex { queueIndex -= 1 }
            queue = next
            syncOriginalOrderInsert(item, near: insertAt)
            persistSession(immediate: true)
            resolveInsertedNextTrack(previousNextId: previousNextId)
            return
        }
        queue.insert(item, at: insertAt)
        syncOriginalOrderInsert(item, near: insertAt)
        persistSession(immediate: true)
        resolveInsertedNextTrack(previousNextId: previousNextId)
    }

    /// Insert a block immediately after the current track, keeping the given order.
    func insertNext(_ items: [VideoItem]) {
        guard !items.isEmpty else { return }
        if queue.isEmpty {
            play(items: items, startAt: 0)
            return
        }
        let previousNextId = nextPrepareQueueItem()?.videoId
        guard queue.indices.contains(queueIndex) else { return }
        let currentId = queue[queueIndex].videoId
        var seen: Set<String> = [currentId]
        var block: [VideoItem] = []
        block.reserveCapacity(items.count)
        for item in items where seen.insert(item.videoId).inserted {
            block.append(item)
        }
        guard !block.isEmpty else { return }
        let blockIds = Set(block.map(\.videoId))
        var removedBefore = 0
        var next: [VideoItem] = []
        next.reserveCapacity(queue.count + block.count)
        for (index, item) in queue.enumerated() {
            if index != queueIndex, blockIds.contains(item.videoId) {
                if index < queueIndex { removedBefore += 1 }
                continue
            }
            next.append(item)
        }
        let newIndex = queueIndex - removedBefore
        let insertAt = min(newIndex + 1, next.count)
        next.insert(contentsOf: block, at: insertAt)
        queueIndex = newIndex
        queue = next
        syncOriginalOrderInsert(block, at: insertAt)
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
        resolveInsertedNextTrack(previousNextId: previousNextId)
    }

    /// Append to the end of the play queue (Android "Add to queue").
    func appendToQueue(_ item: VideoItem) {
        appendToQueue([item])
    }

    /// Append many items to the end of Up next — skips duplicates; does not touch Library playlists.
    func appendToQueue(_ items: [VideoItem]) {
        guard !items.isEmpty else { return }
        if queue.isEmpty {
            play(items: items, startAt: 0)
            return
        }
        var seen = Set(queue.map(\.videoId))
        var toAdd: [VideoItem] = []
        toAdd.reserveCapacity(items.count)
        for item in items where seen.insert(item.videoId).inserted {
            toAdd.append(item)
        }
        guard !toAdd.isEmpty else { return }
        queue.append(contentsOf: toAdd)
        if var order = originalOrder {
            var orderSeen = Set(order.map(\.videoId))
            for item in toAdd where orderSeen.insert(item.videoId).inserted {
                order.append(item)
            }
            originalOrder = order
        }
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
    }

    /// Move an existing queue item to the end without interrupting the current track.
    func moveToEndOfQueue(videoId: String) {
        guard let idx = queue.firstIndex(where: { $0.videoId == videoId }) else { return }
        guard idx != queue.count - 1 else { return }
        let item = queue[idx]
        let currentId = nowPlaying?.videoId
            ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].videoId : nil)
        var next = queue
        next.remove(at: idx)
        next.append(item)
        queue = next
        if let currentId, let newIdx = next.firstIndex(where: { $0.videoId == currentId }) {
            queueIndex = newIdx
        } else {
            queueIndex = min(queueIndex, max(0, next.count - 1))
        }
        if var order = originalOrder,
           let orderIdx = order.firstIndex(where: { $0.videoId == videoId }) {
            let moved = order.remove(at: orderIdx)
            order.append(moved)
            originalOrder = order
        }
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
    }

    /// Reorder the queue while keeping the current track selected.
    func reorderQueue(by areInIncreasingOrder: (VideoItem, VideoItem) -> Bool) {
        guard queue.count > 1 else { return }
        let currentId = nowPlaying?.videoId
            ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].videoId : nil)
        queue.sort(by: areInIncreasingOrder)
        if let currentId, let idx = queue.firstIndex(where: { $0.videoId == currentId }) {
            queueIndex = idx
        }
        if !shuffleEnabled {
            originalOrder = queue
        }
        persistSession(immediate: true)
    }

    func removeFromQueue(videoIds: Set<String>) {
        guard !videoIds.isEmpty else { return }
        let previousNextId = nextPrepareQueueItem()?.videoId
        let currentId = nowPlaying?.videoId
            ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].videoId : nil)
        let wasPlayingCurrent = currentId.map { videoIds.contains($0) } ?? false
        queue.removeAll { videoIds.contains($0.videoId) }
        originalOrder?.removeAll { videoIds.contains($0.videoId) }
        for videoId in videoIds {
            PlaybackPreparer.shared.invalidate(videoId: videoId)
            NextTrackPrimer.shared.invalidate(videoId: videoId)
        }
        if queue.isEmpty {
            stop()
            return
        }
        if wasPlayingCurrent {
            queueIndex = min(queueIndex, queue.count - 1)
            playCurrentQueueItem()
        } else if let currentId, let idx = queue.firstIndex(where: { $0.videoId == currentId }) {
            queueIndex = idx
            resolveInsertedNextTrack(previousNextId: previousNextId)
        } else {
            queueIndex = min(queueIndex, queue.count - 1)
            resolveInsertedNextTrack(previousNextId: previousNextId)
        }
        persistSession(immediate: true)
        refreshRemoteCommandEnabled()
    }

    /// When Library removes tracks from the playlist that sourced the current queue, prune immediately.
    func syncQueueAfterPlaylistTracksRemoved(playlistId: String, removedTrackIds: [String]) {
        guard sourcePlaylistId == playlistId, !removedTrackIds.isEmpty else { return }
        removeFromQueue(videoIds: Set(removedTrackIds))
    }

    private func bindLibraryPlaylistRemovalSync() {
        libraryStore?.onTracksRemovedFromPlaylist = { [weak self] playlistId, trackIds in
            self?.syncQueueAfterPlaylistTracksRemoved(
                playlistId: playlistId,
                removedTrackIds: trackIds
            )
        }
    }

    private func syncOriginalOrderInsert(_ item: VideoItem, near insertAt: Int) {
        syncOriginalOrderInsert([item], at: insertAt)
    }

    private func syncOriginalOrderInsert(_ items: [VideoItem], at insertAt: Int) {
        guard !items.isEmpty else { return }
        guard var order = originalOrder else {
            if !shuffleEnabled { originalOrder = queue }
            return
        }
        let ids = Set(items.map(\.videoId))
        order.removeAll { ids.contains($0.videoId) }
        order.insert(contentsOf: items, at: min(insertAt, order.count))
        originalOrder = order
    }

    func refreshFavoriteState() {
        guard let videoId = nowPlaying?.videoId else {
            isFavorite = false
            isDisliked = false
            return
        }
        isFavorite = libraryStore?.isFavorite(videoId: videoId) ?? false
        isDisliked = libraryStore?.isNotInterested(videoId: videoId) ?? false
    }

    func refreshSubscribeState() {
        guard let channelId = nowPlaying?.channelId,
              ChannelID.isBrowsable(channelId)
        else {
            isChannelSubscribed = false
            return
        }
        isChannelSubscribed = libraryStore?.isSubscribed(channelId: channelId) ?? false
    }

    /// Android `PlayerViewModel.toggleChannelSubscribe`.
    @discardableResult
    func toggleChannelSubscribe() -> Bool {
        guard let item = nowPlaying,
              let channelId = item.channelId,
              ChannelID.isBrowsable(channelId)
        else { return false }
        let avatar = item.channelAvatarURL?.absoluteString ?? item.thumbnailURL?.absoluteString
        let subscribed = libraryStore?.toggleSubscribeChannel(
            channelId: channelId,
            title: item.channelName,
            avatarUrl: avatar
        ) ?? false
        isChannelSubscribed = subscribed
        return subscribed
    }

    /// Attach a resolved channel avatar onto the current now-playing item.
    func updateChannelAvatar(_ url: URL?) {
        guard let url, var item = nowPlaying else { return }
        guard item.channelAvatarURL != url else { return }
        item.channelAvatarURL = url
        nowPlaying = item
        persistSession(immediate: true)
    }

    private func playCurrentQueueItem(allowPrepareConsume: Bool = true) {
        guard queue.indices.contains(queueIndex) else { return }
        if player == nil {
            spinnerProbeCold = true
        }
        let item = queue[queueIndex]
        // Flush previous track progress before swapping Now Playing.
        if nowPlaying?.videoId != item.videoId {
            persistHistoryProgressIfNeeded(force: true)
            finalizeListenStats(completed: false, skipped: true)
        }
        // New queue target → allow one timeout / prepare re-resolve again.
        if nowPlaying?.videoId != item.videoId {
            preparePlaybackRetryUsed = false
            streamTimeoutReresolveUsed = false
            streamOpenReresolveUsed = false
            successfulPlaybackRecordedVideoId = nil
            pendingResolvedDurationSeconds = 0
        }
        restoredSessionPendingFirstPlay = false
        noteIntentionalPlay()
        lastError = nil
        needsLoginForPlayback = false
        captionTracks = []
        playingFromPrepare = false
        nearEndPrepareVerifiedVideoId = nil
        lastNearEndPrepareCheckAt = nil
        PlayProbe.log(
            "play.request",
            videoId: item.videoId,
            "title=\(item.title.prefix(48)) index=\(queueIndex)/\(queue.count)"
        )
        AppAnalytics.playRequest(videoId: item.videoId, source: analyticsPlaySource)
        analyticsResolveStartedAt = PlayProbe.now()
        clearHLSQualityState()
        resolvedFormats = []
        resolvedHLSManifestURL = nil
        canToggleAudioVideo = true
        beginMusicModeIfAllowed(videoId: item.videoId, promptIfBlocked: true)
        if playsAudioOnly {
            audioLayerResumeItemID = nil
        }
        syncAudioSurfaceAnchor()
        pendingAudioSeek = nil
        pendingStartSeek = nil
        spuriousAudioEndCount = 0
        audioResumePosition = 0
        audioFedFromMuxed = false
        playbackStoreContext = nil
        playbackStoreThresholdMet = false
        cancelScheduledNextPrepare()
        AdSceneLifecycle.cancelPlayStartInterstitial()
        AdSceneLifecycle.recordFirstInteraction(source: "play_request")
        AdSceneLifecycle.schedulePlayStartInterstitial(videoId: item.videoId)
        PlaybackPreparer.shared.retainOnly(videoId: item.videoId)
        isSeekInProgress = false
        seekGeneration += 1
        let catalogTrack = libraryStore?.track(id: item.videoId)
        let knownArtistId = catalogTrack?.primaryArtistId
        let knownAvatar = item.channelAvatarURL
            ?? libraryStore?.subscribedChannel(id: knownArtistId ?? "")?.avatarUrl.flatMap(URL.init(string:))
        nowPlaying = NowPlayingItem(
            videoId: item.videoId,
            title: TrackTitle.preferred(
                item.title,
                catalogTrack?.title ?? "",
                videoId: item.videoId
            ),
            channelName: {
                let fromItem = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fromItem.isEmpty { return fromItem }
                return catalogTrack?.primaryArtistName ?? ""
            }(),
            thumbnailURL: PlaybackSavedCover.resolvedThumbnail(
                videoId: item.videoId,
                remote: item.thumbnailURL
            ),
            durationText: item.durationText,
            channelId: knownArtistId,
            channelAvatarURL: knownAvatar
        )
        refreshFavoriteState()
        refreshSubscribeState()
        isBuffering = true
        // Detach old player observers so a still-playing previous item cannot clear the spinner.
        detachPlaybackObservers()
        positionSeconds = pendingSeekSeconds
        if pendingSeekSeconds <= 0 {
            durationSeconds = 0
        }
        updateNowPlayingInfo()
        refreshRemoteCommandEnabled()
        resolveGeneration += 1
        let generation = resolveGeneration
        let expectedVideoId = item.videoId
        let preferLiveHLS = item.isLive
        #if !targetEnvironment(macCatalyst)
        let discardColdSave = coldStartNeedsFreshResolve
        if discardColdSave {
            coldStartNeedsFreshResolve = false
            coldStartHoldSong = true
            PlaybackPreparer.shared.clear()
            NextTrackPrimer.shared.clear()
            PlayProbe.log(
                "play.resolve.cold",
                videoId: expectedVideoId,
                "discardSave=1 pos=\(Int(pendingSeekSeconds))"
            )
        } else {
            coldStartHoldSong = false
        }
        #else
        let discardColdSave = false
        #endif
        let canConsumePrepare = allowPrepareConsume && !preferLiveHLS && !discardColdSave
        resolveTask?.cancel()
        resolveTask = Task {
            await PlaybackMediaStore.shared.beginSaveHoldForResolve()
            defer {
                Task { await PlaybackMediaStore.shared.endSaveHoldForResolve() }
            }
            do {
                PlayProbe.log(
                    "play.resolve.begin",
                    videoId: expectedVideoId,
                    "isLive=\(item.isLive) allowPrepare=\(canConsumePrepare)"
                )
                // Imported music, and a Mac transfer of this same song, play the local file.
                let playsImportedCatalog = LocalTrackID.isLocal(expectedVideoId)
                    || catalogTrack?.isImportedLocally == true
                let transferredURL = playsImportedCatalog ? nil : macSavePlaybackURL(videoId: expectedVideoId)
                if playsImportedCatalog || transferredURL != nil {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log(SaltedLiteral.probeStale, videoId: expectedVideoId)
                        stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                        return
                    }
                    PlaybackPreparer.shared.invalidate(videoId: expectedVideoId)
                    NextTrackPrimer.shared.invalidate(videoId: expectedVideoId)
                    let importURL = playsImportedCatalog
                        ? LocalMediaStore.shared.audioURL(
                            trackId: expectedVideoId,
                            relativePath: catalogTrack?.localRelativePath
                        )
                        : transferredURL
                    guard let importURL else {
                        lastError = L("import.error.missing_file")
                        isBuffering = false
                        PlayProbe.log("play.fail", videoId: expectedVideoId, "import missing file")
                        return
                    }
                    lastError = nil
                    playingFromPrepare = false
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = true
                    let importSource = playsImportedCatalog ? "import" : "mac-save"
                    PlayProbe.log("play.import", videoId: expectedVideoId, "\(importSource) \(importURL.lastPathComponent)")
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    play(url: importURL, seekTo: seekTo > 1 ? seekTo : nil)
                    let resolveMs = analyticsResolveStartedAt.map { PlayProbe.ms(since: $0) } ?? 0
                    AppAnalytics.playResolveOk(
                        videoId: expectedVideoId,
                        ms: resolveMs,
                        source: "import"
                    )
                    if let playing = nowPlaying {
                        onPlaybackStarted?(playing)
                    }
                    refreshFavoriteState()
                    persistSession(immediate: true)
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=\(importSource)")
                    return
                }
                #if targetEnvironment(macCatalyst)
                if !preferLiveHLS,
                   PlaybackStorePolicy.allowsDirectKickoffPlayback,
                   let localFileURL = await PlaybackMediaStore.shared.localFileURL(videoId: expectedVideoId)
                {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log(SaltedLiteral.probeStale, videoId: expectedVideoId)
                        stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                        return
                    }
                    await PlaybackMediaStore.shared.touchLastPlayed(videoId: expectedVideoId)
                    lastError = nil
                    playingFromPrepare = false
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = true
                    PlayProbe.log(
                        SaltedLiteral.probeHit,
                        videoId: expectedVideoId,
                        localFileURL.lastPathComponent
                    )
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    play(url: localFileURL, seekTo: seekTo > 1 ? seekTo : nil)
                    let resolveMs = analyticsResolveStartedAt.map { PlayProbe.ms(since: $0) } ?? 0
                    AppAnalytics.playResolveOk(
                        videoId: expectedVideoId,
                        ms: resolveMs,
                        source: SaltedLiteral.probeLocalSource
                    )
                    if let playing = nowPlaying {
                        onPlaybackStarted?(playing)
                    }
                    refreshFavoriteState()
                    persistSession(immediate: true)
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=\(SaltedLiteral.probeLocalSource)")
                    if let playback = try? await resolvePlaybackWithRetry(
                        videoId: expectedVideoId,
                        preferLiveHLS: preferLiveHLS
                    ) {
                        guard generation == resolveGeneration,
                              !Task.isCancelled,
                              isCurrentResolveTarget(expectedVideoId)
                        else { return }
                        storeResolvedFormats(playback)
                        beginMusicModeIfAllowed(videoId: expectedVideoId, promptIfBlocked: false)
                        if !playsAudioOnly {
                            syncAudioSurfaceAnchor()
                        }
                    }
                    return
                }
                #endif
                #if !targetEnvironment(macCatalyst)
                if !preferLiveHLS,
                   PlaybackStorePolicy.isPhoneOnlineSaveEnabled,
                   let localFileURL = await PlaybackMediaStore.shared.phoneOnlineSaveFileURL(videoId: expectedVideoId)
                {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log(SaltedLiteral.probeStale, videoId: expectedVideoId)
                        stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                        return
                    }
                    guard await PlaybackNetworkReachability.isConnected() else {
                        stopPhoneOnlineSaveForMissingNetwork(videoId: expectedVideoId)
                        return
                    }
                    await PlaybackMediaStore.shared.touchPhoneOnlineSave(videoId: expectedVideoId)
                    lastError = nil
                    playingFromPrepare = false
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = true
                    PlayProbe.log(
                        SaltedLiteral.probeHit,
                        videoId: expectedVideoId,
                        localFileURL.lastPathComponent
                    )
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    play(url: localFileURL, seekTo: seekTo > 1 ? seekTo : nil)
                    if lastError != nil { return }
                    let resolveMs = analyticsResolveStartedAt.map { PlayProbe.ms(since: $0) } ?? 0
                    AppAnalytics.playResolveOk(
                        videoId: expectedVideoId,
                        ms: resolveMs,
                        source: SaltedLiteral.probeLocalSource
                    )
                    if let playing = nowPlaying {
                        onPlaybackStarted?(playing)
                    }
                    refreshFavoriteState()
                    persistSession(immediate: true)
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=\(SaltedLiteral.probeLocalSource)")
                    if let playback = try? await resolvePlaybackWithRetry(
                        videoId: expectedVideoId,
                        preferLiveHLS: preferLiveHLS
                    ) {
                        guard generation == resolveGeneration,
                              !Task.isCancelled,
                              isCurrentResolveTarget(expectedVideoId)
                        else { return }
                        storeResolvedFormats(playback)
                        captionTracks = playback.captionTracks
                        beginMusicModeIfAllowed(videoId: expectedVideoId, promptIfBlocked: false)
                        if !playsAudioOnly {
                            syncAudioSurfaceAnchor()
                        }
                    }
                    return
                }
                #endif
                let playback: VideoPlayback
                var usedPrepare = false
                var primedPlayerItem: AVPlayerItem?
                var primedURL: URL?
                if canConsumePrepare,
                   let primed = NextTrackPrimer.shared.consume(videoId: expectedVideoId)
                {
                    playback = primed.playback
                    primedPlayerItem = primed.playerItem
                    primedURL = primed.url
                    usedPrepare = true
                    // Drop resolve store; playback metadata came from the prime bundle.
                    PlaybackPreparer.shared.invalidate(videoId: expectedVideoId)
                } else if canConsumePrepare,
                          let prepared = await PlaybackPreparer.shared.consume(videoId: expectedVideoId)
                {
                    playback = prepared
                    usedPrepare = true
                } else {
                    playback = try await resolvePlaybackWithRetry(
                        videoId: expectedVideoId,
                        preferLiveHLS: preferLiveHLS
                    )
                }
                PlayProbe.log(
                    "play.resolve.ok",
                    videoId: playback.videoId,
                    "formats=\(playback.formats.count) hls=\(playback.hlsManifestURL != nil) prepare=\(usedPrepare) prime=\(primedPlayerItem != nil)"
                )
                guard generation == resolveGeneration,
                      !Task.isCancelled,
                      isCurrentResolveTarget(expectedVideoId)
                else {
                    PlayProbe.log("play.resolve.stale", videoId: expectedVideoId)
                    stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                    return
                }
                let durationText = DurationFormat.text(seconds: playback.durationSeconds)
                    ?? item.durationText
                let channelId = playback.channelId ?? knownArtistId
                let avatar = knownAvatar
                    ?? libraryStore?.subscribedChannel(id: channelId ?? "")?.avatarUrl.flatMap(URL.init(string:))
                // Resolve / prepare often fall back to title == videoId once stream metadata decays.
                // ***
                let libraryTitle = libraryStore?.track(id: expectedVideoId)?.title ?? ""
                let playing = NowPlayingItem(
                    videoId: playback.videoId,
                    title: TrackTitle.preferred(
                        playback.title,
                        item.title,
                        libraryTitle,
                        videoId: playback.videoId
                    ),
                    channelName: playback.channelName.isEmpty ? item.channelName : playback.channelName,
                    thumbnailURL: PlaybackSavedCover.resolvedThumbnail(
                        videoId: playback.videoId,
                        remote: playback.thumbnailURL ?? item.thumbnailURL
                    ),
                    durationText: durationText,
                    channelId: channelId,
                    channelAvatarURL: avatar
                )
                nowPlaying = playing
                // Keep session/queue in sync so cold start does not revive videoId placeholders.
                patchCurrentQueueItem(from: playing)
                captionTracks = playback.captionTracks
                refreshSubscribeState()
                storeResolvedFormats(playback)
                beginMusicModeIfAllowed(videoId: expectedVideoId, promptIfBlocked: false)
                let useAudio = playsAudioOnly
                if useAudio {
                    audioResumePosition = pendingSeekSeconds > 1 ? pendingSeekSeconds : 0
                    spuriousAudioEndCount = 0
                }

                #if targetEnvironment(macCatalyst)
                if !preferLiveHLS,
                   PlaybackStorePolicy.allowsDirectKickoffPlayback,
                   let localFileURL = await PlaybackMediaStore.shared.localFileURL(videoId: expectedVideoId)
                {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log("play.resolve.stale", videoId: expectedVideoId)
                        stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                        return
                    }
                    await PlaybackMediaStore.shared.touchLastPlayed(videoId: expectedVideoId)
                    lastError = nil
                    playingFromPrepare = usedPrepare
                    pendingResolvedDurationSeconds = playback.durationSeconds
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = true
                    PlayProbe.log(
                        SaltedLiteral.probeHit,
                        videoId: expectedVideoId,
                        "afterResolve \(localFileURL.lastPathComponent)"
                    )
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    play(url: localFileURL, seekTo: seekTo > 1 ? seekTo : nil)
                    onPlaybackStarted?(playing)
                    refreshFavoriteState()
                    persistSession(immediate: true)
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=\(SaltedLiteral.probeLocalSource)")
                    return
                }
                #endif

                if useAudio {
                    audioCandidateIndex = 0
                }
                // Audio mode uses the muxed stream. itag 141/140/139 stop after about a minute.
                guard let url = playback.preferredStreamURL(preferVideo: true)
                    ?? playback.preferredStreamURL(preferVideo: false)
                else {
                    PlayProbe.log(
                        "play.stream.fail",
                        videoId: expectedVideoId,
                        "no muxed/hls url (\(playback.preferredStreamDescription())) formats=\(playback.formats.count)"
                    )
                    throw StreamResolver.StreamResolverError.invalidResponse("no playable url")
                }
                let host = url.host ?? "?"
                PlayProbe.log(
                    "play.stream.select",
                    videoId: expectedVideoId,
                    "\(playback.preferredStreamDescription()) \(PlayProbe.streamSummary(url: url)) prepare=\(usedPrepare) prime=\(primedPlayerItem != nil)"
                )
                if useAudio {
                    handoffProbe(
                        "audio.open",
                        "muxed song-start itag=\(PlaybackFormatSelector.queryItag(url) ?? -1) \(PlayProbe.streamSummary(url: url))"
                    )
                }
                let progressive = PlaybackFormatSelector.select(formats: playback.formats, preferVideo: true)
                    ?? PlaybackFormatSelector.select(formats: playback.formats, preferVideo: false)
                if let fmt = progressive, url == fmt.url {
                    playbackStoreContext = PlaybackStoreContext(
                        videoId: expectedVideoId,
                        streamURL: url,
                        itag: fmt.itag,
                        mimeType: fmt.mimeType
                    )
                    playbackStoreThresholdMet = false
                } else {
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = false
                }
                guard generation == resolveGeneration,
                      !Task.isCancelled,
                      isCurrentResolveTarget(expectedVideoId)
                else {
                    stopBufferingIfResolveAbandoned(generation: generation, videoId: expectedVideoId)
                    return
                }
                lastError = nil
                playingFromPrepare = usedPrepare
                pendingResolvedDurationSeconds = playback.durationSeconds
                if usedPrepare {
                    preparePlaybackRetryUsed = false
                }
                let source: String
                if primedPlayerItem != nil, primedURL == url {
                    source = "prime"
                } else if usedPrepare {
                    source = "prepare"
                } else {
                    source = "cold"
                }
                let resolveMs = analyticsResolveStartedAt.map { PlayProbe.ms(since: $0) } ?? 0
                AppAnalytics.playResolveOk(videoId: expectedVideoId, ms: resolveMs, source: source)
                PlayProbe.log(
                    "play.avplayer.start",
                    videoId: expectedVideoId,
                    "source=\(source) host=\(host) \(PlayProbe.streamSummary(url: url))"
                )
                let seekTo = pendingSeekSeconds
                pendingSeekSeconds = 0
                let resumeAt = seekTo > 1 ? seekTo : nil
                if let primedPlayerItem, primedURL == url {
                    probeMarkStreamOpen(url: url, source: source)
                    PlayProbe.log(
                        "stream.open",
                        videoId: expectedVideoId,
                        "source=\(source) \(PlayProbe.streamSummary(url: url))"
                    )
                    play(playerItem: primedPlayerItem, resumePlaying: true, seekTo: resumeAt)
                } else {
                    play(url: url, seekTo: resumeAt)
                }
                // Playlist songs start the replay save as soon as playback opens.
                checkPlaybackStoreThreshold(
                    position: resumeAt ?? 0,
                    duration: playback.durationSeconds > 0 ? Double(playback.durationSeconds) : nil
                )
                if let master = playback.hlsManifestURL, url == master {
                    beginHLSQualityLoading(
                        masterURL: master,
                        videoId: expectedVideoId,
                        generation: generation
                    )
                }
                onPlaybackStarted?(playing)
                refreshFavoriteState()
                persistSession(immediate: true)
                PlayProbe.log("play.ok", videoId: expectedVideoId)
                // Prepare next only after googlevideo is actually ready (see stream.ready).
            } catch is CancellationError {
                AdSceneLifecycle.cancelPlayStartInterstitial()
                PlayProbe.log("play.cancelled", videoId: expectedVideoId)
                // Only clear if this resolve is still the active target (no newer play started).
                if generation == resolveGeneration, isCurrentResolveTarget(expectedVideoId) {
                    detachPlaybackObservers()
                    isBuffering = false
                    isPlaying = false
                    syncPausedState()
                }
                return
            } catch {
                AdSceneLifecycle.cancelPlayStartInterstitial()
                guard generation == resolveGeneration,
                      isCurrentResolveTarget(expectedVideoId)
                else { return }
                // Stop leftover stream from the previous track so we don't show
                // new metadata + old video frames alongside the error.
                detachPlaybackObservers()
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                isBuffering = false
                isPlaying = false
                lastError = Self.userFacingResolveError(error)
                let loginRequired = Self.isLoginRequiredResolveError(error)
                needsLoginForPlayback = false
                let attempt = (resolveFailureCounts[expectedVideoId] ?? 0) + 1
                AppAnalytics.playResolveFail(
                    videoId: expectedVideoId,
                    error: Self.resolveErrorCode(error),
                    needsLogin: loginRequired,
                    attempt: attempt
                )
                let isTimeout: Bool = {
                    if case StreamResolver.StreamResolverError.timeout = error { return true }
                    let lower = error.localizedDescription.lowercased()
                    return lower.contains("timed out") || lower.contains("timeout")
                }()
                PlayProbe.log(
                    isTimeout ? "play.fail.timeout" : "play.fail",
                    videoId: expectedVideoId,
                    "raw=\(error.localizedDescription) ui=\(lastError ?? "-") needsLogin=\(loginRequired) \(PlayProbe.concurrencySnapshot())"
                )
                if loginRequired {
                    noteLoginRequiredFailure(videoId: expectedVideoId)
                    return
                }
                let attempts = (resolveFailureCounts[expectedVideoId] ?? 0) + 1
                resolveFailureCounts[expectedVideoId] = attempts
                let reason = lastError ?? L("player.error.resolve_failed")
                if attempts >= 2, tryAutoSkipOnFailure(
                    failedVideoId: expectedVideoId,
                    errorKind: Self.resolveErrorCode(error)
                ) {
                    showPlaybackNotice(Lf("playback.skipped_reason", reason))
                    return
                }
                showPlaybackNotice(reason)
                syncPausedState()
                refreshRemoteCommandEnabled()
            }
        }
    }

    private func isCurrentResolveTarget(_ videoId: String) -> Bool {
        if nowPlaying?.videoId == videoId { return true }
        return queue.indices.contains(queueIndex) && queue[queueIndex].videoId == videoId
    }

    /// This attempt will not open a stream. Stop the canvas spinner if it still belongs to this play.
    private func stopBufferingIfResolveAbandoned(generation: Int, videoId: String) {
        guard generation == resolveGeneration, isCurrentResolveTarget(videoId) else { return }
        detachPlaybackObservers()
        isBuffering = false
        isPlaying = false
        syncPausedState()
    }

    private func resolvePlaybackWithRetry(
        videoId: String,
        preferLiveHLS: Bool = false
    ) async throws -> VideoPlayback {
        let t0 = PlayProbe.now()
        do {
            return try await StreamResolver.shared.resolvePlayback(
                videoId: videoId,
                preferLiveHLS: preferLiveHLS
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Timeout already spent ~20s+; a full retry roughly doubles user-visible failures.
            if case StreamResolver.StreamResolverError.timeout = error {
                PlayProbe.log(
                    "play.resolve.timeout.no_retry",
                    videoId: videoId,
                    "ms=\(PlayProbe.ms(since: t0))"
                )
                throw error
            }
            let lower = error.localizedDescription.lowercased()
            if lower.contains("timed out") || lower.contains("timeout") {
                PlayProbe.log(
                    "play.resolve.timeout.no_retry",
                    videoId: videoId,
                    "ms=\(PlayProbe.ms(since: t0)) err=\(error.localizedDescription)"
                )
                throw error
            }
            PlayProbe.log(
                "play.resolve.retry",
                videoId: videoId,
                "ms=\(PlayProbe.ms(since: t0)) err=\(error.localizedDescription)"
            )
            // One retry helps transient music=null / deposit failures on large player JSON.
            try await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { throw CancellationError() }
            return try await StreamResolver.shared.resolvePlayback(
                videoId: videoId,
                preferLiveHLS: preferLiveHLS
            )
        }
    }

    private static func userFacingResolveError(_ error: Error) -> String {
        let raw = error.localizedDescription
            .replacingOccurrences(of: "__notRetry@", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if isLoginRequiredMessage(lower) {
            return L("player.sign_in_to_play")
        }
        if lower == "unplayable" || lower.contains("unplayable") {
            return L("player.error.unplayable")
        }
        if raw.isEmpty {
            return L("player.error.resolve_failed")
        }
        return L("player.error.resolve_failed")
    }

    private func resetAutoSkipStreak() {
        consecutiveAutoSkipFailures = 0
        consecutiveAutoSkipError = nil
    }

    /// Groups failures so three songs with the same cause stop auto-skip.
    private static func autoSkipErrorKind(_ message: String) -> String {
        let lower = message.lowercased()
        if isLoginRequiredMessage(lower) { return "login_required" }
        if lower.contains("timed out") || lower.contains("timeout") { return "timeout" }
        if lower.contains("unplayable") { return "unplayable" }
        return "playback_failed"
    }

    private static func resolveErrorCode(_ error: Error) -> String {
        let lower = error.localizedDescription.lowercased()
        if isLoginRequiredMessage(lower) { return "login_required" }
        if case StreamResolver.StreamResolverError.timeout = error { return "timeout" }
        if lower.contains("timed out") || lower.contains("timeout") { return "timeout" }
        if lower.contains("unplayable") { return "unplayable" }
        return "resolve_failed"
    }

    private static func isLoginRequiredResolveError(_ error: Error) -> Bool {
        isLoginRequiredMessage(error.localizedDescription.lowercased())
    }

    private static func isLoginRequiredMessage(_ lower: String) -> Bool {
        lower.contains("login required")
            || lower.contains("login_required")
            || lower.contains("sign in to confirm")
            || lower.contains("sign in required")
    }

    /// Re-run resolve for the current queue item (e.g. after Google sign-in).
    func retryCurrentAfterAuth() {
        guard !queue.isEmpty, queue.indices.contains(queueIndex) else { return }
        playCurrentQueueItem()
    }

    func play(url: URL) {
        play(url: url, resumePlaying: true, seekTo: nil)
    }

    /// Switch the cover on or off. The open item keeps playing; nothing is resolved or reloaded.
    func toggleAudioVideo() {
        guard canToggleAudioVideo else { return }
        let audio = !playsAudioOnly
        if audio {
            guard let videoId = currentMusicModeVideoId(), MusicModeQuota.shared.allows(videoId) else {
                MusicModeQuota.shared.noteBlocked(userInitiated: true)
                return
            }
            MusicModeQuota.shared.record(videoId)
        } else {
            MusicModeQuota.shared.noteMusicModeTurnedOff()
        }
        let position = playbackPositionForToggle()
        rememberPrefersAudio(audio)
        playsAudioOnly = audio
        if audio {
            audioLayerResumeItemID = nil
            syncAudioSurfaceAnchor()
        }
        handoffProbe(
            "audio.toggle",
            "ui=\(audio ? "audio" : "video") pos=\(Int(position))"
        )
        Task { @MainActor in
            await Task.yield()
            guard playsAudioOnly == audio else { return }
            if !audio {
                syncAudioSurfaceAnchor()
            }
            guard isPlaying, !isSeekInProgress, player?.timeControlStatus == .paused else { return }
            resumePlayback()
        }
    }

    /// After VIP is bought, restore the cover if the user still wants music mode.
    func applyPreferredMusicModeIfAllowed() {
        guard prefersAudio, canToggleAudioVideo, !playsAudioOnly else { return }
        guard let videoId = currentMusicModeVideoId(), MusicModeQuota.shared.allows(videoId) else { return }
        playsAudioOnly = true
        MusicModeQuota.shared.record(videoId)
        audioLayerResumeItemID = nil
        syncAudioSurfaceAnchor()
    }

    private func currentMusicModeVideoId() -> String? {
        if let id = nowPlaying?.videoId, !id.isEmpty { return id }
        guard queue.indices.contains(queueIndex) else { return nil }
        let id = queue[queueIndex].videoId
        return id.isEmpty ? nil : id
    }

    /// Show the cover only while this song is inside the free music-mode allowance or the user is VIP.
    private func beginMusicModeIfAllowed(videoId: String, promptIfBlocked: Bool) {
        guard prefersAudio, canToggleAudioVideo else {
            playsAudioOnly = false
            return
        }
        guard MusicModeQuota.shared.allows(videoId) else {
            playsAudioOnly = false
            syncAudioSurfaceAnchor()
            if promptIfBlocked {
                MusicModeQuota.shared.noteBlocked(userInitiated: false)
            }
            return
        }
        playsAudioOnly = true
        MusicModeQuota.shared.record(videoId)
    }

    /// Keep the user's Audio/Video choice for the next launch. Failure fallbacks do not overwrite it.
    private func rememberPrefersAudio(_ audio: Bool) {
        prefersAudio = audio
        UserDefaults.standard.set(audio, forKey: Self.prefersAudioKey)
    }

    private func audioCandidateSummary() -> String {
        let rows = PlaybackFormatSelector.audioToggleCandidates(in: resolvedFormats).map { format in
            let url = PlaybackFormatSelector.directFileURL(format.url)
            return "itag=\(format.itag) audioOnly=\(format.isAudioOnly) urlItag=\(PlaybackFormatSelector.queryItag(url) ?? -1) mime=\(format.mimeType.prefix(32))"
        }
        return "count=\(rows.count) \(rows.joined(separator: " | "))"
    }

    @discardableResult
    private func openAudioCandidate(index: Int, resume: Bool, position: Double) -> Bool {
        guard let url = videoPlaybackURL() else { return false }
        audioCandidateIndex = index
        rememberPrefersAudio(true)
        playsAudioOnly = true
        spuriousAudioEndCount = 0
        audioLoader = nil
        handoffProbe(
            "audio.open",
            "muxed index=\(index) itag=\(PlaybackFormatSelector.queryItag(url) ?? -1) pos=\(Int(position)) \(PlayProbe.streamSummary(url: url))"
        )
        isBuffering = true
        play(url: url, resumePlaying: resume, seekTo: position > 1 ? position : nil)
        return true
    }

    /// Try the next audio itag. Video is the last resort, and only after every candidate fails.
    private func advanceAudioCandidate(reason: String, position: Double) -> Bool {
        let next = audioCandidateIndex + 1
        handoffProbe(
            "audio.fail",
            "reason=\(reason) index=\(audioCandidateIndex) \(audioCandidateSummary())"
        )
        if openAudioCandidate(index: next, resume: true, position: position) {
            return true
        }
        return false
    }

    private func playableAudioURL(_ remote: URL) -> URL {
        let loader = AudioResourceLoader(
            remoteURL: remote,
            headers: CatalogConstants.audioStreamHeaders,
            fallbackHeaders: CatalogConstants.streamPlaybackHeaders
        )
        audioLoader = loader
        return AudioResourceLoader.wrap(remote)
    }

    private func videoPlaybackURL() -> URL? {
        if let video = PlaybackFormatSelector.select(formats: resolvedFormats, preferVideo: true) {
            return video.url
        }
        return resolvedHLSManifestURL
    }

    private func storeResolvedFormats(_ playback: VideoPlayback) {
        resolvedFormats = playback.formats
        resolvedHLSManifestURL = playback.hlsManifestURL
        canToggleAudioVideo = true
    }

    /// Switch HLS quality. `nil` = Auto (master playlist).
    func selectHLSVariant(_ variantID: String?) {
        guard let master = currentHLSMasterURL else { return }
        let videoId = nowPlaying?.videoId
        if variantID == selectedHLSVariantID { return }

        let targetURL: URL
        if let variantID {
            guard let variant = hlsVariants.first(where: { $0.id == variantID }) else { return }
            targetURL = variant.url
            PlayProbe.log(
                "hls.quality.select",
                videoId: videoId,
                "variant=\(variant.displayLabel) bw=\(variant.bandwidth)"
            )
        } else {
            targetURL = master
            PlayProbe.log("hls.quality.select", videoId: videoId, "auto")
        }

        let wasPlaying = isPlaying
        let seekTo = seekablePositionForQualitySwitch()
        selectedHLSVariantID = variantID
        isBuffering = true
        play(url: targetURL, resumePlaying: wasPlaying, seekTo: seekTo)
    }

    private func play(url: URL, resumePlaying: Bool = true, seekTo: Double? = nil) {
        let isLocalFile = url.isFileURL
        probeMarkStreamOpen(url: url, source: isLocalFile ? SaltedLiteral.probeLocalSource : "cold")
        PlayProbe.log(
            "stream.open",
            videoId: nowPlaying?.videoId,
            "source=\(isLocalFile ? SaltedLiteral.probeLocalSource : "cold") \(PlayProbe.streamSummary(url: url))"
        )
        let asset: AVURLAsset
        if url.scheme == AudioResourceLoader.scheme, let audioLoader {
            let loaded = AVURLAsset(url: url)
            loaded.resourceLoader.setDelegate(audioLoader, queue: audioLoader.callbackQueue)
            asset = loaded
        } else if isLocalFile {
            audioLoader = nil
            asset = AVURLAsset(url: url)
        } else {
            audioLoader = nil
            asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": CatalogConstants.streamPlaybackHeaders]
            )
        }
        let avItem = AVPlayerItem(asset: asset)
        if isLocalFile {
            applyImportedSongTitle(to: avItem)
        }
        play(
            playerItem: avItem,
            resumePlaying: resumePlaying,
            seekTo: seekTo,
            streamURL: url
        )
    }

    /// Local imports have no embedded title, so the system notification would show the file name.
    private func applyImportedSongTitle(to item: AVPlayerItem) {
        guard let playing = nowPlaying, isImportedLocalTrack(playing.videoId) else { return }
        let title = TrackTitle.preferred(
            playing.title,
            libraryStore?.displayItem(
                for: VideoItem(
                    videoId: playing.videoId,
                    title: playing.title,
                    channelName: playing.channelName,
                    thumbnailURL: playing.thumbnailURL
                )
            ).title ?? "",
            videoId: playing.videoId
        )
        guard !TrackTitle.isPlaceholder(title, videoId: playing.videoId) else { return }
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        titleItem.extendedLanguageTag = "und"
        var metadata: [AVMetadataItem] = [titleItem]
        let artist = playing.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !artist.isEmpty {
            let artistItem = AVMutableMetadataItem()
            artistItem.identifier = .commonIdentifierArtist
            artistItem.value = artist as NSString
            artistItem.extendedLanguageTag = "und"
            metadata.append(artistItem)
        }
        item.externalMetadata = metadata
    }

    private func play(
        playerItem avItem: AVPlayerItem,
        resumePlaying: Bool,
        seekTo: Double?,
        streamURL: URL? = nil
    ) {
        // Prime path may call play(playerItem:) directly; ensure probe has a start if missing.
        if probeStreamStartedAt == nil,
           let assetURL = (avItem.asset as? AVURLAsset)?.url
        {
            probeMarkStreamOpen(url: assetURL, source: "prime")
            PlayProbe.log(
                "stream.open",
                videoId: nowPlaying?.videoId,
                "source=prime \(PlayProbe.streamSummary(url: assetURL))"
            )
        }
        audioRecoveryGeneration += 1
        handoffProbe(
            "play.item",
            "video=\(nowPlaying?.videoId ?? "-") resume=\(resumePlaying) \(handoffItemSummary(avItem))"
        )
        observePlayerItem(avItem, videoId: nowPlaying?.videoId)
        if let player {
            player.replaceCurrentItem(with: avItem)
        } else {
            let newPlayer = AVPlayer(playerItem: avItem)
            newPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            player = newPlayer
            attachTimeObserver()
            attachEndObserver()
        }
        if let player {
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            player.volume = playerVolume
            observePlayerTimeControl(player, expectedVideoId: nowPlaying?.videoId)
        }
        player?.allowsExternalPlayback = true
        player?.usesExternalPlaybackWhileExternalScreenIsActive = true
        lastError = nil
        needsLoginForPlayback = false
        // Keep `isBuffering` until the item is ready and playback has actually started
        // (see `readyToPlay` / `timeControlStatus == .playing`).
        pendingStartSeek = nil
        if resumePlaying {
            noteIntentionalPlay()
            isPlaying = true
            syncPlayingState()
        } else {
            isPlaying = false
            syncPausedState()
        }
        // Apply after `isPlaying` so a cold resume does not force `rate = 0` first.
        applySpeed()
        if !resumePlaying {
            player?.pause()
        }
        let usesAudioLoader = Self.itemUsesAudioLoader(avItem)
        if let seekTo, seekTo > 1 {
            if playsAudioOnly, usesAudioLoader {
                // Seeking before the audio duration is known lands on the end and skips the song.
                pendingAudioSeek = seekTo
                applyPendingAudioSeek(on: avItem)
            } else {
                pendingStartSeek = seekTo
                applyPendingStartSeek(on: avItem)
            }
        }
        attachEqualizer(to: avItem, streamURL: streamURL ?? (avItem.asset as? AVURLAsset)?.url)
        audioLayerResumeItemID = nil
        syncAudioSurfaceAnchor()
        spinnerProbe(
            "spinner.playItem",
            "resume=\(resumePlaying) seekTo=\(seekTo ?? -1) loader=\(usesAudioLoader)"
        )
        // Resolve already returned, so the web view is free. Start the next song now.
        if let currentId = nowPlaying?.videoId {
            scheduleNextTrackPrepare(afterCurrentVideoId: currentId)
        }
    }

    private static func itemUsesAudioLoader(_ item: AVPlayerItem) -> Bool {
        (item.asset as? AVURLAsset)?.url.scheme == AudioResourceLoader.scheme
    }

    private var currentItemUsesAudioLoader: Bool {
        guard let item = player?.currentItem else { return false }
        return Self.itemUsesAudioLoader(item)
    }

    /// Audio containers often report a tiny duration until the index loads.
    /// Seek only once that duration matches the song; otherwise playback jumps to the end.
    /// Returns true when this item was replaced and the caller must not touch it further.
    @discardableResult
    private func applyPendingAudioSeek(on item: AVPlayerItem) -> Bool {
        guard playsAudioOnly, item === player?.currentItem, let target = pendingAudioSeek else { return false }
        let dur = item.duration.seconds
        guard dur.isFinite, dur > 1 else { return false }
        let expected = resolvedSongDuration()
        if expected > 15, dur + 8 < expected {
            // The separate audio URL stopped after its first slice. Keep the cover and
            // play the song from the muxed file, which still accepts the later bytes.
            if !audioFedFromMuxed {
                pendingAudioSeek = nil
                if openMuxedAsAudio(position: max(target, audioResumePosition)) {
                    return true
                }
                pendingAudioSeek = target
            }
            if target > dur - 1 { return false }
        }
        pendingAudioSeek = nil
        let cap = min(target, max(0, dur - 0.4))
        guard cap > 1 else { return false }
        seek(to: cap)
        return false
    }

    /// Resume seek for the open stream, including audio mode on the same muxed file.
    /// The item must already be ready; seeking before that leaves AVPlayer waiting.
    /// Fragmented audio keeps its own seek until the container duration is known.
    private func applyPendingStartSeek(on item: AVPlayerItem) {
        guard !Self.itemUsesAudioLoader(item) else {
            if pendingStartSeek != nil {
                spinnerProbe("spinner.startSeek", "skip=audioLoader")
            }
            return
        }
        guard item === player?.currentItem else {
            if pendingStartSeek != nil {
                spinnerProbe("spinner.startSeek", "skip=notCurrent")
            }
            return
        }
        guard let target = pendingStartSeek, target > 1 else { return }
        guard item.status == .readyToPlay else {
            spinnerProbe(
                "spinner.startSeek",
                "skip=notReady target=\(target) status=\(item.status.rawValue)"
            )
            return
        }
        pendingStartSeek = nil
        spinnerProbe("spinner.startSeek", "apply target=\(target)")
        // Exact seek into an empty buffer fails the item and cold start then skips ahead.
        seek(to: target, precise: false)
    }

    /// Playhead at the moment of an audio/video switch. Prefer the player clock.
    private func playbackPositionForToggle() -> Double {
        let clock = player?.currentTime().seconds ?? .nan
        if clock.isFinite, clock > 1 { return clock }
        return positionSeconds
    }

    private func resolvedSongDuration() -> Double {
        if pendingResolvedDurationSeconds > 1 {
            return Double(pendingResolvedDurationSeconds)
        }
        return durationSeconds > 1 ? durationSeconds : 0
    }

    /// Ignore end events that are not this audio item finishing, including a stale video clock.
    private func handleAudioItemEnded(_ item: AVPlayerItem?) {
        let pos = item?.currentTime().seconds ?? .nan
        let dur = item?.duration.seconds ?? .nan
        let played = pos.isFinite ? pos : 0
        let reported = dur.isFinite ? dur : 0
        let expected = resolvedSongDuration()
        let reachedItemEnd = reported >= 1 && played >= reported - 1.5
        let shortContainer = reachedItemEnd && expected > 15 && reported + 8 < expected
        let fullSong = reachedItemEnd && (expected <= 15 || reported + 8 >= expected)
        handoffProbe(
            "audio.end",
            "played=\(Int(played)) reported=\(Int(reported)) expected=\(Int(expected)) reached=\(reachedItemEnd) short=\(shortContainer) count=\(spuriousAudioEndCount)"
        )
        if fullSong {
            handlePlaybackEnded()
            return
        }
        if shortContainer {
            let position = max(audioResumePosition, played)
            if !audioFedFromMuxed, openMuxedAsAudio(position: position) { return }
            if advanceAudioCandidate(reason: "short-container", position: position) { return }
            fallbackAudioToVideo(position: position)
            return
        }
        // Duration not loaded, or the player clock is still on the previous video. Stay on audio.
        guard spuriousAudioEndCount < 2 else { return }
        spuriousAudioEndCount += 1
        let generation = audioRecoveryGeneration
        let current = player?.currentItem
        player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.audioRecoveryGeneration == generation,
                      self.playsAudioOnly,
                      self.player?.currentItem === current,
                      self.isPlaying
                else { return }
                self.resumePlayback()
            }
        }
    }

    /// Audio URL could not stay open. Keep the same song on its muxed stream instead of skipping.
    @discardableResult
    private func fallbackAudioToVideo(position: Double) -> Bool {
        guard playsAudioOnly else { return false }
        let videoURL = PlaybackFormatSelector.select(formats: resolvedFormats, preferVideo: true)?.url
            ?? resolvedHLSManifestURL
        guard let videoURL else { return false }
        handoffProbe(
            "audio.fallback.video",
            "pos=\(Int(position)) \(PlayProbe.streamSummary(url: videoURL))"
        )
        prefersAudio = false
        playsAudioOnly = false
        pendingAudioSeek = nil
        audioFedFromMuxed = false
        spuriousAudioEndCount = 0
        lastError = nil
        isBuffering = true
        play(url: videoURL, resumePlaying: true, seekTo: position > 1 ? position : nil)
        reprimeNextTrackForCurrentMode()
        return true
    }

    /// Play the muxed stream through the audio loader. The cover stays, and the full song is seekable.
    @discardableResult
    private func openMuxedAsAudio(position: Double) -> Bool {
        guard playsAudioOnly, !audioFedFromMuxed else { return false }
        guard let remote = PlaybackFormatSelector.select(formats: resolvedFormats, preferVideo: true)?.url else {
            return false
        }
        let lowered = remote.absoluteString.lowercased()
        guard !lowered.contains(".m3u8") else { return false }
        let url = PlaybackFormatSelector.directFileURL(remote)
        audioFedFromMuxed = true
        prefersAudio = true
        playsAudioOnly = true
        spuriousAudioEndCount = 0
        handoffProbe(
            "audio.muxed",
            "pos=\(Int(position)) itag=\(PlaybackFormatSelector.queryItag(url) ?? -1) \(PlayProbe.streamSummary(url: url))"
        )
        isBuffering = true
        play(
            url: playableAudioURL(url),
            resumePlaying: true,
            seekTo: position > 1 ? position : nil
        )
        return true
    }

    /// Re-apply EQ after preset / slider / toggle changes.
    func refreshEqualizer() {
        let enabled = equalizerStore.isEnabled
        let gains = equalizerStore.activeGainsDb
        let boost = equalizerStore.volumeBoostMultiplier
        Task {
            await PlaybackEqualizerEngine.shared.apply(
                enabled: enabled,
                gainsDb: gains,
                volumeBoost: boost
            )
        }
    }

    private func attachEqualizer(to item: AVPlayerItem, streamURL: URL?) {
        let eligible = PlaybackEqualizerSupport.isEligibleStreamURL(streamURL) && !isPlayingHLS
        let enabled = equalizerStore.isEnabled
        let gains = equalizerStore.activeGainsDb
        Task {
            await PlaybackEqualizerEngine.shared.attach(to: item, eligible: eligible)
            await PlaybackEqualizerEngine.shared.apply(enabled: enabled, gainsDb: gains, volumeBoost: equalizerStore.volumeBoostMultiplier)
        }
    }

    /// Probe-only bookkeeping for stream open latency.
    private func probeMarkStreamOpen(url: URL, source: String) {
        probeStreamStartedAt = PlayProbe.now()
        probeStreamURL = url
        probeStreamSource = source
    }

    private func probeStreamElapsedMs() -> Int {
        guard let t0 = probeStreamStartedAt else { return -1 }
        return PlayProbe.ms(since: t0)
    }

    private func probeStreamDetailSuffix() -> String {
        let urlPart = probeStreamURL.map { PlayProbe.streamSummary(url: $0) } ?? "host=-"
        return "source=\(probeStreamSource) openMs=\(probeStreamElapsedMs()) \(urlPart) fromPrepare=\(playingFromPrepare) prepareRetry=\(preparePlaybackRetryUsed) timeoutRetry=\(streamTimeoutReresolveUsed) openRetry=\(streamOpenReresolveUsed)"
    }

    private func beginHLSQualityLoading(masterURL: URL, videoId: String, generation: Int) {
        currentHLSMasterURL = masterURL
        selectedHLSVariantID = nil
        hlsVariants = []
        hlsVariantsLoadFailed = false
        isLoadingHLSVariants = true
        hlsVariantsTask?.cancel()
        hlsVariantsTask = Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            HLSMasterPlaylistParser.debugSelfCheck()
            #endif
            let result = await CatalogHTTPClient.shared.request(
                url: masterURL.absoluteString,
                method: "GET",
                headers: CatalogConstants.streamPlaybackHeaders,
                body: nil
            )
            guard generation == self.resolveGeneration,
                  self.nowPlaying?.videoId == videoId,
                  !Task.isCancelled
            else { return }
            guard result.success, !result.body.isEmpty else {
                PlayProbe.log(
                    "hls.quality.load.fail",
                    videoId: videoId,
                    result.errMsg.isEmpty ? "empty body" : result.errMsg
                )
                self.isLoadingHLSVariants = false
                self.hlsVariantsLoadFailed = true
                return
            }
            let variants = HLSMasterPlaylistParser.parse(
                playlist: result.body,
                baseURL: masterURL
            )
            guard generation == self.resolveGeneration,
                  self.nowPlaying?.videoId == videoId
            else { return }
            self.hlsVariants = variants
            self.isLoadingHLSVariants = false
            self.hlsVariantsLoadFailed = false
            PlayProbe.log(
                "hls.quality.loaded",
                videoId: videoId,
                "count=\(variants.count) labels=\(variants.prefix(5).map(\.displayLabel).joined(separator: ","))"
            )
        }
    }

    private func clearHLSQualityState() {
        hlsVariantsTask?.cancel()
        hlsVariantsTask = nil
        currentHLSMasterURL = nil
        hlsVariants = []
        selectedHLSVariantID = nil
        isLoadingHLSVariants = false
        hlsVariantsLoadFailed = false
    }

    /// Next queue item for prepare (honors Repeat All wrap).
    private func nextPrepareQueueItem() -> VideoItem? {
        guard !queue.isEmpty else { return nil }
        // Repeat One replays the already-loaded current item and has no next target.
        guard repeatMode != .one else { return nil }
        if queueIndex + 1 < queue.count {
            return queue[queueIndex + 1]
        }
        if repeatMode == .all, queue.count > 1 {
            return queue[0]
        }
        return nil
    }

    /// Play next changed the upcoming song. Resolve that song now, and drop the old prime.
    private func resolveInsertedNextTrack(previousNextId: String?) {
        let nextId = nextPrepareQueueItem()?.videoId
        guard nextId != previousNextId else { return }
        if let previousNextId {
            NextTrackPrimer.shared.invalidate(videoId: previousNextId)
        }
        cancelScheduledNextPrepare()
        nearEndPrepareVerifiedVideoId = nil
        lastNearEndPrepareCheckAt = nil
        if let previousNextId, previousNextId != nextId {
            PlaybackPreparer.shared.invalidate(videoId: previousNextId)
        }
        guard !isPlayingHLS,
              let currentId = nowPlaying?.videoId,
              let next = nextPrepareQueueItem(),
              !next.isLive
        else { return }
        PlayProbe.log(
            "prepare.play_next",
            videoId: next.videoId,
            "after=\(currentId)"
        )
        scheduleNextTrackPrepare(afterCurrentVideoId: currentId)
    }

    /// Reconcile stream prepare and AVPlayerItem prime after repeat/shuffle changes.
    private func rescheduleNextTrackPreparation(previousTargetId: String?) {
        cancelScheduledNextPrepare()
        nearEndPrepareVerifiedVideoId = nil
        lastNearEndPrepareCheckAt = nil

        let next = nextPrepareQueueItem()
        let nextId = next?.videoId
        if let previousTargetId, previousTargetId != nextId {
            PlaybackPreparer.shared.invalidate(videoId: previousTargetId)
        }

        guard let currentId = nowPlaying?.videoId,
              player?.currentItem?.status == .readyToPlay,
              let next,
              !next.isLive
        else { return }

        PlayProbe.log(
            "prepare.mode_change",
            videoId: next.videoId,
            "repeat=\(repeatMode.rawValue) shuffle=\(shuffleEnabled)"
        )
        scheduleNextTrackPrepare(afterCurrentVideoId: currentId)
    }

    /// Local files and tracks brought in from another source. Playback must not resolve them.
    private func isImportedLocalTrack(_ videoId: String) -> Bool {
        if LocalTrackID.isLocal(videoId) { return true }
        if libraryStore?.track(id: videoId)?.isImportedLocally == true { return true }
        return macSavePlaybackURL(videoId: videoId) != nil
    }

    /// File received from Mac for this catalog song. The playlist row keeps its original id.
    private func macSavePlaybackURL(videoId: String) -> URL? {
        guard !videoId.isEmpty, !LocalTrackID.isLocal(videoId),
              let transferred = libraryStore?.importedTrack(remoteURI: MacSaveLink.uri(for: videoId))
        else { return nil }
        return LocalMediaStore.shared.audioURL(
            trackId: transferred.trackId,
            relativePath: transferred.localRelativePath
        )
    }

    /// Prepare next VOD resolve, then prime its AVPlayerItem when ready.
    /// The current URL is already in hand, so this may start before `readyToPlay`.
    private func scheduleNextTrackPrepare(afterCurrentVideoId currentId: String) {
        // Live HLS current track: skip (bridge busy / next may also be live).
        if isPlayingHLS { return }
        guard let next = nextPrepareQueueItem(), !next.isLive else { return }
        guard !isImportedLocalTrack(next.videoId) else { return }
        let nextId = next.videoId
        if scheduledNextPrepareVideoId == nextId, nextPrepareScheduleTask != nil {
            return
        }
        cancelScheduledNextPrepare()
        scheduledNextPrepareVideoId = nextId
        nextPrepareScheduleTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard self.nowPlaying?.videoId == currentId,
                  !self.isPlayingHLS,
                  let stillNext = self.nextPrepareQueueItem(),
                  stillNext.videoId == nextId,
                  !stillNext.isLive
            else {
                self.releaseNextPrepareIfStill(nextId)
                return
            }
            PlayProbe.log(
                "prepare.schedule",
                videoId: nextId,
                "afterReady current=\(currentId)"
            )
            PlaybackPreparer.shared.prepare(videoId: nextId, preferLiveHLS: false)
            await self.primeNextTrackIfPossible(videoId: nextId, currentId: currentId)
        }
    }

    private func primeNextTrackIfPossible(
        videoId nextId: String,
        currentId: String,
        bufferAhead: Bool = false
    ) async {
        guard let playback = await PlaybackPreparer.shared.waitUntilReady(videoId: nextId)
        else { return }
        guard !Task.isCancelled else { return }
        guard nowPlaying?.videoId == currentId else { return }
        guard nextPrepareQueueItem()?.videoId == nextId else { return }
        let snapshot = PlaybackPreparer.shared.readySnapshot(videoId: nextId)
        let resolved = snapshot?.playback ?? playback
        #if targetEnvironment(macCatalyst)
        savePreparedNextTrack(resolved)
        #endif
        NextTrackPrimer.shared.prime(
            videoId: nextId,
            playback: resolved,
            resolvedAt: snapshot?.resolvedAt ?? Date(),
            expireAt: snapshot?.expireAt ?? PlaybackPreparer.expireDate(from: playback),
            preferAudio: false,
            bufferAhead: bufferAhead
        )
    }

    private func nextPrimeMatchesMode(videoId: String, playback: VideoPlayback) -> Bool {
        guard let url = PlaybackFormatSelector.playbackURL(in: playback, preferAudio: false) else {
            return false
        }
        return NextTrackPrimer.shared.bufferedURL(videoId: videoId) == url
    }

    /// The next opening buffers the muxed stream. Audio mode plays that same stream behind the cover.
    private func reprimeNextTrackForCurrentMode() {
        guard !isPlayingHLS else { return }
        guard let currentId = nowPlaying?.videoId else { return }
        guard let next = nextPrepareQueueItem(), !next.isLive else { return }
        guard !isImportedLocalTrack(next.videoId) else { return }
        NextTrackPrimer.shared.invalidate(videoId: next.videoId)
        nearEndPrepareVerifiedVideoId = nil
        let remaining = durationSeconds - positionSeconds
        #if targetEnvironment(macCatalyst)
        let bufferAhead = false
        #else
        let bufferAhead = remaining.isFinite && remaining > 0 && remaining <= 30
        #endif
        cancelScheduledNextPrepare()
        let nextId = next.videoId
        scheduledNextPrepareVideoId = nextId
        nextPrepareScheduleTask = Task { [weak self] in
            guard let self else { return }
            PlaybackPreparer.shared.prepare(videoId: nextId, preferLiveHLS: false)
            await self.primeNextTrackIfPossible(
                videoId: nextId,
                currentId: currentId,
                bufferAhead: bufferAhead
            )
        }
    }

    #if targetEnvironment(macCatalyst)
    /// Mac keeps the resolved URL alive by writing the file immediately.
    private func savePreparedNextTrack(_ playback: VideoPlayback) {
        guard PlaybackStorePolicy.allowsDirectKickoffPlayback else { return }
        let item = nextPrepareQueueItem()
        MacSongSaveDownloads.startPrepared(
            playback: playback,
            title: item?.title ?? playback.title,
            channelName: item?.channelName ?? playback.channelName,
            thumbnailURL: item?.thumbnailURL ?? playback.thumbnailURL,
            libraryStore: libraryStore
        )
    }
    #endif

    /// The early start bailed before resolve. A later ready callback may try the same next song.
    private func releaseNextPrepareIfStill(_ nextId: String) {
        guard scheduledNextPrepareVideoId == nextId else { return }
        nextPrepareScheduleTask = nil
        scheduledNextPrepareVideoId = nil
    }

    private func cancelScheduledNextPrepare() {
        nextPrepareScheduleTask?.cancel()
        nextPrepareScheduleTask = nil
        scheduledNextPrepareVideoId = nil
    }

    #if targetEnvironment(macCatalyst)
    /// The progressive URL currently open in the player, when this video is the one playing.
    func macPlaybackStreamSource() -> MacPlaybackStreamSource? {
        guard let ctx = playbackStoreContext, nowPlaying?.videoId == ctx.videoId else { return nil }
        let item = nowPlaying
        return MacPlaybackStreamSource(
            videoId: ctx.videoId,
            streamURL: ctx.streamURL,
            itag: ctx.itag,
            mimeType: ctx.mimeType,
            title: item?.title ?? "",
            channelName: item?.channelName ?? "",
            thumbnailURL: item?.thumbnailURL,
            durationSeconds: pendingResolvedDurationSeconds
        )
    }
    #endif

    /// Save the song that is playing. Playlist songs start immediately; others wait for the save threshold.
    private func checkPlaybackStoreThreshold(position: Double, duration: Double?) {
        #if targetEnvironment(macCatalyst)
        guard PlaybackStorePolicy.allowsDirectKickoffPlayback,
              !playbackStoreThresholdMet,
              !isPlayingHLS,
              let duration,
              duration.isFinite,
              duration > 0,
              position.isFinite,
              position / duration >= Double(MacPlaybackSaveStore.startPercent) / 100,
              let ctx = playbackStoreContext,
              ctx.videoId == nowPlaying?.videoId,
              PlaybackStorePolicy.isStorableDuration(seconds: duration)
        else { return }
        #else
        guard PlaybackStorePolicy.isPhoneOnlineSaveEnabled,
              !playbackStoreThresholdMet,
              !isPlayingHLS,
              let ctx = playbackStoreContext,
              ctx.videoId == nowPlaying?.videoId,
              PlaybackStorePolicy.isStorableDuration(seconds: duration)
        else { return }
        let playlistSong = libraryStore?.isInPhoneOnlineSavePlaylist(videoId: ctx.videoId) == true
        guard playlistSong || PlaybackStorePolicy.phoneOnlineSaveThresholdMet(position: position, duration: duration)
        else { return }
        #endif

        playbackStoreThresholdMet = true
        let videoId = ctx.videoId
        let streamURL = ctx.streamURL
        let itag = ctx.itag
        let mimeType = ctx.mimeType
        let progressText: String = {
            guard let duration, duration > 0 else { return "pos=\(Int(position.rounded()))s" }
            return "progress=\(Int((position / duration * 100).rounded()))% pos=\(Int(position.rounded()))s"
        }()
        PlayProbe.log(
            SaltedLiteral.probeSchedule,
            videoId: videoId,
            "itag=\(itag) \(progressText)"
        )
        let thumbnailURL = nowPlaying?.thumbnailURL
        Task {
            #if targetEnvironment(macCatalyst)
            let saved = await PlaybackMediaStore.shared.schedulePersist(
                videoId: videoId,
                sourceURL: streamURL,
                itag: itag,
                mimeType: mimeType,
                thumbnailURL: thumbnailURL
            )
            let saved = await PlaybackMediaStore.shared.savedSnapshots()
            await MainActor.run {
                self.libraryStore?.syncOfflinePlaylist(saved: saved)
                if saved {
                    MacSavedMediaIndex.shared.includeSaved([videoId])
                }
                self.applySavedCoverToNowPlayingIfNeeded(videoId: videoId)
            }
            #else
            guard await PlaybackNetworkReachability.isConnected() else {
                await MainActor.run { self.playbackStoreThresholdMet = false }
                return
            }
            await self.libraryStore?.refreshPhoneOnlineSaveRetention()
            let saved = await PlaybackMediaStore.shared.schedulePhoneOnlineSavePersist(
                videoId: videoId,
                sourceURL: streamURL,
                itag: itag,
                mimeType: mimeType,
                thumbnailURL: thumbnailURL
            )
            await MainActor.run {
                if saved {
                    self.applySavedCoverToNowPlayingIfNeeded(videoId: videoId)
                } else if self.nowPlaying?.videoId == videoId {
                    self.playbackStoreThresholdMet = false
                }
            }
            #endif
        }
    }

    /// Swap remote artwork for the on-disk cover once the Mac save finishes.
    private func applySavedCoverToNowPlayingIfNeeded(videoId: String) {
        guard nowPlaying?.videoId == videoId,
              let cover = PlaybackSavedCover.resolveURL(videoId: videoId),
              let playing = nowPlaying
        else { return }
        if playing.thumbnailURL == cover { return }
        let updated = NowPlayingItem(
            videoId: playing.videoId,
            title: playing.title,
            channelName: playing.channelName,
            thumbnailURL: cover,
            durationText: playing.durationText,
            channelId: playing.channelId,
            channelAvatarURL: playing.channelAvatarURL
        )
        nowPlaying = updated
        loadArtworkIfNeeded(for: updated)
        updateNowPlayingInfo()
        publishPhoneWidgetSnapshot(force: true)
    }

    /// During the final minute, ensure next resolve is fresh and its AVPlayerItem is primed.
    private func checkNextPrepareNearEnd(position: Double, duration: Double?) {
        guard !isPlayingHLS,
              let duration,
              duration.isFinite,
              duration > 0,
              position.isFinite,
              duration - position <= 60,
              let next = nextPrepareQueueItem(),
              !next.isLive,
              !isImportedLocalTrack(next.videoId)
        else { return }

        let nextId = next.videoId
        let remaining = duration - position
        if remaining <= 32 {
            struct HandoffNearEndLog { static var last = Date.distantPast }
            let now = Date()
            if now.timeIntervalSince(HandoffNearEndLog.last) > 2 {
                HandoffNearEndLog.last = now
                handoffProbe(
                    "nearEnd",
                    "remaining=\(Int(remaining)) pos=\(Int(position)) dur=\(Int(duration)) next=\(nextId) \(handoffItemSummary(player?.currentItem))"
                )
            }
        }
        #if targetEnvironment(macCatalyst)
        let bufferAhead = false
        if let snapshot = PlaybackPreparer.shared.readySnapshot(videoId: nextId),
           nextPrimeMatchesMode(videoId: nextId, playback: snapshot.playback),
           NextTrackPrimer.shared.isUsable(videoId: nextId)
        {
            nearEndPrepareVerifiedVideoId = nextId
            return
        }
        #else
        let bufferAhead = remaining <= 30
        if bufferAhead {
            // Fresh URL plus a muted paused player, so the next opening is in memory
            // before this song ends. Nothing is written to disk.
            PlaybackPreparer.shared.refreshForImminentPlayback(videoId: nextId, preferLiveHLS: false)
            if let snapshot = PlaybackPreparer.shared.readySnapshot(videoId: nextId),
               Date().timeIntervalSince(snapshot.resolvedAt) < PlaybackPreparer.imminentPlaybackMaxAge,
               nextPrimeMatchesMode(videoId: nextId, playback: snapshot.playback),
               NextTrackPrimer.shared.isBuffering(videoId: nextId)
            {
                nearEndPrepareVerifiedVideoId = nextId
                return
            }
        } else if remaining > 8 {
            PlaybackPreparer.shared.refreshForHandoff(videoId: nextId, preferLiveHLS: false)
            if let snapshot = PlaybackPreparer.shared.readySnapshot(videoId: nextId),
               Date().timeIntervalSince(snapshot.resolvedAt) < PlaybackPreparer.handoffMaxAge,
               nextPrimeMatchesMode(videoId: nextId, playback: snapshot.playback),
               NextTrackPrimer.shared.isUsable(videoId: nextId)
            {
                nearEndPrepareVerifiedVideoId = nextId
                return
            }
        }
        #endif

        let now = Date()
        if let last = lastNearEndPrepareCheckAt,
           now.timeIntervalSince(last) < 3
        {
            return
        }
        lastNearEndPrepareCheckAt = now

        if PlaybackPreparer.shared.ensureCompletedAndValid(
            videoId: nextId,
            preferLiveHLS: false
        ), let snapshot = PlaybackPreparer.shared.readySnapshot(videoId: nextId) {
            NextTrackPrimer.shared.prime(
                videoId: nextId,
                playback: snapshot.playback,
                resolvedAt: snapshot.resolvedAt,
                expireAt: snapshot.expireAt,
                preferAudio: false,
                bufferAhead: bufferAhead
            )
            if NextTrackPrimer.shared.isUsable(videoId: nextId) {
                nearEndPrepareVerifiedVideoId = nextId
            }
        } else if let currentId = nowPlaying?.videoId {
            nextPrepareScheduleTask?.cancel()
            nextPrepareScheduleTask = Task { [weak self] in
                await self?.primeNextTrackIfPossible(
                    videoId: nextId,
                    currentId: currentId,
                    bufferAhead: bufferAhead
                )
            }
        }
    }

    /// Seekable VOD/DVR window position; nil for open live edge (no restore).
    private func seekablePositionForQualitySwitch() -> Double? {
        guard let item = player?.currentItem else { return nil }
        let ranges = item.seekableTimeRanges.compactMap { $0.timeRangeValue }
        guard let range = ranges.last else { return nil }
        let start = range.start.seconds
        let end = (range.start + range.duration).seconds
        let pos = positionSeconds
        // Live edge: near end of window → don't seek (stay at live).
        if end.isFinite, end - pos < 8 { return nil }
        if pos.isFinite, pos > start + 1 { return pos }
        return nil
    }

    private func detachPlaybackObservers() {
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
    }

    private func observePlayerTimeControl(_ player: AVPlayer, expectedVideoId: String?) {
        timeControlObservation?.invalidate()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                // Ignore callbacks that still belong to a previous track.
                if let expectedVideoId, self.nowPlaying?.videoId != expectedVideoId { return }
                let waiting = player.reasonForWaitingToPlay?.rawValue ?? "-"
                self.handoffProbe(
                    "timeControl",
                    "status=\(player.timeControlStatus.rawValue) waiting=\(waiting) wantPlay=\(self.isPlaying) buffering=\(self.isBuffering) \(self.handoffItemSummary(player.currentItem))"
                )
                switch player.timeControlStatus {
                case .playing:
                    self.externalPauseSyncTask?.cancel()
                    self.didAttemptBackgroundResume = false
                    guard player.currentItem?.status == .readyToPlay else {
                        if self.isBuffering {
                            self.spinnerProbe("spinner.tc", "branch=playingNotReady")
                        }
                        return
                    }
                    if self.isBuffering {
                        self.spinnerProbe("spinner.tc", "branch=playingClear")
                    }
                    // First audible frames — hide the resolve/open spinner.
                    self.isBuffering = false
                    self.noteSuccessfulPlaybackIfNeeded(videoId: expectedVideoId)
                case .paused:
                    if player.currentItem?.status == .readyToPlay, !self.isPlaying {
                        if self.isBuffering {
                            self.spinnerProbe("spinner.tc", "branch=pausedClear")
                        }
                        self.isBuffering = false
                    } else if self.isBuffering,
                              self.isPlaying,
                              !self.isSeekInProgress,
                              !self.resumeAfterInterruption,
                              player.currentItem?.status == .readyToPlay
                    {
                        // Cold resume can leave the player paused after the item is ready
                        // while the spinner is still up and the play control is disabled.
                        self.spinnerProbe("spinner.tc", "branch=pausedResume")
                        self.resumePlayback()
                    } else if self.shouldResumeAudioAfterLayerLoss(player) {
                        self.spinnerProbe("spinner.tc", "branch=pausedLayer")
                        self.syncAudioSurfaceAnchor()
                        self.resumePlayback()
                    } else if self.isBuffering {
                        let why: String
                        if player.currentItem?.status != .readyToPlay {
                            why = "notReady"
                        } else if !self.isPlaying {
                            why = "notPlaying"
                        } else if self.isSeekInProgress {
                            why = "seeking"
                        } else {
                            why = "other"
                        }
                        self.spinnerProbe("spinner.tc", "branch=pausedHold why=\(why)")
                    }
                    // Another app (or the system) can stop AVPlayer without a clean
                    // interruption. Confirm it stayed paused, then match `isPlaying`.
                    self.scheduleExternalPauseWidgetSync()
                case .waitingToPlayAtSpecifiedRate:
                    self.externalPauseSyncTask?.cancel()
                @unknown default:
                    break
                }
            }
        }
    }

    private func observePlayerItem(_ item: AVPlayerItem, videoId: String?) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self else { return }
                switch item.status {
                case .unknown:
                    PlayProbe.log(
                        "avplayer.status",
                        videoId: videoId,
                        "unknown \(self.probeStreamDetailSuffix())"
                    )
                case .readyToPlay:
                    if let playing = self.nowPlaying, self.isImportedLocalTrack(playing.videoId) {
                        self.updateNowPlayingInfo()
                    }
                    PlayProbe.log(
                        "stream.ready",
                        videoId: videoId,
                        "duration=\(item.duration.seconds) \(self.probeStreamDetailSuffix())"
                    )
                    PlayProbe.log(
                        "avplayer.status",
                        videoId: videoId,
                        "readyToPlay duration=\(item.duration.seconds) openMs=\(self.probeStreamElapsedMs())"
                    )
                    if self.applyPendingAudioSeek(on: item) {
                        self.spinnerProbe("spinner.ready", "branch=audioSeekReplaced")
                        return
                    }
                    let hadPendingStart = self.pendingStartSeek
                    self.applyPendingStartSeek(on: item)
                    // Paused load: spinner can drop once the item is ready.
                    // Playing load: wait until `timeControlStatus == .playing`.
                    // A resume seek keeps the spinner up until playback actually continues.
                    if videoId == nil || self.nowPlaying?.videoId == videoId {
                        if !self.isSeekInProgress {
                            if !self.isPlaying || self.player?.timeControlStatus == .playing {
                                self.spinnerProbe(
                                    "spinner.ready",
                                    "branch=clear hadPending=\(hadPendingStart ?? -1)"
                                )
                                self.isBuffering = false
                            } else {
                                self.spinnerProbe(
                                    "spinner.ready",
                                    "branch=resume hadPending=\(hadPendingStart ?? -1)"
                                )
                                self.resumePlayback()
                            }
                        } else {
                            self.spinnerProbe(
                                "spinner.ready",
                                "branch=holdForSeek hadPending=\(hadPendingStart ?? -1)"
                            )
                        }
                        if self.isPlaying, self.player?.timeControlStatus == .playing {
                            self.noteSuccessfulPlaybackIfNeeded(videoId: videoId)
                        }
                    } else {
                        self.spinnerProbe("spinner.ready", "branch=staleVideo")
                    }
                    // Current media is open — only now prepare the next track.
                    if let videoId, self.nowPlaying?.videoId == videoId {
                        self.scheduleNextTrackPrepare(afterCurrentVideoId: videoId)
                    }
                case .failed:
                    let ns = item.error as NSError?
                    let underlying = (ns?.userInfo[NSUnderlyingErrorKey] as? NSError)
                        .map { "underlying=\($0.domain)/\($0.code) \($0.localizedDescription)" } ?? ""
                    let err = item.error?.localizedDescription ?? "unknown"
                    let flags = PlayProbe.networkFailFlags(item.error)
                    let isTimeout = PlayProbe.isNetworkTimeout(item.error)
                    guard item === self.player?.currentItem else { return }
                    if let videoId {
                        StreamResolver.shared.dropSavedPlayback(videoId: videoId)
                    }
                    if self.playsAudioOnly, self.currentItemUsesAudioLoader {
                        self.handoffProbe(
                            "audio.item.fail",
                            "code=\(ns?.code ?? -1) domain=\(ns?.domain ?? "-") \(flags) \(err) \(underlying)"
                        )
                        let position = max(self.audioResumePosition, self.positionSeconds)
                        if self.audioFedFromMuxed {
                            if self.fallbackAudioToVideo(position: position) { return }
                        } else if self.advanceAudioCandidate(reason: "item-failed", position: position) {
                            return
                        } else if self.openMuxedAsAudio(position: position) {
                            return
                        } else if self.fallbackAudioToVideo(position: position) {
                            return
                        }
                    }
                    PlayProbe.log(
                        "stream.fail",
                        videoId: videoId,
                        "\(flags) err=\(err) \(underlying) \(self.probeStreamDetailSuffix())"
                    )
                    PlayProbe.log(
                        "avplayer.status",
                        videoId: videoId,
                        "failed err=\(err) domain=\(ns?.domain ?? "") code=\(ns?.code ?? -1) \(flags) openMs=\(self.probeStreamElapsedMs()) \(underlying)"
                    )
                    // Fixed HLS variant failed → fall back to Auto (master).
                    if self.selectedHLSVariantID != nil, let master = self.currentHLSMasterURL {
                        PlayProbe.log(
                            "stream.rechain",
                            videoId: videoId,
                            "reason=hls_variant_fail → auto master=\(master.host ?? "?") \(flags)"
                        )
                        PlayProbe.log("hls.quality.fallback_auto", videoId: videoId, err)
                        self.selectedHLSVariantID = nil
                        self.lastError = nil
                        self.play(url: master, resumePlaying: true, seekTo: nil)
                        return
                    }
                    // Prepared URL expired / rejected → one fresh resolve.
                    if self.playingFromPrepare,
                       !self.preparePlaybackRetryUsed,
                       let videoId,
                       self.nowPlaying?.videoId == videoId
                    {
                        PlayProbe.log(
                            "stream.rechain",
                            videoId: videoId,
                            "reason=prepare_fail → reresolve \(flags) openMs=\(self.probeStreamElapsedMs())"
                        )
                        PlayProbe.log("prepare.playback_fail", videoId: videoId, err)
                        self.playingFromPrepare = false
                        self.preparePlaybackRetryUsed = true
                        self.lastError = nil
                        self.isBuffering = true
                        self.cancelScheduledNextPrepare()
                        PlaybackPreparer.shared.invalidate(videoId: videoId)
                        self.playCurrentQueueItem(allowPrepareConsume: false)
                        return
                    }
                    // googlevideo open timed out → one re-resolve to swap CDN host / URL.
                    if isTimeout,
                       !self.streamTimeoutReresolveUsed,
                       let videoId,
                       self.nowPlaying?.videoId == videoId
                    {
                        PlayProbe.log(
                            "stream.rechain",
                            videoId: videoId,
                            "reason=timeout → reresolve \(flags) openMs=\(self.probeStreamElapsedMs()) host=\(self.probeStreamURL?.host ?? "-")"
                        )
                        self.streamTimeoutReresolveUsed = true
                        self.playingFromPrepare = false
                        self.lastError = nil
                        self.isBuffering = true
                        self.cancelScheduledNextPrepare()
                        PlaybackPreparer.shared.invalidate(videoId: videoId)
                        NextTrackPrimer.shared.invalidate(videoId: videoId)
                        self.playCurrentQueueItem(allowPrepareConsume: false)
                        return
                    }
                    // Open/decode failed (e.g. OSStatus -12746) → one fresh resolve / CDN swap.
                    if !isTimeout,
                       !self.streamOpenReresolveUsed,
                       let videoId,
                       self.nowPlaying?.videoId == videoId
                    {
                        PlayProbe.log(
                            "stream.rechain",
                            videoId: videoId,
                            "reason=open_fail → reresolve \(flags) openMs=\(self.probeStreamElapsedMs()) host=\(self.probeStreamURL?.host ?? "-")"
                        )
                        self.streamOpenReresolveUsed = true
                        self.playingFromPrepare = false
                        self.lastError = nil
                        self.isBuffering = true
                        self.cancelScheduledNextPrepare()
                        PlaybackPreparer.shared.invalidate(videoId: videoId)
                        NextTrackPrimer.shared.invalidate(videoId: videoId)
                        self.playCurrentQueueItem(allowPrepareConsume: false)
                        return
                    }
                    PlayProbe.log(
                        "stream.rechain.skip",
                        videoId: videoId,
                        "reason=none fromPrepare=\(self.playingFromPrepare) prepareRetry=\(self.preparePlaybackRetryUsed) timeoutRetry=\(self.streamTimeoutReresolveUsed) openRetry=\(self.streamOpenReresolveUsed) hlsVariant=\(self.selectedHLSVariantID != nil) \(flags)"
                    )
                    if self.recoverColdStartWithoutSkip(videoId: videoId, reason: "item-failed") {
                        return
                    }
                    self.isBuffering = false
                    self.isPlaying = false
                    self.syncPausedState()
                    self.lastError = err
                    AppAnalytics.playFail(
                        videoId: videoId ?? "",
                        error: err,
                        retried: self.streamOpenReresolveUsed || self.streamTimeoutReresolveUsed || self.preparePlaybackRetryUsed
                    )
                    if self.tryAutoSkipOnFailure(
                        failedVideoId: videoId,
                        errorKind: Self.autoSkipErrorKind(err)
                    ) {
                        return
                    }
                    self.refreshRemoteCommandEnabled()
                @unknown default:
                    PlayProbe.log("avplayer.status", videoId: videoId, "other")
                }
            }
        }

        if let failObserver {
            NotificationCenter.default.removeObserver(failObserver)
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let err = error?.localizedDescription ?? "failedToPlayToEnd"
            let flags = PlayProbe.networkFailFlags(error)
            Task { @MainActor in
                PlayProbe.log(
                    "avplayer.failToEnd",
                    videoId: videoId,
                    "\(flags) err=\(err) \(self?.probeStreamDetailSuffix() ?? "")"
                )
                guard let self else { return }
                guard (note.object as? AVPlayerItem) === self.player?.currentItem else { return }
                if self.playsAudioOnly, self.currentItemUsesAudioLoader {
                    self.handoffProbe("audio.failToEnd", "\(flags) \(err)")
                    let position = max(self.audioResumePosition, self.positionSeconds)
                    if self.audioFedFromMuxed {
                        if self.fallbackAudioToVideo(position: position) { return }
                    } else if self.advanceAudioCandidate(reason: "fail-to-end", position: position) {
                        return
                    } else if self.openMuxedAsAudio(position: position) {
                        return
                    } else if self.fallbackAudioToVideo(position: position) {
                        return
                    }
                }
                if self.recoverColdStartWithoutSkip(videoId: videoId, reason: "fail-to-end") {
                    return
                }
                self.isBuffering = false
                self.isPlaying = false
                self.syncPausedState()
                self.lastError = err
                if self.tryAutoSkipOnFailure(
                    failedVideoId: videoId,
                    errorKind: Self.autoSkipErrorKind(err)
                ) {
                    return
                }
                self.refreshRemoteCommandEnabled()
            }
        }
    }

    /// Cold-start resume seek can fail before any audio. Stay on this song and open it from the start.
    @discardableResult
    private func recoverColdStartWithoutSkip(videoId: String?, reason: String) -> Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        guard coldStartHoldSong else { return false }
        coldStartHoldSong = false
        handoffProbe("cold.hold", "reason=\(reason) id=\(videoId ?? "-")")
        isSeekInProgress = false
        pendingStartSeek = nil
        lastError = nil
        needsLoginForPlayback = false
        guard let url = (player?.currentItem?.asset as? AVURLAsset)?.url else {
            isBuffering = false
            isPlaying = false
            syncPausedState()
            refreshRemoteCommandEnabled()
            return true
        }
        isBuffering = true
        isPlaying = true
        play(url: url, resumePlaying: true, seekTo: nil)
        return true
        #endif
    }

    /// Watch / remote relative volume (0…1). Applied to `AVPlayer.volume`.
    func setPlayerVolume(_ volume: Float) {
        let clamped = min(max(volume, 0), 1)
        if abs(playerVolume - clamped) > 0.001 {
            playerVolume = clamped
            UserDefaults.standard.set(clamped, forKey: Self.playerVolumeKey)
        }
        player?.volume = clamped
    }

    func togglePlayPause() {
        // After resolve/play failure (or cold restore with no item), retry loading.
        // Always go through `playCurrentQueueItem` so `isBuffering` shows the canvas spinner.
        let needsReload = lastError != nil
            || player == nil
            || player?.currentItem == nil
        spinnerProbe(
            "spinner.tap",
            "needsReload=\(needsReload) hasError=\(lastError != nil) hasPlayer=\(player != nil) hasItem=\(player?.currentItem != nil)"
        )
        if needsReload {
            guard nowPlaying != nil, !queue.isEmpty else { return }
            playCurrentQueueItem()
            return
        }
        if isPlaying {
            pause()
        } else {
            noteIntentionalPlay()
            isPlaying = true
            syncPlayingState()
            resumePlayback()
            persistSession(immediate: true)
        }
    }

    /// Pause without clearing queue / now playing (used by sleep timer).
    func pause() {
        guard player != nil else {
            if isPlaying {
                isPlaying = false
                syncPausedState()
            }
            return
        }
        guard isPlaying else { return }
        noteListenStatsTick()
        player?.pause()
        isPlaying = false
        persistHistoryProgressIfNeeded(force: true)
        syncPausedState()
        persistSession(immediate: true)
    }

    /// Start a wall-clock sleep timer (`nil` / `0` = Off).
    func setSleepTimer(minutes: Int?) {
        guard let minutes, minutes > 0 else {
            cancelSleepTimer()
            return
        }
        sleepTimerMinutes = minutes
        sleepTimerEndsAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
        progress.bumpSleepTimerTick()
        startSleepTimerTicker()
    }

    func cancelSleepTimer() {
        sleepTimerEndsAt = nil
        sleepTimerMinutes = nil
        sleepTimerCancellable?.cancel()
        sleepTimerCancellable = nil
    }

    func stop() {
        finalizeListenStats(completed: false, skipped: false)
        resolveTask?.cancel()
        cancelScheduledNextPrepare()
        PlaybackPreparer.shared.clear()
        playingFromPrepare = false
        preparePlaybackRetryUsed = false
        streamTimeoutReresolveUsed = false
        streamOpenReresolveUsed = false
        isSeekInProgress = false
        seekGeneration += 1
        clearHLSQualityState()
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkImage = nil
        artworkVideoId = nil
        artworkSourceURL = nil
        cancelSleepTimer()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        isPlaying = false
        isBuffering = false
        nowPlaying = nil
        captionTracks = []
        canToggleAudioVideo = false
        playsAudioOnly = false
        syncAudioSurfaceAnchor()
        resolvedFormats = []
        resolvedHLSManifestURL = nil
        queue = []
        queueIndex = 0
        sourcePlaylistId = nil
        originalOrder = nil
        // Keep shuffle/repeat mode preferences across stop (Android keeps them on clear of items
        // only when wiping session; clearing queue via end-of-list OFF also resets below).
        positionSeconds = 0
        durationSeconds = 0
        pendingSeekSeconds = 0
        pendingStartSeek = nil
        restoredSessionPendingFirstPlay = false
        restoredSessionPositionSeconds = 0
        syncPausedState()
        PlaybackSessionStore.clear()
    }

    /// End-of-queue with Repeat Off — mirrors Android `handlePlaybackEnded` clear path.
    private func stopAndClearQueueForRepeatOff() {
        finalizeListenStats(completed: false, skipped: false)
        resolveTask?.cancel()
        cancelScheduledNextPrepare()
        PlaybackPreparer.shared.clear()
        playingFromPrepare = false
        preparePlaybackRetryUsed = false
        streamTimeoutReresolveUsed = false
        streamOpenReresolveUsed = false
        isSeekInProgress = false
        seekGeneration += 1
        clearHLSQualityState()
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkImage = nil
        artworkVideoId = nil
        artworkSourceURL = nil
        cancelSleepTimer()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        isPlaying = false
        isBuffering = false
        nowPlaying = nil
        captionTracks = []
        canToggleAudioVideo = false
        playsAudioOnly = false
        syncAudioSurfaceAnchor()
        resolvedFormats = []
        resolvedHLSManifestURL = nil
        queue = []
        queueIndex = 0
        sourcePlaylistId = nil
        originalOrder = nil
        // Keep shuffle / repeat preferences across stop.
        positionSeconds = 0
        durationSeconds = 0
        pendingSeekSeconds = 0
        pendingStartSeek = nil
        restoredSessionPendingFirstPlay = false
        restoredSessionPositionSeconds = 0
        syncPausedState()
        PlaybackSessionStore.clear()
    }

    func seek(to seconds: Double, precise: Bool = true) {
        let upper = durationSeconds > 0 ? durationSeconds : seconds
        let clamped = min(max(0, seconds), upper)
        seekGeneration += 1
        let generation = seekGeneration
        isSeekInProgress = true
        positionSeconds = clamped
        updateNowPlayingInfo()

        guard let player else {
            isSeekInProgress = false
            if restoredSessionPendingFirstPlay {
                pendingSeekSeconds = clamped
                restoredSessionPositionSeconds = clamped
            }
            return
        }

        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        spinnerProbe("spinner.seek.begin", "to=\(clamped) gen=\(generation) precise=\(precise)")
        // Scrubbing stays exact. The opening resume seek must tolerate an empty buffer.
        let tolerance: CMTime = precise ? .zero : .positiveInfinity
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                guard generation == self.seekGeneration else {
                    self.spinnerProbe(
                        "spinner.seek.stale",
                        "gen=\(generation) current=\(self.seekGeneration) finished=\(finished)"
                    )
                    return
                }
                self.isSeekInProgress = false
                if finished {
                    let actual = player.currentTime().seconds
                    if actual.isFinite {
                        self.positionSeconds = actual
                    }
                    self.updateNowPlayingInfo()
                }
                if self.isPlaying {
                    self.spinnerProbe("spinner.seek.resume", "finished=\(finished) gen=\(generation)")
                    self.resumePlayback()
                } else {
                    self.spinnerProbe("spinner.seek.stayPaused", "finished=\(finished) gen=\(generation)")
                }
            }
        }
    }

    /// Relative seek for overlay skip controls (e.g. −15s / +30s). No-op for live HLS.
    func seekRelative(by deltaSeconds: Double) {
        guard !isPlayingHLS else { return }
        seek(to: positionSeconds + deltaSeconds)
    }

    private func applySpeed() {
        guard isPlaying else {
            player?.rate = 0
            return
        }
        resumePlayback()
    }

    /// A phone replay-save file can start only while the network is connected.
    private func stopPhoneOnlineSaveForMissingNetwork(videoId: String?) {
        resolveTask?.cancel()
        player?.pause()
        isBuffering = false
        isPlaying = false
        let reason = L("player.error.network_required")
        lastError = reason
        PlayProbe.log("play.fail", videoId: videoId, "phone save requires network")
        showPlaybackNotice(reason)
        syncPausedState()
        refreshRemoteCommandEnabled()
        persistSession(immediate: true)
    }

    /// Fragmented audio must wait on the buffer. A normal muxed stream, including audio
    /// mode, can start as soon as the player has data.
    private func resumePlayback() {
        guard let player else { return }
        if currentItemUsesAudioLoader {
            player.automaticallyWaitsToMinimizeStalling = true
            player.rate = playbackSpeed
        } else {
            player.playImmediately(atRate: playbackSpeed)
        }
        if listenStatsVideoId != nil, isPlaying, listenStatsTickAt == nil {
            listenStatsTickAt = Date()
        }
    }

    /// The visible player view is removed in audio mode. One resume covers the pause that causes.
    private func shouldResumeAudioAfterLayerLoss(_ player: AVPlayer) -> Bool {
        guard playsAudioOnly, isPlaying, !isSeekInProgress, !resumeAfterInterruption, !currentItemUsesAudioLoader else { return false }
        guard let item = player.currentItem, item.status == .readyToPlay else { return false }
        let id = ObjectIdentifier(item)
        guard audioLayerResumeItemID != id else { return false }
        let pos = item.currentTime().seconds
        let dur = item.duration.seconds
        if pos.isFinite, dur.isFinite, dur > 1, pos >= dur - 1.5 { return false }
        audioLayerResumeItemID = id
        return true
    }

    private func syncAudioSurfaceAnchor() {
        guard playsAudioOnly, let player else {
            audioSurfaceAnchor?.playerLayer.player = nil
            audioSurfaceAnchor?.removeFromSuperview()
            return
        }
        let anchor = audioSurfaceAnchor ?? AudioSurfaceAnchor(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        audioSurfaceAnchor = anchor
        anchor.isUserInteractionEnabled = false
        anchor.alpha = 0
        anchor.accessibilityElementsHidden = true
        anchor.isAccessibilityElement = false
        if anchor.playerLayer.player !== player {
            anchor.playerLayer.player = player
        }
        guard anchor.superview == nil else { return }
        guard let window = Self.anchorWindow else { return }
        window.addSubview(anchor)
    }

    private static var anchorWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private func configureAudioInterruptions() {
        let center = NotificationCenter.default
        if let interruptionObserver {
            center.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            center.removeObserver(routeChangeObserver)
        }
        if let secondaryAudioHintObserver {
            center.removeObserver(secondaryAudioHintObserver)
        }
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // Handle on this main-queue turn. A later `Task` loses the race with
            // `prepareForBackgroundPlayback`, which would `setActive` and keep playing.
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                self?.handleRouteChange(note)
            }
        }
        // With (or after) mixWithOthers, other apps may not send interruption — yield via this hint.
        secondaryAudioHintObserver = center.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleSecondaryAudioHint(note)
            }
        }
    }

    private func configureFullScreenAdObservers() {
        let center = NotificationCenter.default
        if let fullScreenAdPresentObserver {
            center.removeObserver(fullScreenAdPresentObserver)
        }
        if let fullScreenAdDismissObserver {
            center.removeObserver(fullScreenAdDismissObserver)
        }
        fullScreenAdPresentObserver = center.addObserver(
            forName: .ytliteFullScreenAdDidPresent,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.beginFullScreenAdPlaybackHold()
            }
        }
        fullScreenAdDismissObserver = center.addObserver(
            forName: .ytliteFullScreenAdDidDismiss,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.endFullScreenAdPlaybackHold()
                self?.resumeAfterExternalPresentationIfNeeded()
            }
        }
    }

    /// Video full-screen ads grab AVAudioSession; keep music playing underneath muted creatives.
    private func beginFullScreenAdPlaybackHold() {
        endFullScreenAdPlaybackHold()
        isFullScreenAdAudioHold = true
        activatePlaybackAudioSession(allowMixWithOthers: true)
        guard isPlaying else { return }
        resumePlayback()
        fullScreenAdKeepaliveCancellable = Timer.publish(every: 0.35, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                // Only fight OUR muted ad session — never keep mixing after the ad is gone.
                guard AdFullScreenCoordinator.isPresenting else {
                    self.endFullScreenAdPlaybackHold()
                    return
                }
                self.activatePlaybackAudioSession(allowMixWithOthers: true)
                guard self.isPlaying, let player = self.player else { return }
                if player.timeControlStatus != .playing || player.rate == 0 {
                    self.resumePlayback()
                }
            }
    }

    private func endFullScreenAdPlaybackHold() {
        fullScreenAdKeepaliveCancellable?.cancel()
        fullScreenAdKeepaliveCancellable = nil
        isFullScreenAdAudioHold = false
        if isPlaying {
            syncPlayingState()
        } else {
            syncPausedState()
        }
    }

    /// Full-screen ads take over AVAudioSession; resume music when the ad closes.
    private func resumeAfterExternalPresentationIfNeeded() {
        guard nowPlaying != nil, player != nil else { return }
        guard !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint else { return }
        let shouldResume = resumeAfterInterruption || isPlaying
        resumeAfterInterruption = false
        guard shouldResume else { return }
        isPlaying = true
        syncPlayingState()
        resumePlayback()
    }

    /// Photos / Files pickers often interrupt audio without `.shouldResume` — restore after dismiss/import.
    func resumeAfterSystemPickerIfNeeded(wasPlaying: Bool) {
        guard wasPlaying, nowPlaying != nil else { return }
        resumeAfterInterruption = false
        if AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint {
            resumeAfterSecondaryAudioSilence = true
            return
        }
        guard player != nil else { return }
        isPlaying = true
        syncPlayingState()
        resumePlayback()
        persistSession(immediate: true)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            interruptionPlayGeneration = intentionalPlayGeneration
            // Only keep playing under our own muted full-screen ad. Yield to every other interrupter
            // (YouTube / Safari / Podcasts / …) so two players never run at once.
            if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting {
                if isPlaying {
                    syncPlayingState()
                    resumePlayback()
                }
                return
            }
            if isFullScreenAdAudioHold {
                endFullScreenAdPlaybackHold()
            }
            // A launch sound interrupts and ends quickly. A sustained interruption
            // means the other app still holds the session. Exclusive playback does
            // not set the secondary-audio hint, so that hint cannot be required.
            interruptionYieldTask?.cancel()
            interruptionYieldTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                guard resumeAfterInterruption else { return }
                yieldToOtherApp()
            }
        case .ended:
            if let until = suppressInterruptionResumeUntil, Date() < until {
                return
            }
            interruptionYieldTask?.cancel()
            if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting {
                if resumeAfterInterruption || isPlaying {
                    isPlaying = true
                    syncPlayingState()
                    resumePlayback()
                }
                resumeAfterInterruption = false
                return
            }
            // The other app let go of the session. Stay paused until the user taps play.
            resumeAfterInterruption = false
            guard intentionalPlayGeneration == interruptionPlayGeneration else { return }
            if isPlaying {
                player?.pause()
                isPlaying = false
                persistHistoryProgressIfNeeded(force: true)
                persistSession(immediate: true)
            }
            syncPausedState()
        @unknown default:
            break
        }
    }

    /// Other media apps often mix instead of interrupting; honor the secondary-audio silence hint.
    private func handleSecondaryAudioHint(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: typeValue)
        else { return }
        switch type {
        case .begin:
            // Never yield to secondary silence during our muted ad hold.
            // A launch sound can set this hint for a moment; the background
            // watcher releases the session only if the hint stays.
            guard !isFullScreenAdAudioHold else { return }
            resumeAfterSecondaryAudioSilence = isPlaying
        case .end:
            // The other app stopped. Stay paused until the user taps play.
            resumeAfterSecondaryAudioSilence = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
              reason == .oldDeviceUnavailable
        else { return }
        // Only pause when a headphone-class output was removed — not when leaving the
        // built-in speaker for newly connected headphones / AirPods (also fires this reason).
        let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
            as? AVAudioSessionRouteDescription
        guard let previous, previous.outputs.contains(where: Self.isHeadphoneClassOutput) else {
            return
        }
        pause()
        updateNowPlayingInfo()
    }

    private static func isHeadphoneClassOutput(_ output: AVAudioSessionPortDescription) -> Bool {
        switch output.portType {
        case .headphones,
             .bluetoothA2DP,
             .bluetoothLE,
             .bluetoothHFP,
             .usbAudio,
             .carAudio:
            return true
        default:
            return false
        }
    }

    private func attachTimeObserver() {
        guard let player else { return }
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let duration: Double? = {
                    guard let d = player.currentItem?.duration.seconds, d.isFinite else { return nil }
                    return d
                }()
                if let duration {
                    self.progress.setDuration(duration)
                }
                if let item = player.currentItem, self.applyPendingAudioSeek(on: item) {
                    return
                }
                if self.playsAudioOnly, time.seconds > 3 {
                    self.spuriousAudioEndCount = 0
                }
                // During an in-flight seek, `currentTime` often still reports the old
                // position (especially when scrubbing past the buffered range).
                if !self.isSeekInProgress {
                    let position = time.seconds.isFinite ? time.seconds : 0
                    self.progress.setPosition(position)
                    self.checkNextPrepareNearEnd(position: position, duration: duration)
                    self.checkPlaybackStoreThreshold(position: position, duration: duration)
                    self.noteListenStatsTick()
                    self.persistHistoryProgressIfNeeded(force: false)
                    self.noteLibrarySavePrompt(position: position, duration: duration)
                }
                self.checkSleepTimerExpired()
                self.updateNowPlayingElapsedIfNeeded()
                self.persistPlaybackPositionIfNeeded()
            }
        }
    }

    /// Offer a one-tap library save after this song has actually been playing.
    private func noteLibrarySavePrompt(position: Double, duration: Double?) {
        guard let videoId = nowPlaying?.videoId, !videoId.isEmpty else { return }
        guard successfulPlaybackRecordedVideoId == videoId else { return }
        let resolvedDuration = duration ?? durationSeconds
        LibrarySavePromptStore.shared.notePlayback(
            videoId: videoId,
            position: position,
            duration: resolvedDuration,
            isPlaying: isPlaying,
            isFavorite: isFavorite
        )
    }

    /// Writes listen position into `UserTrackLastPlayed` for History progress bars.
    private func persistHistoryProgressIfNeeded(force: Bool) {
        guard let videoId = nowPlaying?.videoId, !videoId.isEmpty else { return }
        guard successfulPlaybackRecordedVideoId == videoId else { return }
        let progressMs = Int64(max(0, positionSeconds) * 1000)
        guard progressMs > 0 else { return }
        let now = Date()
        if !force {
            let sameTrack = lastHistoryProgressVideoId == videoId
            if sameTrack, now.timeIntervalSince(lastHistoryProgressPersistAt) < 5 {
                return
            }
        }
        lastHistoryProgressPersistAt = now
        lastHistoryProgressVideoId = videoId
        noteListenStatsTick()
        libraryStore?.updateLastPlayedProgress(trackId: videoId, progressMs: progressMs)
        if force {
            libraryStore?.flushLastPlayedProgressForSync()
        }
    }

    private func startSleepTimerTicker() {
        sleepTimerCancellable?.cancel()
        sleepTimerCancellable = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] now in
                guard let self else { return }
                self.progress.bumpSleepTimerTick(now)
                self.checkSleepTimerExpired()
            }
    }

    private func checkSleepTimerExpired() {
        guard let sleepTimerEndsAt else { return }
        guard Date() >= sleepTimerEndsAt else { return }
        pause()
        cancelSleepTimer()
        YTLiteAccessibility.announce(L("a11y.announce.sleep_ended"))
    }

    private func beginListenStats(videoId: String) {
        guard !videoId.isEmpty else { return }
        if listenStatsVideoId == videoId { return }
        finalizeListenStats(completed: false, skipped: true)
        listenStatsVideoId = videoId
        listenStatsTickAt = Date()
        listenStatsListenedMs = 0
        listenStatsMaxPosition = max(0, positionSeconds)
        let source = libraryStore?.track(id: videoId)?.sourceKind
            ?? (LocalTrackID.isLocal(videoId) ? ImportSourceKind.local.rawValue : ImportSourceKind.youtube.rawValue)
        listenStatsSourceKind = source
        libraryStore?.beginListenSession(trackId: videoId, sourceKind: source)
    }

    private func noteListenStatsTick() {
        guard let videoId = listenStatsVideoId, videoId == nowPlaying?.videoId else { return }
        listenStatsMaxPosition = max(listenStatsMaxPosition, positionSeconds)
        let now = Date()
        if let last = listenStatsTickAt {
            let delta = now.timeIntervalSince(last)
            if delta > 0, delta < 30 {
                listenStatsListenedMs += Int64((delta * 1000).rounded())
            }
        }
        listenStatsTickAt = isPlaying ? now : nil
    }

    private func finalizeListenStats(completed: Bool, skipped: Bool) {
        noteListenStatsTick()
        guard let videoId = listenStatsVideoId else { return }
        let duration = max(durationSeconds, 0)
        let ratio: Double
        if completed {
            ratio = 1
        } else if duration > 0 {
            ratio = min(1, max(0, listenStatsMaxPosition / duration))
        } else {
            ratio = 0
        }
        libraryStore?.finishListenSession(
            trackId: videoId,
            listenedMs: listenStatsListenedMs,
            completionRatio: ratio,
            completed: completed,
            skipped: skipped,
            sourceKind: listenStatsSourceKind
        )
        listenStatsVideoId = nil
        listenStatsTickAt = nil
        listenStatsListenedMs = 0
        listenStatsMaxPosition = 0
    }

    /// Record history / gates only after AVPlayer is actually playing (not resolve-only).
    private func noteSuccessfulPlaybackIfNeeded(videoId: String?) {
        guard let videoId, !videoId.isEmpty else { return }
        guard videoId == nowPlaying?.videoId else { return }
        guard successfulPlaybackRecordedVideoId != videoId else { return }
        successfulPlaybackRecordedVideoId = videoId
        #if !targetEnvironment(macCatalyst)
        coldStartHoldSong = false
        #endif
        resetAutoSkipStreak()
        guard let playing = nowPlaying else { return }

        let openMs = probeStreamElapsedMs()
        AppAnalytics.playStart(videoId: videoId, openMs: openMs, source: analyticsPlaySource)

        let playedBefore = libraryStore?.successfullyPlayedSongCount() ?? 0
        libraryStore?.recordPlayback(
            playing,
            durationSeconds: pendingResolvedDurationSeconds,
            progressMs: Int64(max(0, positionSeconds) * 1000)
        )
        beginListenStats(videoId: videoId)
        resolveFailureCounts[videoId] = nil
        ReviewPromptCoordinator.shared.recordSuccessfulPlay(videoId: videoId)
        refreshFavoriteState()
        persistSession(immediate: true)

        let store = libraryStore
        Task { @MainActor in
            AdEligibility.refreshInventoryIfEligible()
            let playedAfter = store?.successfullyPlayedSongCount() ?? 0
            if playedBefore < DailyListenNotificationScheduler.minimumSongCount,
               playedAfter >= DailyListenNotificationScheduler.minimumSongCount {
                await DailyListenNotificationScheduler.refresh(using: store)
            }
        }
    }

    private func attachEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                // The muted preload player also owns an item. Only the item
                // actually playing should advance the queue.
                let ended = note.object as? AVPlayerItem
                let isCurrent = ended === self.player?.currentItem
                self.handoffProbe(
                    "end.notify",
                    "isCurrent=\(isCurrent) rate=\(self.player?.rate ?? -1) \(self.handoffItemSummary(ended))"
                )
                guard isCurrent else { return }
                if self.playsAudioOnly, self.currentItemUsesAudioLoader {
                    self.handleAudioItemEnded(ended)
                    return
                }
                self.handlePlaybackEnded()
            }
        }
    }

    /// Logs a spinner that stays up, then gives up if resolve never opens an item.
    /// Filter Console with `YTLite.Handoff` and `spinner.`.
    private func noteSpinnerFlagChanged() {
        spinnerProbe(isBuffering ? "spinner.on" : "spinner.off")
        spinnerWatchTask?.cancel()
        spinnerWatchTask = nil
        let stillCold = spinnerProbeCold
        if !isBuffering {
            spinnerProbeCold = false
        }
        guard isBuffering else { return }
        let generation = resolveGeneration
        let started = PlayProbe.now()
        let cold = stillCold
        spinnerWatchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.isBuffering, self.resolveGeneration == generation else { return }
            self.spinnerProbe(
                "spinner.stuck",
                "afterMs=\(PlayProbe.ms(since: started)) cold=\(cold ? 1 : 0) \(self.handoffItemSummary(self.player?.currentItem))"
            )
            // Past a full bridge wait plus one invoke. Still no item means resolve never finished.
            try? await Task.sleep(nanoseconds: 42_000_000_000)
            guard !Task.isCancelled else { return }
            self.giveUpResolveThatNeverOpened(generation: generation)
        }
    }

    /// Resolve never handed the player an item. Stop the spinner and surface the failure.
    private func giveUpResolveThatNeverOpened(generation: Int) {
        guard isBuffering, resolveGeneration == generation else { return }
        guard player?.currentItem == nil else { return }
        let videoId = nowPlaying?.videoId
        PlayProbe.log("spinner.give_up", videoId: videoId, "no item")
        resolveGeneration += 1
        resolveTask?.cancel()
        detachPlaybackObservers()
        player?.pause()
        isBuffering = false
        isPlaying = false
        if lastError != nil {
            syncPausedState()
            refreshRemoteCommandEnabled()
            return
        }
        let attempts = (resolveFailureCounts[videoId ?? ""] ?? 0) + 1
        if let videoId {
            resolveFailureCounts[videoId] = attempts
        }
        let reason = L("player.error.resolve_failed")
        lastError = reason
        if attempts >= 2, tryAutoSkipOnFailure(
            failedVideoId: videoId,
            errorKind: "timeout"
        ) {
            showPlaybackNotice(Lf("playback.skipped_reason", reason))
            return
        }
        showPlaybackNotice(reason)
        syncPausedState()
        refreshRemoteCommandEnabled()
    }

    /// Observe-only snapshot of the flags that keep the canvas spinner up.
    private func spinnerProbe(_ stage: String, _ extra: String = "") {
        let item = player?.currentItem
        let status = item?.status.rawValue ?? -1
        let timeControl = player?.timeControlStatus.rawValue ?? -1
        let waiting = player?.reasonForWaitingToPlay?.rawValue ?? "-"
        let rate = player?.rate ?? -1
        let pendingStart = pendingStartSeek ?? -1
        handoffProbe(
            stage,
            "cold=\(spinnerProbeCold ? 1 : 0) buffering=\(isBuffering) playing=\(isPlaying) seek=\(isSeekInProgress) pendingStart=\(pendingStart) pendingSeek=\(pendingSeekSeconds) status=\(status) tc=\(timeControl) rate=\(rate) waiting=\(waiting) audio=\(playsAudioOnly ? 1 : 0) \(extra)"
        )
    }

    /// Diagnostic only. Filter Console with `YTLite.Handoff`.
    private func handoffProbe(_ stage: String, _ detail: String) {
        let videoId = nowPlaying?.videoId ?? "-"
        print("[YTLite.Handoff] [\(stage)] id=\(videoId) \(detail)")
    }

    private func handoffItemSummary(_ item: AVPlayerItem?) -> String {
        guard let item else { return "item=nil" }
        let pos = item.currentTime().seconds
        let dur = item.duration.seconds
        let loaded = item.loadedTimeRanges.map { value -> String in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = start + range.duration.seconds
            return String(format: "%.1f-%.1f", start, end)
        }.joined(separator: ",")
        let error = (item.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-"
        return String(
            format: "pos=%.2f dur=%.2f status=%d loaded=[%@] err=%@",
            pos,
            dur,
            item.status.rawValue,
            loaded,
            error
        )
    }

    /// Android `GlobalPlaybackViewModel.handlePlaybackEnded`.
    private func handlePlaybackEnded() {
        if let videoId = nowPlaying?.videoId {
            AppAnalytics.playComplete(videoId: videoId, source: analyticsPlaySource)
        }
        finalizeListenStats(completed: true, skipped: false)
        if loginPromptAfterSongEnds {
            loginPromptAfterSongEnds = false
            loginPromptPausedQueue = true
            needsLoginForPlayback = true
            isPlaying = false
            syncPausedState()
            return
        }
        let store = libraryStore
        Task { await DailyListenNotificationScheduler.askOnceAfterCompletedSong(using: store) }
        advanceAfterPlaybackEnded()
    }

    private func advanceAfterPlaybackEnded() {
        handoffProbe(
            "end.advance",
            "index=\(queueIndex)/\(queue.count) repeat=\(repeatMode.rawValue) buffering=\(isBuffering) \(handoffItemSummary(player?.currentItem))"
        )
        if repeatMode == .one {
            seek(to: 0)
            isPlaying = true
            syncPlayingState()
            resumePlayback()
            if let videoId = nowPlaying?.videoId {
                beginListenStats(videoId: videoId)
            }
            return
        }
        if queueIndex + 1 < queue.count {
            queueIndex += 1
            analyticsPlaySource = "auto_next"
            playCurrentQueueItem()
            return
        }
        if repeatMode == .all, !queue.isEmpty {
            queueIndex = 0
            analyticsPlaySource = "auto_next"
            playCurrentQueueItem()
            return
        }
        stopAndClearQueueForRepeatOff()
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                if !self.isPlaying { self.togglePlayPause() }
                return .success
            }
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                self.pause()
                return .success
            }
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                self.togglePlayPause()
                return .success
            }
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                guard self.hasNextInQueue else { return .commandFailed }
                self.playNext()
                return .success
            }
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                guard self.hasPreviousInQueue else { return .commandFailed }
                self.playPrevious()
                return .success
            }
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            Self.runOnMain {
                guard let self else { return .commandFailed }
                guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                    return .commandFailed
                }
                guard self.durationSeconds > 0 else { return .commandFailed }
                self.seek(to: event.positionTime)
                return .success
            }
        }
        refreshRemoteCommandEnabled()
    }

    /// Run remote-command work on the main actor before returning status to the system.
    private nonisolated static func runOnMain(
        _ body: @MainActor () -> MPRemoteCommandHandlerStatus
    ) -> MPRemoteCommandHandlerStatus {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        var status: MPRemoteCommandHandlerStatus = .commandFailed
        DispatchQueue.main.sync {
            status = MainActor.assumeIsolated(body)
        }
        return status
    }

    func refreshRemoteCommandEnabled() {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNextInQueue
        center.previousTrackCommand.isEnabled = hasPreviousInQueue
        center.changePlaybackPositionCommand.isEnabled = durationSeconds > 0
        center.playCommand.isEnabled = nowPlaying != nil
        center.pauseCommand.isEnabled = nowPlaying != nil
        center.togglePlayPauseCommand.isEnabled = nowPlaying != nil
    }

    /// Push latest Now Playing to the system (e.g. on entering background).
    func publishNowPlaying() {
        updateNowPlayingInfo()
    }

    /// Push Now Playing into the Home Screen / Lock Screen widget App Group.
    /// When `force` is true, also actively sync the same state to the Watch companion.
    func publishPhoneWidgetSnapshot(force: Bool = false, retry: Bool = true) {
        // Include artwork presence + source URL so resolve/metadata swaps refresh the widget.
        let artworkToken = artworkImage == nil ? "0" : "1"
        let artURL = artworkSourceURL?.absoluteString ?? nowPlaying?.thumbnailURL?.absoluteString ?? ""
        let signature = "\(nowPlaying?.videoId ?? "")|\(isPlaying)|\(nowPlaying?.title ?? "")|\(nowPlaying?.channelName ?? "")|\(artURL)|\(artworkToken)"
        guard force || signature != lastPhoneWidgetSignature else { return }
        lastPhoneWidgetSignature = signature
        PhoneWidgetSnapshotBridge.publish(
            videoId: nowPlaying?.videoId,
            title: nowPlaying?.title,
            artist: nowPlaying?.channelName,
            thumbnailURL: nowPlaying?.thumbnailURL,
            artwork: artworkImage,
            isPlaying: isPlaying,
            reloadImmediately: force,
            retry: retry
        )
        if force {
            WatchPlaybackHost.shared.syncFromPhone(force: true, retry: true)
        }
    }

    /// Keep AVAudioSession + AVPlayer alive when the app backgrounds (App Review checks this).
    /// When Picture in Picture is off, playback continues as audio-only (no floating video).
    func prepareForBackgroundPlayback() {
        guard nowPlaying != nil else { return }
        if UIApplication.shared.applicationState == .active {
            otherAppYieldTask?.cancel()
            otherAudioPlayingSince = nil
            guard isPlaying else { return }
            player?.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            syncPlayingState()
            if player?.timeControlStatus != .playing {
                resumePlayback()
            }
            return
        }
        // Already paused, including a yield while resigning active. Re-activating
        // here takes the session back, so the video app never gets it.
        guard isPlaying else { return }
        player?.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        // Another app already interrupted us. Activating again takes the route back.
        if resumeAfterInterruption {
            publishNowPlaying()
            scheduleOtherAppYieldWatch()
            return
        }
        // Already playing: do not call `setActive` again. That races the other
        // app and both stay audible, with no interruption delivered to us.
        if player?.timeControlStatus != .playing,
           !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint
        {
            activatePlaybackAudioSession(allowMixWithOthers: isFullScreenAdAudioHold)
            resumePlayback()
        }
        publishNowPlaying()
        scheduleOtherAppYieldWatch()
    }

    /// Pause locally, push that paused state, then release the session.
    /// Now Playing is ignored if the session is already inactive, so sync comes first.
    private func yieldToOtherApp() {
        if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting { return }
        otherAudioPlayingSince = nil
        // Do not arm an automatic resume. Playback stays paused until the user taps play.
        resumeAfterInterruption = false
        resumeAfterSecondaryAudioSilence = false
        if isPlaying {
            player?.pause()
            isPlaying = false
            persistHistoryProgressIfNeeded(force: true)
            persistSession(immediate: true)
        }
        syncPausedState()
    }

    /// Video apps often start seconds after we background. Keep watching the whole time.
    private func scheduleOtherAppYieldWatch() {
        otherAppYieldTask?.cancel()
        otherAppYieldTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                guard UIApplication.shared.applicationState != .active else { return }
                guard isPlaying else { return }
                noteOtherAppAudioIfNeeded()
            }
        }
    }

    /// While backgrounded and still playing, yield once another app's audio is really playing.
    private func noteOtherAppAudioIfNeeded() {
        guard isPlaying else {
            otherAudioPlayingSince = nil
            return
        }
        if let until = ignoreOtherAudioUntil, Date() < until {
            otherAudioPlayingSince = nil
            return
        }
        guard UIApplication.shared.applicationState != .active else {
            otherAudioPlayingSince = nil
            return
        }
        if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting { return }
        let session = AVAudioSession.sharedInstance()
        // `isOtherAudioPlaying` is also true for a game that only opens an audio
        // session. Release only after the silence hint has stayed, which is the
        // signal that the other app's audio should replace ours.
        guard session.secondaryAudioShouldBeSilencedHint else {
            otherAudioPlayingSince = nil
            return
        }
        let started = otherAudioPlayingSince ?? Date()
        otherAudioPlayingSince = started
        guard Date().timeIntervalSince(started) >= 1.5 else { return }
        otherAudioPlayingSince = nil
        yieldToOtherApp()
    }

    /// If playback is still stopped shortly after a pause signal, record it and
    /// push the widget. Brief `.paused` during seek / startup is ignored.
    private func scheduleExternalPauseWidgetSync() {
        guard isPlaying, !isSeekInProgress, !isFullScreenAdAudioHold, !isBuffering else { return }
        PhoneWidgetSnapshotBridge.leaseBackgroundTimeForWidgetReload()
        let generation = intentionalPlayGeneration
        externalPauseSyncTask?.cancel()
        externalPauseSyncTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            guard generation == intentionalPlayGeneration else { return }
            guard isPlaying, !isSeekInProgress, !isFullScreenAdAudioHold, !isBuffering else { return }
            guard player?.timeControlStatus == .paused else { return }
            guard UIApplication.shared.applicationState != .active else { return }
            // An open interruption owns the route. Resuming here calls setActive and takes it back.
            if resumeAfterInterruption {
                return
            }
            if AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint {
                yieldToOtherApp()
                return
            }
            // Switching apps often pauses AVPlayer for a moment. Releasing the
            // session here stops music that should keep playing in the background.
            guard !didAttemptBackgroundResume else { return }
            didAttemptBackgroundResume = true
            syncPlayingState()
            resumePlayback()
        }
    }

    private func noteIntentionalPlay() {
        intentionalPlayGeneration += 1
        externalPauseSyncTask?.cancel()
        interruptionYieldTask?.cancel()
        otherAudioPlayingSince = nil
        // A background yield must not undo a play or skip the user just started.
        ignoreOtherAudioUntil = Date().addingTimeInterval(2)
    }

    private func activatePlaybackAudioSession(allowMixWithOthers: Bool = false) {
        do {
            let session = AVAudioSession.sharedInstance()
            var options: AVAudioSession.CategoryOptions = [.allowAirPlay, .allowBluetoothA2DP]
            if allowMixWithOthers {
                options.insert(.mixWithOthers)
            }
            try session.setCategory(
                .playback,
                mode: .default,
                options: options
            )
            try session.setActive(true, options: [])
        } catch {
            #if DEBUG
            print("[YTLite.Playback] AVAudioSession activate failed: \(error)")
            #endif
        }
    }

    /// Release the session so the other app can take exclusive playback.
    private func deactivatePlaybackAudioSession() {
        guard !isFullScreenAdAudioHold else { return }
        suppressInterruptionResumeUntil = Date().addingTimeInterval(1.5)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            #if DEBUG
            print("[YTLite.Playback] AVAudioSession deactivate failed: \(error)")
            #endif
        }
    }

    private func updateNowPlayingInfo(publishWidget: Bool = true) {
        guard let nowPlaying else {
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            refreshRemoteCommandEnabled()
            publishPhoneWidgetSnapshot()
            return
        }
        loadArtworkIfNeeded(for: nowPlaying)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlaying.title,
            MPMediaItemPropertyArtist: nowPlaying.channelName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: positionSeconds,
            MPMediaItemPropertyPlaybackDuration: durationSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeed) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(playbackSpeed),
        ]
        if let artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in
                artworkImage
            }
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
        refreshRemoteCommandEnabled()
        if publishWidget {
            publishPhoneWidgetSnapshot()
        }
    }

    private func updateNowPlayingElapsedIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastNowPlayingElapsedWrite) >= 1 else { return }
        lastNowPlayingElapsedWrite = now
        updateNowPlayingElapsed()
    }

    /// Lightweight elapsed/rate refresh for the periodic time observer (avoids rebuilding artwork).
    private func updateNowPlayingElapsed() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, nowPlaying != nil else {
            updateNowPlayingInfo()
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = positionSeconds
        info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackSpeed) : 0
        let centerInfo = MPNowPlayingInfoCenter.default()
        centerInfo.nowPlayingInfo = info
        centerInfo.playbackState = isPlaying ? .playing : .paused
        // Duration may become available after readyToPlay; keep scrub command in sync.
        let center = MPRemoteCommandCenter.shared()
        let seekEnabled = durationSeconds > 0
        if center.changePlaybackPositionCommand.isEnabled != seekEnabled {
            refreshRemoteCommandEnabled()
        }
    }

    private func loadArtworkIfNeeded(for item: NowPlayingItem) {
        guard let url = PlaybackSavedCover.resolvedThumbnail(
            videoId: item.videoId,
            remote: item.thumbnailURL
        ) else {
            if artworkVideoId != item.videoId || artworkSourceURL != nil {
                artworkGeneration += 1
                artworkTask?.cancel()
                artworkTask = nil
                artworkImage = nil
                artworkSourceURL = nil
                artworkVideoId = item.videoId
            }
            return
        }
        let sameTrack = artworkVideoId == item.videoId
        let sameURL = artworkSourceURL == url
        if sameTrack, sameURL {
            if artworkImage != nil { return }
            if artworkTask != nil { return }
        } else {
            artworkGeneration += 1
            artworkTask?.cancel()
            artworkTask = nil
            artworkVideoId = item.videoId
            artworkSourceURL = url
            // Sync path so the same `updateNowPlayingInfo` publish that writes
            // the new videoId also writes cover bytes for the Home Screen widget.
            if let ready = Self.syncArtworkCandidate(videoId: item.videoId, url: url) {
                artworkImage = ready
                return
            }
            artworkImage = nil
        }
        artworkGeneration += 1
        let generation = artworkGeneration
        let videoId = item.videoId
        artworkTask = Task { [weak self] in
            let image = await ImageStore.shared.image(for: url, maxPixelSize: 640)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.artworkGeneration == generation,
                      self.nowPlaying?.videoId == videoId
                else { return }
                self.artworkImage = image
                self.artworkVideoId = videoId
                self.artworkSourceURL = url
                self.artworkTask = nil
                if image != nil {
                    self.updateNowPlayingInfo(publishWidget: false)
                    self.publishPhoneWidgetSnapshot(force: true, retry: false)
                }
            }
        }
    }

    /// Prefer an already-decoded cover so skip-to-next can update the widget immediately.
    private static func syncArtworkCandidate(videoId: String, url: URL) -> UIImage? {
        // Disk decode stays off the main thread. A miss is filled by the async load.
        _ = videoId
        return ImageStore.shared.memoryHit(url, maxPixelSize: 640)
    }

    // MARK: - Session persistence (Android PlaybackSessionStore)

    private func restoreSession() {
        guard let snapshot = PlaybackSessionStore.load(), !snapshot.items.isEmpty else { return }
        let items = snapshot.items.map { $0.toVideoItem() }
        queue = items
        queueIndex = snapshot.currentIndex.clamped(to: 0...(items.count - 1))
        sourcePlaylistId = snapshot.sourcePlaylistId
        repeatMode = snapshot.repeatMode
        shuffleEnabled = snapshot.shuffleEnabled
        originalOrder = snapshot.originalOrder?.map { $0.toVideoItem() }
        let item = queue[queueIndex]
        let catalog = libraryStore?.track(id: item.videoId)
        nowPlaying = NowPlayingItem(
            videoId: item.videoId,
            title: TrackTitle.preferred(item.title, catalog?.title ?? "", videoId: item.videoId),
            channelName: {
                let fromItem = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fromItem.isEmpty { return fromItem }
                return catalog?.primaryArtistName ?? ""
            }(),
            thumbnailURL: PlaybackSavedCover.resolvedThumbnail(
                videoId: item.videoId,
                remote: item.thumbnailURL
            ),
            durationText: item.durationText,
            channelId: snapshot.channelId ?? catalog?.primaryArtistId,
            channelAvatarURL: snapshot.channelAvatarURL.flatMap(URL.init(string:))
        )
        if let playing = nowPlaying {
            patchCurrentQueueItem(from: playing)
        }
        restoredSessionPositionSeconds = max(0, snapshot.positionSeconds)
        restoredSessionPendingFirstPlay = true
        durationSeconds = max(0, snapshot.durationSeconds)
        applyRestoredStartPreference()
        isPlaying = false
        isBuffering = false
        #if !targetEnvironment(macCatalyst)
        coldStartNeedsFreshResolve = true
        #endif
        handoffProbe(
            "spinner.restore",
            "index=\(queueIndex)/\(queue.count) pos=\(Int(positionSeconds)) dur=\(Int(durationSeconds)) pendingSeek=\(Int(pendingSeekSeconds)) fromStart=\(startLastSongFromBeginning ? 1 : 0)"
        )
        refreshFavoriteState()
        refreshSubscribeState()
        pushPlaybackSurfaces()
    }

    /// Re-apply catalogue titles after a library repair pass.
    func reenrichTitlesFromLibrary() {
        enrichRestoredPlaybackFromLibrary()
    }

    /// Re-apply Edit Info / custom metadata overlays onto the live queue + now playing.
    func refreshDisplayMetadataFromLibrary() {
        guard let store = libraryStore else { return }
        let metaById = Dictionary(
            uniqueKeysWithValues: store.allMetadata().map { ($0.trackId, $0) }
        )
        guard !queue.isEmpty || nowPlaying != nil else { return }

        var queueChanged = false
        let nextQueue: [VideoItem] = queue.map { item in
            let refreshed = store.displayItem(for: item, metaById: metaById)
            if refreshed.title != item.title
                || refreshed.channelName != item.channelName
                || refreshed.thumbnailURL != item.thumbnailURL
            {
                queueChanged = true
            }
            return refreshed
        }
        if queueChanged {
            queue = nextQueue
        }

        if let playing = nowPlaying {
            let base = VideoItem(
                videoId: playing.videoId,
                title: playing.title,
                channelName: playing.channelName,
                thumbnailURL: playing.thumbnailURL,
                channelAvatarURL: playing.channelAvatarURL,
                durationText: playing.durationText
            )
            let refreshed = store.displayItem(for: base, metaById: metaById)
            if refreshed.title != playing.title
                || refreshed.channelName != playing.channelName
                || refreshed.thumbnailURL != playing.thumbnailURL
            {
                nowPlaying = NowPlayingItem(
                    videoId: playing.videoId,
                    title: refreshed.title,
                    channelName: refreshed.channelName,
                    thumbnailURL: refreshed.thumbnailURL ?? playing.thumbnailURL,
                    durationText: playing.durationText ?? refreshed.durationText,
                    channelId: playing.channelId,
                    channelAvatarURL: playing.channelAvatarURL
                )
                updateNowPlayingInfo()
                publishPhoneWidgetSnapshot(force: true)
            }
        }

        if queueChanged {
            persistSession(immediate: true)
        }
    }

    /// When LibraryStore arrives after cold restore, replace videoId placeholders from the catalogue.
    private func enrichRestoredPlaybackFromLibrary() {
        guard let store = libraryStore, nowPlaying != nil, !queue.isEmpty else { return }
        queue = queue.map { item in
            guard let track = store.track(id: item.videoId) else { return item }
            let title = TrackTitle.preferred(item.title, track.title, videoId: item.videoId)
            let channel: String = {
                let fromItem = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fromItem.isEmpty { return fromItem }
                return track.primaryArtistName ?? ""
            }()
            let thumbnail = PlaybackSavedCover.resolvedThumbnail(
                videoId: item.videoId,
                remote: item.thumbnailURL ?? track.asVideoItem.thumbnailURL
            )
            guard title != item.title || channel != item.channelName || thumbnail != item.thumbnailURL else { return item }
            return VideoItem(
                videoId: item.videoId,
                title: title,
                channelName: channel,
                subtitle: item.subtitle,
                thumbnailURL: thumbnail,
                channelAvatarURL: item.channelAvatarURL,
                durationText: item.durationText ?? track.durationText,
                viewCountText: item.viewCountText,
                publishedTimeText: item.publishedTimeText,
                isLive: item.isLive
            )
        }
        if let playing = nowPlaying, queue.indices.contains(queueIndex) {
            let item = queue[queueIndex]
            guard item.videoId == playing.videoId else { return }
            let title = TrackTitle.preferred(playing.title, item.title, videoId: playing.videoId)
            let channel = playing.channelName.isEmpty ? item.channelName : playing.channelName
            let thumbnail = PlaybackSavedCover.resolvedThumbnail(
                videoId: playing.videoId,
                remote: playing.thumbnailURL ?? item.thumbnailURL
            )
            if title != playing.title || channel != playing.channelName || thumbnail != playing.thumbnailURL {
                nowPlaying = NowPlayingItem(
                    videoId: playing.videoId,
                    title: title,
                    channelName: channel,
                    thumbnailURL: thumbnail,
                    durationText: playing.durationText ?? item.durationText,
                    channelId: playing.channelId,
                    channelAvatarURL: playing.channelAvatarURL
                )
                updateNowPlayingInfo()
            }
        }
        persistSession(immediate: true)
    }

    private func patchCurrentQueueItem(from playing: NowPlayingItem) {
        guard queue.indices.contains(queueIndex) else { return }
        let old = queue[queueIndex]
        guard old.videoId == playing.videoId else { return }
        let title = TrackTitle.preferred(playing.title, old.title, videoId: playing.videoId)
        let channel = playing.channelName.isEmpty ? old.channelName : playing.channelName
        guard title != old.title
            || channel != old.channelName
            || playing.thumbnailURL != old.thumbnailURL
            || playing.durationText != old.durationText
        else { return }
        queue[queueIndex] = VideoItem(
            videoId: old.videoId,
            title: title,
            channelName: channel,
            subtitle: old.subtitle,
            thumbnailURL: playing.thumbnailURL ?? old.thumbnailURL,
            channelAvatarURL: playing.channelAvatarURL ?? old.channelAvatarURL,
            durationText: playing.durationText ?? old.durationText,
            viewCountText: old.viewCountText,
            publishedTimeText: old.publishedTimeText,
            isLive: old.isLive
        )
    }

    /// Flush session immediately (e.g. app backgrounding / kill).
    func flushSession() {
        persistHistoryProgressIfNeeded(force: true)
        persistSession(immediate: true)
    }

    private func persistPlaybackPositionIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastPositionPersistAt) >= 5 else { return }
        lastPositionPersistAt = now
        PlaybackSessionStore.savePosition(
            positionSeconds: persistedPositionSeconds,
            durationSeconds: durationSeconds,
            currentIndex: queueIndex
        )
    }

    private func persistSession(immediate: Bool) {
        _ = immediate
        writeSessionSnapshot()
        lastPositionPersistAt = Date()
        PlaybackSessionStore.savePosition(
            positionSeconds: persistedPositionSeconds,
            durationSeconds: durationSeconds,
            currentIndex: queueIndex
        )
    }

    /// Keep the saved resume point until the restored song is actually played.
    private var persistedPositionSeconds: Double {
        restoredSessionPendingFirstPlay ? restoredSessionPositionSeconds : positionSeconds
    }

    /// Restored last song: start at 0, or keep the saved resume point.
    private func applyRestoredStartPreference() {
        guard restoredSessionPendingFirstPlay else { return }
        if startLastSongFromBeginning {
            positionSeconds = 0
            pendingSeekSeconds = 0
        } else {
            positionSeconds = restoredSessionPositionSeconds
            pendingSeekSeconds = restoredSessionPositionSeconds
        }
    }

    private struct SessionSnapshotSignature: Equatable {
        var queueIds: [String]
        var queueThumbs: [String]
        var originalIds: [String]
        var sourcePlaylistId: String?
        var repeatMode: QueueRepeatMode
        var shuffleEnabled: Bool
        var channelId: String?
        var channelAvatarURL: String?
    }

    private func writeSessionSnapshot() {
        guard nowPlaying != nil, !queue.isEmpty else {
            savedPersistedQueueIds = []
            savedPersistedItems = []
            savedPersistedOriginalIds = []
            savedPersistedOriginal = nil
            lastSnapshotSignature = nil
            PlaybackSessionStore.clear()
            return
        }
        let signature = SessionSnapshotSignature(
            queueIds: queue.map(\.videoId),
            queueThumbs: queue.map { $0.thumbnailURL?.absoluteString ?? "" },
            originalIds: originalOrder?.map(\.videoId) ?? [],
            sourcePlaylistId: sourcePlaylistId,
            repeatMode: repeatMode,
            shuffleEnabled: shuffleEnabled,
            channelId: nowPlaying?.channelId,
            channelAvatarURL: nowPlaying?.channelAvatarURL?.absoluteString
        )
        if signature == lastSnapshotSignature { return }
        lastSnapshotSignature = signature
        let snapshot = PlaybackSessionSnapshot(
            items: persistedItems(for: queue),
            currentIndex: queueIndex.clamped(to: 0...(queue.count - 1)),
            sourcePlaylistId: sourcePlaylistId,
            positionSeconds: persistedPositionSeconds,
            durationSeconds: durationSeconds,
            channelId: nowPlaying?.channelId,
            channelAvatarURL: nowPlaying?.channelAvatarURL?.absoluteString,
            repeatMode: repeatMode,
            shuffleEnabled: shuffleEnabled,
            originalOrder: persistedOriginalOrder()
        )
        PlaybackSessionStore.save(snapshot)
    }

    private func persistedItems(for items: [VideoItem]) -> [PersistedQueueItem] {
        let mapped = items.map(PersistedQueueItem.from)
        if mapped == savedPersistedItems {
            return savedPersistedItems
        }
        savedPersistedQueueIds = items.map(\.videoId)
        savedPersistedItems = mapped
        return mapped
    }

    private func persistedOriginalOrder() -> [PersistedQueueItem]? {
        guard let originalOrder else {
            savedPersistedOriginalIds = []
            savedPersistedOriginal = nil
            return nil
        }
        let mapped = originalOrder.map(PersistedQueueItem.from)
        if mapped == savedPersistedOriginal {
            return mapped
        }
        savedPersistedOriginalIds = originalOrder.map(\.videoId)
        savedPersistedOriginal = mapped
        return mapped
    }
}

struct NowPlayingItem: Identifiable, Equatable, Sendable {
    var id: String { videoId }
    let videoId: String
    let title: String
    let channelName: String
    let thumbnailURL: URL?
    let durationText: String?
    var channelId: String?
    var channelAvatarURL: URL?

    var canSubscribeChannel: Bool {
        ChannelID.isBrowsable(channelId)
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

/// 1×1 layer kept in the window during audio mode, so removing the cover's video view does not pause playback.
private final class AudioSurfaceAnchor: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Fetches a YouTube adaptive audio URL for AVPlayer.
///
/// itag 140/139/141 are DASH fragmented MP4 (`moof` + `mdat` pairs, brand `dash`).
/// An open-ended `Range: bytes=0-` is rejected with HTTP 403. Each request asks for a
/// closed window. Fragments already in hand are packed into one continuous MP4 before
/// any bytes are given to AVPlayer.
final class AudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "ytlite-audio"

    let callbackQueue = DispatchQueue(label: "ytlite.audio-loader")

    private let remoteURL: URL
    private let headers: [String: String]
    private let fallbackHeaders: [String: String]
    private let proxy = Proxy()
    private let lock = NSLock()
    private var session: URLSession!
    private var buffer = Data()
    /// Size of the remote fragmented file, used only to know when the download is complete.
    private var sourceLength: Int64?
    /// Size of the continuous MP4 handed to AVPlayer. Set after remux.
    private var totalLength: Int64?
    private var prefetchFinished = false
    private var prefetchError: Error?
    private var brandRewritten = false
    private var signals: [OnceResume] = []
    private var serveTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var activeTaskID = 0
    private var downloadOffset: Int64 = 0
    private var skipRemaining: Int64 = 0
    private var activeHeaders: [String: String] = [:]
    private var fallbackStillAllowed = true
    /// Open-ended ranges are rejected. One megabyte is accepted; a 403 shrinks this.
    private var chunkLength: Int64 = 1_000_000
    private var didLogOpen = false
    private var didLogDone = false

    init(remoteURL: URL, headers: [String: String], fallbackHeaders: [String: String]) {
        self.remoteURL = remoteURL
        self.headers = headers
        self.fallbackHeaders = fallbackHeaders
        super.init()
        proxy.loader = self
        sourceLength = contentLengthQuery()
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        session = URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
        startDownload(offset: 0, headerSet: headers, fallbackStillAllowed: true)
    }

    deinit {
        proxy.loader = nil
        session?.invalidateAndCancel()
        lock.lock()
        let gates = signals
        signals.removeAll()
        let tasks = Array(serveTasks.values)
        serveTasks.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
        gates.forEach { $0.resume() }
    }

    static func wrap(_ remote: URL) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = remote.host ?? "play"
        components.path = "/\(UUID().uuidString)"
        return components.url ?? remote
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            await self?.serve(loadingRequest)
            self?.lock.lock()
            self?.serveTasks.removeValue(forKey: id)
            self?.lock.unlock()
        }
        lock.lock()
        serveTasks[id] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let id = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = serveTasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }

    // MARK: - Download

    private func startDownload(offset: Int64, headerSet: [String: String], fallbackStillAllowed: Bool) {
        let total = lockedSourceLength()
        var end = offset + chunkLength - 1
        if let total, total > 0 {
            end = min(end, total - 1)
        }
        if end < offset { end = offset }
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        for (key, value) in headerSet {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = session.dataTask(with: request)
        lock.lock()
        activeTaskID = task.taskIdentifier
        downloadOffset = offset
        skipRemaining = 0
        activeHeaders = headerSet
        self.fallbackStillAllowed = fallbackStillAllowed
        lock.unlock()
        task.resume()
    }

    fileprivate func receive(
        response: URLResponse,
        task: URLSessionTask,
        completion: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard task.taskIdentifier == lockedActiveTaskID() else {
            completion(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completion(.cancel)
            fail(URLError(.badServerResponse))
            return
        }
        let offset = lockedDownloadOffset()
        let allowFallback = lockedFallbackAllowed()
        if http.statusCode == 403 {
            completion(.cancel)
            // A window larger than the first slice is refused with an empty body.
            if lockedCount() == 0, chunkLength > 128 * 1024 {
                chunkLength = max(chunkLength / 2, 128 * 1024)
                print("[YTLite.Handoff] [audio.http] shrink to=\(chunkLength)")
                startDownload(offset: offset, headerSet: lockedActiveHeaders(), fallbackStillAllowed: allowFallback)
                return
            }
            if allowFallback, lockedCount() == 0 {
                chunkLength = 1_000_000
                startDownload(offset: offset, headerSet: fallbackHeaders, fallbackStillAllowed: false)
                return
            }
            fail(NSError(
                domain: "YTLiteAudio",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            ))
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            completion(.cancel)
            fail(NSError(
                domain: "YTLiteAudio",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            ))
            return
        }
        let total = totalLength(from: http, offset: offset)
        lock.lock()
        if let total, (sourceLength ?? 0) < total {
            sourceLength = total
        }
        skipRemaining = http.statusCode == 200 ? offset : 0
        let known = sourceLength ?? -1
        lock.unlock()
        logOpen(status: http.statusCode, total: known)
        completion(.allow)
        broadcast()
    }

    fileprivate func receive(data: Data, task: URLSessionTask) {
        guard task.taskIdentifier == lockedActiveTaskID() else { return }
        var chunk = data
        lock.lock()
        if skipRemaining > 0 {
            let skip = min(Int(skipRemaining), chunk.count)
            skipRemaining -= Int64(skip)
            if skip >= chunk.count {
                lock.unlock()
                return
            }
            chunk = chunk.subdata(in: skip..<chunk.count)
        }
        lock.unlock()
        guard !chunk.isEmpty else { return }
        append(chunk)
    }

    fileprivate func complete(task: URLSessionTask, error: Error?) {
        guard task.taskIdentifier == lockedActiveTaskID() else { return }
        if lockedPrefetchFinished() { return }
        if let error {
            let code = (error as NSError).code
            if code == NSURLErrorCancelled { return }
            fail(error)
            return
        }
        let count = Int64(lockedCount())
        let total = lockedSourceLength()
        let offset = lockedDownloadOffset()
        if let total, count >= total {
            succeed()
            return
        }
        if count <= offset {
            fail(NSError(
                domain: "YTLiteAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "audio download stalled"]
            ))
            return
        }
        if total == nil {
            succeed()
            return
        }
        startDownload(offset: Int64(count), headerSet: lockedActiveHeaders(), fallbackStillAllowed: lockedFallbackAllowed())
    }

    // MARK: - Serve

    private func serve(_ loadingRequest: AVAssetResourceLoadingRequest) async {
        await waitUntil { prefetchFinished }
        if Task.isCancelled { return }
        if let error = lockedError() {
            await finish(loadingRequest, error: error)
            return
        }
        let total = lockedTotal() ?? Int64(max(lockedCount(), 1))
        let cancelled = await onQueue {
            if let info = loadingRequest.contentInformationRequest {
                info.contentType = AVFileType.mp4.rawValue
                info.isByteRangeAccessSupported = true
                info.contentLength = max(total, 1)
            }
            return loadingRequest.isCancelled
        }
        if cancelled || Task.isCancelled { return }
        let dataRequest = await onQueue { loadingRequest.dataRequest }
        guard let dataRequest else {
            await finish(loadingRequest, error: lockedError())
            return
        }
        let requested = await onQueue { () -> (Int64, Int64, Bool) in
            let start = dataRequest.requestedOffset
            let toEnd = dataRequest.requestsAllDataToEndOfResource
            let end = toEnd ? Int64.max : start + max(Int64(dataRequest.requestedLength), 1)
            return (start, end, toEnd)
        }
        var cursor = requested.0
        let requestedEnd = requested.1
        let toEnd = requested.2
        while !Task.isCancelled {
            if await onQueue({ loadingRequest.isCancelled }) { return }
            let endCap = min(requestedEnd, lockedTotal() ?? Int64.max)
            if cursor >= endCap {
                break
            }
            if let piece = copy(from: cursor, upTo: min(endCap, cursor + 256 * 1024)) {
                let data = piece
                let accepted = await onQueue { () -> Bool in
                    guard !loadingRequest.isCancelled else { return false }
                    dataRequest.respond(with: data)
                    return true
                }
                if !accepted { return }
                cursor += Int64(data.count)
                continue
            }
            let mark = cursor
            await waitUntil {
                prefetchFinished || canCopyLocked(from: mark)
            }
            if lockedPrefetchFinished(), copy(from: cursor, upTo: min(endCap, cursor + 1)) == nil {
                if cursor == requested.0, let error = lockedError() {
                    await finish(loadingRequest, error: error)
                    return
                }
                if toEnd, let total = lockedTotal(), cursor < total {
                    await finish(
                        loadingRequest,
                        error: lockedError() ?? NSError(
                            domain: "YTLiteAudio",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "audio download incomplete"]
                        )
                    )
                    return
                }
                break
            }
        }
        if Task.isCancelled { return }
        if await onQueue({ loadingRequest.isCancelled }) { return }
        await finish(loadingRequest, error: nil)
    }

    private func finish(_ loadingRequest: AVAssetResourceLoadingRequest, error: Error?) async {
        await onQueue {
            guard !loadingRequest.isCancelled else { return }
            if let error {
                loadingRequest.finishLoading(with: error)
            } else {
                loadingRequest.finishLoading()
            }
        }
    }

    /// `AVAssetResourceLoadingRequest` is only safe on the resource-loader queue.
    private func onQueue(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            callbackQueue.async {
                body()
                continuation.resume()
            }
        }
    }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            callbackQueue.async {
                continuation.resume(returning: body())
            }
        }
    }

    /// `ready` runs while `lock` is held. It must not take `lock` again.
    private func waitUntil(_ ready: () -> Bool) async {
        while !Task.isCancelled {
            let gate = OnceResume()
            lock.lock()
            let done = ready()
            if !done {
                signals.append(gate)
            }
            lock.unlock()
            if done { return }
            await withCheckedContinuation { gate.store($0) }
        }
    }

    // MARK: - Buffer

    private func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        rewriteBrandLocked()
        let gates = signals
        signals.removeAll()
        lock.unlock()
        gates.forEach { $0.resume() }
    }

    private func copy(from start: Int64, upTo end: Int64) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        rewriteBrandLocked()
        guard canCopyLocked(from: start) else { return nil }
        let capped = min(end, Int64(buffer.count))
        guard capped > start else { return nil }
        return buffer.subdata(in: Int(start)..<Int(capped))
    }

    /// Caller holds `lock`. Bytes stay hidden until fragments have been packed into one MP4.
    private func canCopyLocked(from start: Int64) -> Bool {
        guard prefetchFinished else { return false }
        return Int64(buffer.count) > start
    }

    private func rewriteBrandLocked() {
        guard !brandRewritten, buffer.count >= 12 else { return }
        let ftyp = Array("ftyp".utf8)
        let dash = Array("dash".utf8)
        let mp42 = Array("mp42".utf8)
        let limit = min(buffer.count - 8, 64)
        var index = 0
        while index <= limit {
            let tag = index + 4
            if buffer[index..<tag].elementsEqual(ftyp), tag + 4 <= buffer.count,
               buffer[tag..<(tag + 4)].elementsEqual(dash) {
                buffer.replaceSubrange(tag..<(tag + 4), with: mp42)
                brandRewritten = true
                return
            }
            index += 1
        }
        if buffer.count >= 64 {
            brandRewritten = true
        }
    }

    private func broadcast() {
        lock.lock()
        let gates = signals
        signals.removeAll()
        lock.unlock()
        gates.forEach { $0.resume() }
    }

    private func succeed() {
        lock.lock()
        if prefetchFinished {
            lock.unlock()
            return
        }
        let raw = buffer
        lock.unlock()
        let movie = AudioFragmentRemux.remux(raw)
        lock.lock()
        if prefetchFinished {
            lock.unlock()
            return
        }
        if let movie {
            buffer = movie.data
            totalLength = Int64(movie.data.count)
            brandRewritten = true
            print(
                "[YTLite.Handoff] [audio.remux] fragments=\(movie.fragments) samples=\(movie.samples) timescale=\(movie.timescale) in=\(raw.count) out=\(movie.data.count)"
            )
        } else {
            rewriteBrandLocked()
            totalLength = Int64(buffer.count)
            if AudioFragmentRemux.containsFragment(raw) {
                print("[YTLite.Handoff] [audio.remux] fail in=\(raw.count)")
            }
        }
        prefetchFinished = true
        let gates = signals
        signals.removeAll()
        let got = buffer.count
        let total = totalLength ?? Int64(got)
        let brand = brandLabelLocked()
        lock.unlock()
        gates.forEach { $0.resume() }
        logDone(total: total, got: got, brand: brand, error: nil)
    }

    private func fail(_ error: Error) {
        lock.lock()
        if prefetchFinished {
            lock.unlock()
            return
        }
        let raw = buffer
        lock.unlock()
        // A later range is often rejected after the first slice. Play the fragments
        // already in hand instead of failing the whole switch.
        if raw.count > 1024, AudioFragmentRemux.containsFragment(raw) {
            let ns = error as NSError
            print(
                "[YTLite.Handoff] [audio.http] resume-fail status=\(ns.code) got=\(raw.count) \(ns.localizedDescription)"
            )
            succeed()
            return
        }
        lock.lock()
        if prefetchFinished {
            lock.unlock()
            return
        }
        prefetchFinished = true
        prefetchError = error
        let gates = signals
        signals.removeAll()
        let got = buffer.count
        let total = totalLength ?? -1
        lock.unlock()
        gates.forEach { $0.resume() }
        logDone(total: total, got: got, brand: "-", error: error)
    }

    private func logOpen(status: Int, total: Int64) {
        lock.lock()
        let first = !didLogOpen
        didLogOpen = true
        lock.unlock()
        guard first else { return }
        print(
            "[YTLite.Handoff] [audio.http] status=\(status) total=\(total) got=0 fallback=\(lockedFallbackAllowed() ? 0 : 1) host=\(remoteURL.host ?? "-")"
        )
    }

    private func logDone(total: Int64, got: Int, brand: String, error: Error?) {
        lock.lock()
        let first = !didLogDone
        didLogDone = true
        lock.unlock()
        guard first else { return }
        if let error {
            let ns = error as NSError
            print(
                "[YTLite.Handoff] [audio.http] fail status=\(ns.code) total=\(total) got=\(got) host=\(remoteURL.host ?? "-") \(ns.localizedDescription)"
            )
        } else {
            print(
                "[YTLite.Handoff] [audio.http] done total=\(total) got=\(got) brand=\(brand) host=\(remoteURL.host ?? "-")"
            )
        }
    }

    private func brandLabelLocked() -> String {
        guard buffer.count >= 12 else { return "-" }
        let bytes = buffer[8..<12]
        return String(bytes: bytes, encoding: .ascii) ?? "-"
    }

    private func contentLengthQuery() -> Int64? {
        URLComponents(url: remoteURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "clen" }?
            .value
            .flatMap(Int64.init)
    }

    private func totalLength(from http: HTTPURLResponse, offset: Int64) -> Int64? {
        if let header = http.value(forHTTPHeaderField: "Content-Range") {
            let total = header.split(separator: "/").last.map(String.init) ?? ""
            if total != "*", let n = Int64(total), n > 0 { return n }
        }
        if http.statusCode == 200,
           let header = http.value(forHTTPHeaderField: "Content-Length"),
           let n = Int64(header), n > 0 {
            return n
        }
        if offset == 0 {
            return contentLengthQuery()
        }
        return nil
    }

    private func lockedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return buffer.count
    }

    private func lockedTotal() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return totalLength
    }

    private func lockedSourceLength() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return sourceLength
    }

    private func lockedError() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return prefetchError
    }

    private func lockedPrefetchFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return prefetchFinished
    }

    private func lockedActiveTaskID() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return activeTaskID
    }

    private func lockedDownloadOffset() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return downloadOffset
    }

    private func lockedFallbackAllowed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fallbackStillAllowed
    }

    private func lockedActiveHeaders() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return activeHeaders
    }

    private final class Proxy: NSObject, URLSessionDataDelegate {
        weak var loader: AudioResourceLoader?

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            loader?.receive(response: response, task: dataTask, completion: completionHandler)
                ?? completionHandler(.cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            loader?.receive(data: data, task: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            loader?.complete(task: task, error: error)
        }
    }
}

import Foundation

private enum AudioFragmentRemux {
    struct Movie {
        let data: Data
        let fragments: Int
        let samples: Int
        let timescale: UInt32
    }

    static func containsFragment(_ data: Data) -> Bool {
        childBoxes(data, 0..<data.count).contains { $0.type == "moof" }
    }

    static func remux(_ data: Data) -> Movie? {
        let top = childBoxes(data, 0..<data.count)
        let fragments = top.filter { $0.type == "moof" }
        guard !fragments.isEmpty, let moov = top.first(where: { $0.type == "moov" }) else { return nil }
        guard let timescale = timescale(data, moov: moov) else { return nil }
        guard let stsd = findBox(data, type: "stsd", under: moov) else { return nil }
        let trex = findBox(data, type: "trex", under: moov).flatMap { parseTrex(data, $0) }
        let media = mdatPayloads(data, top)
        var samples: [Sample] = []
        var payload = Data()
        for moof in fragments {
            guard let piece = samplesInFragment(data, moof: moof, trex: trex, media: media) else { break }
            samples.append(contentsOf: piece.samples)
            payload.append(piece.bytes)
        }
        guard !samples.isEmpty, !payload.isEmpty else { return nil }
        guard let movie = build(samples: samples, payload: payload, stsd: data[stsd.start..<stsd.end], timescale: timescale) else {
            return nil
        }
        return Movie(data: movie, fragments: fragments.count, samples: samples.count, timescale: timescale)
    }

    private struct Sample {
        var duration: UInt32
        var size: UInt32
    }

    private struct Trex {
        var duration: UInt32
        var size: UInt32
    }

    private struct Box {
        var type: String
        var start: Int
        var header: Int
        var end: Int
        var payload: Range<Int> { (start + header)..<end }
    }

    private static func samplesInFragment(
        _ data: Data,
        moof: Box,
        trex: Trex?,
        media: [Range<Int>]
    ) -> (samples: [Sample], bytes: Data)? {
        var samples: [Sample] = []
        var bytes = Data()
        var carried: Int?
        for traf in childBoxes(data, moof.payload) where traf.type == "traf" {
            let tfhd = childBoxes(data, traf.payload).first { $0.type == "tfhd" }
            let header = tfhd.flatMap { parseTfhd(data, $0) }
            let truns = childBoxes(data, traf.payload).filter { $0.type == "trun" }
            for trun in truns {
                guard let parsed = parseTrun(data, trun, defaults: header, trex: trex) else { return nil }
                guard let start = locate(
                    parsed,
                    moof: moof,
                    header: header,
                    carried: carried,
                    media: media,
                    data: data
                ) else { return nil }
                var cursor = start
                for sample in parsed.samples {
                    let end = cursor + Int(sample.size)
                    guard end <= data.count else { return nil }
                    bytes.append(data[cursor..<end])
                    samples.append(sample)
                    cursor = end
                }
                carried = cursor
            }
        }
        guard !samples.isEmpty else { return nil }
        return (samples, bytes)
    }

    /// YouTube writes `data_offset` either from the `moof` or as an absolute file position.
    private static func locate(
        _ parsed: Trun,
        moof: Box,
        header: Tfhd?,
        carried: Int?,
        media: [Range<Int>],
        data: Data
    ) -> Int? {
        let total = parsed.samples.reduce(0) { $0 + Int($1.size) }
        guard total > 0 else { return nil }
        var candidates: [Int] = []
        if let relative = parsed.dataOffset {
            if let explicit = header?.baseOffset {
                candidates.append(explicit + relative)
            }
            candidates.append(moof.start + relative)
            candidates.append(relative)
        }
        if let carried {
            candidates.append(carried)
        }
        for origin in candidates {
            let start = skipMdatHeader(data, origin)
            let end = start + total
            guard start >= 0, end <= data.count else { continue }
            if media.contains(where: { $0.contains(start) && end <= $0.upperBound }) {
                return start
            }
        }
        return nil
    }

    private static func mdatPayloads(_ data: Data, _ top: [Box]) -> [Range<Int>] {
        top.compactMap { box in
            guard box.type == "mdat" else { return nil }
            let payload = skipMdatHeader(data, box.start)
            guard payload < box.end else { return nil }
            return payload..<box.end
        }
    }

    private struct Tfhd {
        var baseOffset: Int?
        var baseIsMoof: Bool
        var duration: UInt32?
        var size: UInt32?
    }

    private struct Trun {
        var dataOffset: Int?
        var samples: [Sample]
    }

    private static func parseTfhd(_ data: Data, _ box: Box) -> Tfhd? {
        guard let full = fullBox(data, box) else { return nil }
        var p = full.body
        guard let _ = readU32(data, p) else { return nil }
        p += 4
        var parsed = Tfhd(baseOffset: nil, baseIsMoof: full.flags & 0x020000 != 0, duration: nil, size: nil)
        if full.flags & 0x000001 != 0 {
            guard let base = readU64(data, p) else { return nil }
            parsed.baseOffset = Int(base)
            p += 8
        }
        if full.flags & 0x000002 != 0 { p += 4 }
        if full.flags & 0x000008 != 0 {
            guard let duration = readU32(data, p) else { return nil }
            parsed.duration = duration
            p += 4
        }
        if full.flags & 0x000010 != 0 {
            guard let size = readU32(data, p) else { return nil }
            parsed.size = size
            p += 4
        }
        return parsed
    }

    private static func parseTrun(_ data: Data, _ box: Box, defaults: Tfhd?, trex: Trex?) -> Trun? {
        guard let full = fullBox(data, box) else { return nil }
        var p = full.body
        guard let count = readU32(data, p), count > 0, count < 5_000_000 else { return nil }
        p += 4
        var dataOffset: Int?
        if full.flags & 0x000001 != 0 {
            guard let raw = readU32(data, p) else { return nil }
            dataOffset = Int(Int32(bitPattern: raw))
            p += 4
        }
        if full.flags & 0x000004 != 0 { p += 4 }
        let fallbackDuration = defaults?.duration ?? trex?.duration ?? 0
        let fallbackSize = defaults?.size ?? trex?.size ?? 0
        var samples: [Sample] = []
        samples.reserveCapacity(Int(count))
        for _ in 0..<count {
            var duration = fallbackDuration
            var size = fallbackSize
            if full.flags & 0x000100 != 0 {
                guard let value = readU32(data, p) else { return nil }
                duration = value
                p += 4
            }
            if full.flags & 0x000200 != 0 {
                guard let value = readU32(data, p) else { return nil }
                size = value
                p += 4
            }
            if full.flags & 0x000400 != 0 { p += 4 }
            if full.flags & 0x000800 != 0 { p += 4 }
            guard duration > 0, size > 0 else { return nil }
            samples.append(Sample(duration: duration, size: size))
        }
        return Trun(dataOffset: dataOffset, samples: samples)
    }

    private static func skipMdatHeader(_ data: Data, _ origin: Int) -> Int {
        guard origin >= 0, origin + 8 <= data.count, readType(data, origin + 4) == "mdat" else { return origin }
        let size = readU32(data, origin) ?? 0
        if size == 1 { return origin + 16 }
        return origin + 8
    }

    private static func timescale(_ data: Data, moov: Box) -> UInt32? {
        guard let mdhd = findBox(data, type: "mdhd", under: moov), let full = fullBox(data, mdhd) else { return nil }
        let offset = full.version == 1 ? full.body + 16 : full.body + 8
        return readU32(data, offset)
    }

    private static func parseTrex(_ data: Data, _ box: Box) -> Trex? {
        guard let full = fullBox(data, box) else { return nil }
        guard let duration = readU32(data, full.body + 8), let size = readU32(data, full.body + 12) else { return nil }
        return Trex(duration: duration, size: size)
    }

    private static func build(samples: [Sample], payload: Data, stsd: Data.SubSequence, timescale: UInt32) -> Data? {
        let ftyp = box("ftyp", Data("mp42".utf8) + be32(0) + Data("mp42".utf8) + Data("isom".utf8))
        let duration = totalDuration(samples)
        let probe = box("moov", mvhd(timescale: timescale, duration: duration)
            + trak(samples: samples, stsd: Data(stsd), timescale: timescale, chunkOffset: 0))
        let chunkOffset = UInt32(ftyp.count + probe.count + 8)
        let moov = box("moov", mvhd(timescale: timescale, duration: duration)
            + trak(samples: samples, stsd: Data(stsd), timescale: timescale, chunkOffset: chunkOffset))
        return ftyp + moov + box("mdat", payload)
    }

    private static func totalDuration(_ samples: [Sample]) -> UInt32 {
        samples.reduce(0) { $0 &+ $1.duration }
    }

    private static func trak(samples: [Sample], stsd: Data, timescale: UInt32, chunkOffset: UInt32) -> Data {
        let duration = totalDuration(samples)
        return box("trak", tkhd(duration: duration) + box("mdia",
            mdhd(timescale: timescale, duration: duration)
                + hdlr()
                + box("minf", smhd() + dinf() + box("stbl",
                    stsd + stts(samples) + stsc(count: UInt32(samples.count)) + stsz(samples) + stco(chunkOffset)))))
    }

    private static func mvhd(timescale: UInt32, duration: UInt32) -> Data {
        var body = be32(0)
        body.append(be32(0))
        body.append(be32(0))
        body.append(be32(timescale))
        body.append(be32(duration))
        body.append(be32(0x00010000))
        body.append(be16(0x0100))
        body.append(be16(0))
        body.append(be32(0))
        body.append(be32(0))
        body.append(contentsOf: identityMatrix())
        body.append(Data(count: 24))
        body.append(be32(2))
        return box("mvhd", body)
    }

    private static func tkhd(duration: UInt32) -> Data {
        var body = be32(7)
        body.append(be32(0))
        body.append(be32(0))
        body.append(be32(1))
        body.append(be32(0))
        body.append(be32(duration))
        body.append(Data(count: 8))
        body.append(be16(0))
        body.append(be16(0))
        body.append(be16(0x0100))
        body.append(be16(0))
        body.append(contentsOf: identityMatrix())
        body.append(be32(0))
        body.append(be32(0))
        return box("tkhd", body)
    }

    private static func mdhd(timescale: UInt32, duration: UInt32) -> Data {
        var body = be32(0)
        body.append(be32(0))
        body.append(be32(0))
        body.append(be32(timescale))
        body.append(be32(duration))
        body.append(be16(0x55C4))
        body.append(be16(0))
        return box("mdhd", body)
    }

    private static func hdlr() -> Data {
        var body = be32(0)
        body.append(be32(0))
        body.append(Data("soun".utf8))
        body.append(Data(count: 12))
        body.append(Data("SoundHandler".utf8))
        body.append(0)
        return box("hdlr", body)
    }

    private static func smhd() -> Data {
        box("smhd", be32(0) + be16(0) + be16(0))
    }

    private static func dinf() -> Data {
        let url = box("url ", be32(1))
        let drefBody = be32(0) + be32(1) + url
        return box("dinf", box("dref", drefBody))
    }

    private static func stts(_ samples: [Sample]) -> Data {
        var runs: [(UInt32, UInt32)] = []
        for sample in samples {
            if var last = runs.last, last.1 == sample.duration {
                last.0 += 1
                runs[runs.count - 1] = last
            } else {
                runs.append((1, sample.duration))
            }
        }
        var body = be32(0)
        body.append(be32(UInt32(runs.count)))
        for run in runs {
            body.append(be32(run.0))
            body.append(be32(run.1))
        }
        return box("stts", body)
    }

    private static func stsc(count: UInt32) -> Data {
        var body = be32(0)
        body.append(be32(1))
        body.append(be32(1))
        body.append(be32(count))
        body.append(be32(1))
        return box("stsc", body)
    }

    private static func stsz(_ samples: [Sample]) -> Data {
        var body = be32(0)
        body.append(be32(0))
        body.append(be32(UInt32(samples.count)))
        for sample in samples {
            body.append(be32(sample.size))
        }
        return box("stsz", body)
    }

    private static func stco(_ offset: UInt32) -> Data {
        var body = be32(0)
        body.append(be32(1))
        body.append(be32(offset))
        return box("stco", body)
    }

    private static func identityMatrix() -> Data {
        var data = Data()
        for value in [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000] as [UInt32] {
            data.append(be32(value))
        }
        return data
    }

    private static func fullBox(_ data: Data, _ box: Box) -> (version: Int, flags: UInt32, body: Int)? {
        guard let word = readU32(data, box.payload.lowerBound) else { return nil }
        return (Int(word >> 24), word & 0x00FF_FFFF, box.payload.lowerBound + 4)
    }

    private static func findBox(_ data: Data, type: String, under root: Box) -> Box? {
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "mvex", "moof", "traf", "edts"]
        var pending = childBoxes(data, root.payload)
        while !pending.isEmpty {
            let box = pending.removeFirst()
            if box.type == type { return box }
            if containers.contains(box.type) {
                pending.append(contentsOf: childBoxes(data, box.payload))
            }
        }
        return nil
    }

    private static func childBoxes(_ data: Data, _ range: Range<Int>) -> [Box] {
        var boxes: [Box] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            guard let size32 = readU32(data, cursor), let type = readType(data, cursor + 4) else { break }
            var header = 8
            var size = Int(size32)
            if size32 == 1 {
                guard let large = readU64(data, cursor + 8) else { break }
                header = 16
                size = Int(large)
            } else if size32 == 0 {
                size = range.upperBound - cursor
            }
            guard size >= header, cursor + size <= range.upperBound else { break }
            boxes.append(Box(type: type, start: cursor, header: header, end: cursor + size))
            cursor += size
        }
        return boxes
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        var value: UInt32 = 0
        for index in 0..<4 {
            value = (value << 8) | UInt32(data[offset + index])
        }
        return value
    }

    private static func readU64(_ data: Data, _ offset: Int) -> UInt64? {
        guard let high = readU32(data, offset), let low = readU32(data, offset + 4) else { return nil }
        return (UInt64(high) << 32) | UInt64(low)
    }

    private static func readType(_ data: Data, _ offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let bytes = [data[offset], data[offset + 1], data[offset + 2], data[offset + 3]]
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return nil }
        return String(bytes: bytes, encoding: .ascii)
    }

    private static func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    private static func be32(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }
}

/// Resumes a continuation exactly once, including when the signal arrives before `store`.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    func store(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if fired {
            lock.unlock()
            continuation.resume()
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        fired = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
