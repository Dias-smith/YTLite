import Foundation
import AVFoundation
import Combine
import MediaPlayer
import UIKit

@MainActor
final class PlaybackController: ObservableObject {
    @Published private(set) var nowPlaying: NowPlayingItem?
    @Published private(set) var queue: [VideoItem] = []
    @Published private(set) var queueIndex: Int = 0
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
    /// Progress clock lives here so list tabs observing `PlaybackController` are not
    /// invalidated every 0.5s. Inject `progress` as its own `environmentObject`.
    let progress = PlaybackProgressModel()

    @Published private(set) var isBuffering: Bool = false
    @Published var lastError: String?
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

    /// App-relative AVPlayer volume 0…1 (Watch remote + local). Multiplies with system output volume.
    @Published private(set) var playerVolume: Float = 1.0
    /// True when the current item has itag 141, 140, or 139, so the overlay can offer a switch.
    @Published private(set) var canToggleAudioVideo = false
    /// True while the open stream is the pure-audio toggle choice. The surface shows the cover.
    @Published private(set) var playsAudioOnly = false
    /// Session choice. The overlay icon shows video while this is on.
    @Published private(set) var prefersAudio = false
    private var resolvedFormats: [StreamFormat] = []
    private var resolvedHLSManifestURL: URL?
    /// Position to restore if an audio open ends before the song has actually played.
    private var audioResumePosition: Double = 0
    /// Seek applied only after the audio item reports a real duration.
    private var pendingAudioSeek: Double?
    /// Immediate end notifications while the audio container duration is still wrong.
    private var spuriousAudioEndCount = 0
    /// Which 141/140/139 candidate is open. The next one is tried before giving up.
    private var audioCandidateIndex = 0
    /// Kept alive for the current audio item. AVAssetResourceLoader does not retain its delegate.
    private var audioLoader: AudioResourceLoader?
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
    /// Product analytics: where the current play request came from.
    private var analyticsPlaySource: String = "unknown"
    private var analyticsResolveStartedAt: CFAbsoluteTime?
    /// Probe-only: when current stream open began / which URL is loading.
    private var probeStreamStartedAt: CFAbsoluteTime?
    private var probeStreamURL: URL?
    private var probeStreamSource: String = "cold"
    private var persistTask: Task<Void, Never>?
    private var sleepTimerCancellable: AnyCancellable?
    /// Pre-shuffle queue snapshot (Android `originalOrder`).
    private var originalOrder: [VideoItem]?
    /// Cached `PersistedQueueItem` maps — position-only session writes skip remapping 1000+ rows.
    private var cachedPersistedQueueIds: [String] = []
    private var cachedPersistedItems: [PersistedQueueItem] = []
    private var cachedPersistedOriginalIds: [String] = []
    private var cachedPersistedOriginal: [PersistedQueueItem]?
    /// Seek target after cold-start restore + resolve.
    private var pendingSeekSeconds: Double = 0
    /// While true, time-observer must not overwrite `positionSeconds` with stale `currentTime`.
    private var isSeekInProgress = false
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
    /// First moment `isOtherAudioPlaying` stayed true while we were backgrounded.
    private var otherAudioPlayingSince: Date?
    /// Ignore other-app audio briefly after the user explicitly starts playback.
    private var ignoreOtherAudioUntil: Date?
    /// Bumped when we explicitly ask AVPlayer to play, so a brief `.paused` is ignored.
    private var intentionalPlayGeneration: Int = 0
    /// Avoid spamming WidgetKit reloads on every elapsed tick.
    private var lastPhoneWidgetSignature: String?
    /// Keeps Lock Screen / Home Screen widget aligned with `nowPlaying` + `isPlaying`.
    private var playbackSurfaceSyncCancellables = Set<AnyCancellable>()
    /// Throttle History progress writes (Android ticks every 1s; SwiftData is coarser).
    private var lastHistoryProgressPersistAt: Date = .distantPast
    private var lastHistoryProgressVideoId: String?
    #if targetEnvironment(macCatalyst)
    /// Progressive URL open for the song that is playing, so a Mac download can reuse it.
    private struct PlaybackStoreContext {
        let videoId: String
        let streamURL: URL
        let itag: Int
        let mimeType: String
    }
    private var playbackStoreContext: PlaybackStoreContext?
    /// Set once the current song has passed the Mac save threshold, or is already a local file.
    private var playbackStoreThresholdMet = false
    #endif
    /// Caps auto-skip loops when every track in the queue fails.
    private var consecutiveAutoSkipFailures = 0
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
        activatePlaybackAudioSession()
        configureAudioInterruptions()
        configureFullScreenAdObservers()
        configureRemoteCommands()
        restoreSession()
        refreshRemoteCommandEnabled()
        installPlaybackSurfaceSync()
    }

    /// Track / metadata changes. Play and pause own the audio session themselves,
    /// after `isPlaying` has already been stored (`@Published` emits in `willSet`).
    private func installPlaybackSurfaceSync() {
        $nowPlaying
            .map { item -> String in
                guard let item else { return "|" }
                return "\(item.videoId)|\(item.title)|\(item.channelName)|\(item.thumbnailURL?.absoluteString ?? "")"
            }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                // `nowPlaying` publishes in `willSet`; push after the new value is stored.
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
            player?.playImmediately(atRate: playbackSpeed)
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
        if queueIndex + 1 < queue.count {
            queueIndex += 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: reason)
            if reason != "auto_fail" {
                analyticsPlaySource = "queue"
            }
            playCurrentQueueItem()
            return
        }
        if repeatMode == .all {
            queueIndex = 0
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: reason)
            if reason != "auto_fail" {
                analyticsPlaySource = "queue"
            }
            playCurrentQueueItem()
        }
    }

    /// Auto-advance after a terminal play failure. Cancels any in-flight resolve first.
    @discardableResult
    private func tryAutoSkipOnFailure(failedVideoId: String?) -> Bool {
        guard autoSkipOnFailure else { return false }
        guard hasNextInQueue else { return false }

        consecutiveAutoSkipFailures += 1
        if consecutiveAutoSkipFailures > max(queue.count, 1) {
            PlayProbe.log(
                "play.auto_skip_on_fail.halt",
                videoId: failedVideoId,
                "streak=\(consecutiveAutoSkipFailures) queue=\(queue.count)"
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
            "streak=\(consecutiveAutoSkipFailures)"
        )
        lastError = nil
        needsLoginForPlayback = false
        analyticsPlaySource = "auto_skip_on_fail"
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
            if tryAutoSkipOnFailure(failedVideoId: videoId) {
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
        let fromId = nowPlaying?.videoId ?? ""
        if queueIndex > 0 {
            queueIndex -= 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: "previous")
            analyticsPlaySource = "queue"
            playCurrentQueueItem()
            return
        }
        if repeatMode == .all {
            queueIndex = queue.count - 1
            let toId = queue[queueIndex].videoId
            AppAnalytics.playSkip(fromId: fromId, toId: toId, reason: "previous")
            analyticsPlaySource = "queue"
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
            return
        }
        queue.insert(item, at: insertAt)
        syncOriginalOrderInsert(item, near: insertAt)
        persistSession(immediate: true)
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
            refreshNextPrepareIfNeeded()
        } else {
            queueIndex = min(queueIndex, queue.count - 1)
            refreshNextPrepareIfNeeded()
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
        guard var order = originalOrder else {
            if !shuffleEnabled { originalOrder = queue }
            return
        }
        if let existing = order.firstIndex(where: { $0.videoId == item.videoId }) {
            order.remove(at: existing)
        }
        order.insert(item, at: min(insertAt, order.count))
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
        let item = queue[queueIndex]
        // Flush previous track progress before swapping Now Playing.
        if nowPlaying?.videoId != item.videoId {
            persistHistoryProgressIfNeeded(force: true)
        }
        // New queue target → allow one timeout / prepare re-resolve again.
        if nowPlaying?.videoId != item.videoId {
            preparePlaybackRetryUsed = false
            streamTimeoutReresolveUsed = false
            streamOpenReresolveUsed = false
            successfulPlaybackRecordedVideoId = nil
            pendingResolvedDurationSeconds = 0
        }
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
        canToggleAudioVideo = false
        playsAudioOnly = false
        pendingAudioSeek = nil
        spuriousAudioEndCount = 0
        audioResumePosition = 0
        #if targetEnvironment(macCatalyst)
        playbackStoreContext = nil
        playbackStoreThresholdMet = false
        #endif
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
            thumbnailURL: PlaybackCachedCover.resolvedThumbnail(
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
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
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
        let canConsumePrepare = allowPrepareConsume && !preferLiveHLS
        resolveTask?.cancel()
        resolveTask = Task {
            do {
                PlayProbe.log(
                    "play.resolve.begin",
                    videoId: expectedVideoId,
                    "isLive=\(item.isLive) allowPrepare=\(canConsumePrepare)"
                )
                // Imported local music: skip InnerTube resolve entirely.
                if LocalTrackID.isLocal(expectedVideoId) {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log(SaltedLiteral.probeStale, videoId: expectedVideoId)
                        return
                    }
                    let relative = libraryStore?.track(id: expectedVideoId)?.localRelativePath
                    guard let importURL = LocalMediaStore.shared.audioURL(
                        trackId: expectedVideoId,
                        relativePath: relative
                    ) else {
                        lastError = L("import.error.missing_file")
                        isBuffering = false
                        PlayProbe.log("play.fail", videoId: expectedVideoId, "import missing file")
                        return
                    }
                    lastError = nil
                    playingFromPrepare = false
                    #if targetEnvironment(macCatalyst)
                    playbackStoreContext = nil
                    playbackStoreThresholdMet = true
                    #endif
                    PlayProbe.log("play.import", videoId: expectedVideoId, importURL.lastPathComponent)
                    play(url: importURL)
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    if seekTo > 1 {
                        seek(to: seekTo)
                    }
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
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=import")
                    return
                }
                #if targetEnvironment(macCatalyst)
                if !prefersAudio,
                   !preferLiveHLS,
                   PlaybackStorePolicy.allowsDirectKickoffPlayback,
                   let localFileURL = await PlaybackMediaStore.shared.localFileURL(videoId: expectedVideoId)
                {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log(SaltedLiteral.probeStale, videoId: expectedVideoId)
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
                    play(url: localFileURL)
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    if seekTo > 1 {
                        seek(to: seekTo)
                    }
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
                        playsAudioOnly = false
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
                    thumbnailURL: PlaybackCachedCover.resolvedThumbnail(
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
                let useAudio = prefersAudio && canToggleAudioVideo
                playsAudioOnly = useAudio
                if useAudio {
                    audioResumePosition = pendingSeekSeconds > 1 ? pendingSeekSeconds : 0
                    spuriousAudioEndCount = 0
                }

                #if targetEnvironment(macCatalyst)
                if !useAudio,
                   !preferLiveHLS,
                   PlaybackStorePolicy.allowsDirectKickoffPlayback,
                   let localFileURL = await PlaybackMediaStore.shared.localFileURL(videoId: expectedVideoId)
                {
                    guard generation == resolveGeneration,
                          !Task.isCancelled,
                          isCurrentResolveTarget(expectedVideoId)
                    else {
                        PlayProbe.log("play.resolve.stale", videoId: expectedVideoId)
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
                    play(url: localFileURL)
                    let seekTo = pendingSeekSeconds
                    pendingSeekSeconds = 0
                    if seekTo > 1 {
                        seek(to: seekTo)
                    }
                    onPlaybackStarted?(playing)
                    refreshFavoriteState()
                    persistSession(immediate: true)
                    PlayProbe.log("play.ok", videoId: expectedVideoId, "source=\(SaltedLiteral.probeLocalSource)")
                    return
                }
                #endif

                let audioFormat = PlaybackFormatSelector.selectToggleAudio(in: playback.formats)
                if useAudio {
                    audioCandidateIndex = 0
                }
                let audioURL = audioFormat.map { PlaybackFormatSelector.directFileURL($0.url) }
                guard let url = (useAudio ? audioURL : nil)
                    ?? playback.preferredStreamURL(preferVideo: true)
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
                        "song-start itag=\(audioFormat?.itag ?? -1) urlItag=\(PlaybackFormatSelector.queryItag(url) ?? -1) \(audioCandidateSummary()) \(PlayProbe.streamSummary(url: url))"
                    )
                }
                #if targetEnvironment(macCatalyst)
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
                #endif
                guard generation == resolveGeneration, isCurrentResolveTarget(expectedVideoId) else { return }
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
                if useAudio, let audioRemote = audioFormat?.url {
                    play(url: playableAudioURL(PlaybackFormatSelector.directFileURL(audioRemote)))
                } else if let primedPlayerItem, primedURL == url {
                    probeMarkStreamOpen(url: url, source: source)
                    PlayProbe.log(
                        "stream.open",
                        videoId: expectedVideoId,
                        "source=\(source) \(PlayProbe.streamSummary(url: url))"
                    )
                    play(playerItem: primedPlayerItem, resumePlaying: true, seekTo: nil)
                } else {
                    play(url: url)
                }
                if let master = playback.hlsManifestURL, url == master {
                    beginHLSQualityLoading(
                        masterURL: master,
                        videoId: expectedVideoId,
                        generation: generation
                    )
                }
                let seekTo = pendingSeekSeconds
                pendingSeekSeconds = 0
                if seekTo > 1 {
                    if playsAudioOnly {
                        pendingAudioSeek = seekTo
                        if let item = player?.currentItem {
                            applyPendingAudioSeek(on: item)
                        }
                    } else {
                        seek(to: seekTo)
                    }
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
                if attempts >= 2, tryAutoSkipOnFailure(failedVideoId: expectedVideoId) {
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

    /// Switch the current item between muxed video and pure audio 141, then 140, then 139.
    func toggleAudioVideo() {
        guard canToggleAudioVideo else { return }
        let wasPlaying = isPlaying
        let position = positionSeconds
        if prefersAudio || playsAudioOnly {
            guard let url = videoPlaybackURL() else {
                handoffProbe("audio.toggle", "to=video failed no video url")
                return
            }
            prefersAudio = false
            playsAudioOnly = false
            pendingAudioSeek = nil
            handoffProbe(
                "audio.toggle",
                "to=video pos=\(Int(position)) \(PlayProbe.streamSummary(url: url))"
            )
            isBuffering = true
            play(url: url, resumePlaying: wasPlaying, seekTo: position > 1 ? position : nil)
        } else {
            audioCandidateIndex = 0
            audioResumePosition = position
            spuriousAudioEndCount = 0
            guard openAudioCandidate(index: 0, resume: wasPlaying, position: position) else {
                handoffProbe("audio.toggle", "to=audio failed \(audioCandidateSummary())")
                return
            }
        }
        reprimeNextTrackForCurrentMode()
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
        let candidates = PlaybackFormatSelector.audioToggleCandidates(in: resolvedFormats)
        guard candidates.indices.contains(index) else { return false }
        let format = candidates[index]
        let remote = PlaybackFormatSelector.directFileURL(format.url)
        audioCandidateIndex = index
        prefersAudio = true
        playsAudioOnly = true
        spuriousAudioEndCount = 0
        handoffProbe(
            "audio.open",
            "index=\(index)/\(candidates.count) itag=\(format.itag) audioOnly=\(format.isAudioOnly) urlItag=\(PlaybackFormatSelector.queryItag(remote) ?? -1) mime=\(format.mimeType.prefix(40)) pos=\(Int(position)) \(PlayProbe.streamSummary(url: remote))"
        )
        isBuffering = true
        play(url: playableAudioURL(remote), resumePlaying: resume, seekTo: position > 1 ? position : nil)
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
        canToggleAudioVideo = PlaybackFormatSelector.selectToggleAudio(in: playback.formats) != nil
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
        play(
            playerItem: avItem,
            resumePlaying: resumePlaying,
            seekTo: seekTo,
            streamURL: url
        )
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
        applySpeed()
        if resumePlaying {
            noteIntentionalPlay()
            isPlaying = true
            syncPlayingState()
            player?.playImmediately(atRate: playbackSpeed)
        } else {
            player?.pause()
            isPlaying = false
            syncPausedState()
        }
        if let seekTo, seekTo > 1 {
            if playsAudioOnly {
                // Seeking before the audio duration is known lands on the end and skips the song.
                pendingAudioSeek = seekTo
            } else {
                seek(to: seekTo)
            }
        }
        attachEqualizer(to: avItem, streamURL: streamURL ?? (avItem.asset as? AVURLAsset)?.url)
    }

    /// Audio containers often report a tiny duration until the index loads.
    /// Seek only once that duration matches the song; otherwise playback jumps to the end.
    private func applyPendingAudioSeek(on item: AVPlayerItem) {
        guard playsAudioOnly, item === player?.currentItem, let target = pendingAudioSeek else { return }
        let dur = item.duration.seconds
        guard dur.isFinite, dur > 1 else { return }
        let expected = resolvedSongDuration()
        if expected > 15, dur + 8 < expected {
            return
        }
        pendingAudioSeek = nil
        let cap = min(target, max(0, dur - 0.4))
        guard cap > 1 else { return }
        seek(to: cap)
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
                self.player?.playImmediately(atRate: self.playbackSpeed)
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
        spuriousAudioEndCount = 0
        lastError = nil
        isBuffering = true
        play(url: videoURL, resumePlaying: true, seekTo: position > 1 ? position : nil)
        reprimeNextTrackForCurrentMode()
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

    /// Prepare next VOD resolve, then prime its AVPlayerItem when ready.
    /// Call only after the current track reaches `stream.ready` so we do not contend
    /// with the first googlevideo open.
    private func scheduleNextTrackPrepare(afterCurrentVideoId currentId: String) {
        cancelScheduledNextPrepare()
        // Live HLS current track: skip (bridge busy / next may also be live).
        if isPlayingHLS { return }
        guard let next = nextPrepareQueueItem(), !next.isLive else { return }
        let nextId = next.videoId
        nextPrepareScheduleTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard self.nowPlaying?.videoId == currentId else { return }
            guard !self.isPlayingHLS else { return }
            guard let stillNext = self.nextPrepareQueueItem(),
                  stillNext.videoId == nextId,
                  !stillNext.isLive
            else { return }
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
        cachePreparedNextTrack(resolved)
        #endif
        NextTrackPrimer.shared.prime(
            videoId: nextId,
            playback: resolved,
            resolvedAt: snapshot?.resolvedAt ?? Date(),
            expireAt: snapshot?.expireAt ?? PlaybackPreparer.expireDate(from: playback),
            preferAudio: prefersAudio,
            bufferAhead: bufferAhead
        )
    }

    private func nextPrimeMatchesMode(videoId: String, playback: VideoPlayback) -> Bool {
        guard let url = PlaybackFormatSelector.playbackURL(in: playback, preferAudio: prefersAudio) else {
            return false
        }
        return NextTrackPrimer.shared.bufferedURL(videoId: videoId) == url
    }

    /// The next opening follows the current mode: audio buffers 141/140/139, video buffers muxed.
    private func reprimeNextTrackForCurrentMode() {
        guard !isPlayingHLS else { return }
        guard let currentId = nowPlaying?.videoId else { return }
        guard let next = nextPrepareQueueItem(), !next.isLive else { return }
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
    private func cachePreparedNextTrack(_ playback: VideoPlayback) {
        guard PlaybackStorePolicy.allowsDirectKickoffPlayback else { return }
        let item = nextPrepareQueueItem()
        MacSongCacheDownloads.startPrepared(
            playback: playback,
            title: item?.title ?? playback.title,
            channelName: item?.channelName ?? playback.channelName,
            thumbnailURL: item?.thumbnailURL ?? playback.thumbnailURL,
            libraryStore: libraryStore
        )
    }
    #endif

    private func cancelScheduledNextPrepare() {
        nextPrepareScheduleTask?.cancel()
        nextPrepareScheduleTask = nil
    }

    private func refreshNextPrepareIfNeeded() {
        #if targetEnvironment(macCatalyst)
        return
        #endif
        guard !isPlayingHLS else { return }
        guard let next = nextPrepareQueueItem(), !next.isLive else { return }
        let nextId = next.videoId
        let primeBefore = NextTrackPrimer.shared.readyVideoId
        PlaybackPreparer.shared.refreshIfStale(videoId: nextId, preferLiveHLS: false)
        // After a mid-song refresh, rebuild the prime item when resolve finishes.
        if primeBefore == nextId, NextTrackPrimer.shared.readyVideoId != nextId,
           let currentId = nowPlaying?.videoId
        {
            nextPrepareScheduleTask?.cancel()
            nextPrepareScheduleTask = Task { [weak self] in
                await self?.primeNextTrackIfPossible(videoId: nextId, currentId: currentId)
            }
        }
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

    #if targetEnvironment(macCatalyst)
    /// Save the song that is playing once it passes the Mac progress setting.
    private func checkPlaybackStoreThreshold(position: Double, duration: Double?) {
        guard PlaybackStorePolicy.allowsDirectKickoffPlayback,
              !playbackStoreThresholdMet,
              !isPlayingHLS,
              let duration,
              duration.isFinite,
              duration > 0,
              position.isFinite,
              position / duration >= Double(MacPlaybackCacheStore.startPercent) / 100,
              let ctx = playbackStoreContext,
              ctx.videoId == nowPlaying?.videoId,
              PlaybackStorePolicy.isStorableDuration(seconds: duration)
        else { return }

        playbackStoreThresholdMet = true
        let videoId = ctx.videoId
        let streamURL = ctx.streamURL
        let itag = ctx.itag
        let mimeType = ctx.mimeType
        PlayProbe.log(
            SaltedLiteral.probeSchedule,
            videoId: videoId,
            "itag=\(itag) progress=\(Int((position / duration * 100).rounded()))% pos=\(Int(position.rounded()))s"
        )
        let thumbnailURL = nowPlaying?.thumbnailURL
        Task {
            let saved = await PlaybackMediaStore.shared.schedulePersist(
                videoId: videoId,
                sourceURL: streamURL,
                itag: itag,
                mimeType: mimeType,
                thumbnailURL: thumbnailURL
            )
            let cached = await PlaybackMediaStore.shared.cachedSnapshots()
            await MainActor.run {
                self.libraryStore?.syncOfflinePlaylist(cached: cached)
                if saved {
                    MacCachedMediaIndex.shared.includeSaved([videoId])
                }
                self.applyCachedCoverToNowPlayingIfNeeded(videoId: videoId)
            }
        }
    }

    /// Swap remote artwork for the on-disk cover once the Mac save finishes.
    private func applyCachedCoverToNowPlayingIfNeeded(videoId: String) {
        guard nowPlaying?.videoId == videoId,
              let cover = PlaybackCachedCover.resolveURL(videoId: videoId),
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
    #endif

    /// During the final minute, ensure next resolve is fresh and its AVPlayerItem is primed.
    private func checkNextPrepareNearEnd(position: Double, duration: Double?) {
        guard !isPlayingHLS,
              let duration,
              duration.isFinite,
              duration > 0,
              position.isFinite,
              duration - position <= 60,
              let next = nextPrepareQueueItem(),
              !next.isLive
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
                preferAudio: prefersAudio,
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
                    guard player.currentItem?.status == .readyToPlay else { return }
                    // First audible frames — hide the resolve/open spinner.
                    self.isBuffering = false
                    self.noteSuccessfulPlaybackIfNeeded(videoId: expectedVideoId)
                case .paused:
                    if player.currentItem?.status == .readyToPlay, !self.isPlaying {
                        self.isBuffering = false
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
                    self.applyPendingAudioSeek(on: item)
                    // Paused load: spinner can drop once the item is ready.
                    // Playing load: wait until `timeControlStatus == .playing`.
                    if videoId == nil || self.nowPlaying?.videoId == videoId {
                        if !self.isPlaying || self.player?.timeControlStatus == .playing {
                            self.isBuffering = false
                        }
                        if self.isPlaying, self.player?.timeControlStatus == .playing {
                            self.noteSuccessfulPlaybackIfNeeded(videoId: videoId)
                        }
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
                    if self.playsAudioOnly {
                        self.handoffProbe(
                            "audio.item.fail",
                            "code=\(ns?.code ?? -1) domain=\(ns?.domain ?? "-") \(flags) \(err) \(underlying)"
                        )
                        let position = max(self.audioResumePosition, self.positionSeconds)
                        if self.advanceAudioCandidate(reason: "item-failed", position: position) {
                            return
                        }
                        if self.fallbackAudioToVideo(position: position) {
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
                    self.isBuffering = false
                    self.isPlaying = false
                    self.syncPausedState()
                    self.lastError = err
                    AppAnalytics.playFail(
                        videoId: videoId ?? "",
                        error: err,
                        retried: self.streamOpenReresolveUsed || self.streamTimeoutReresolveUsed || self.preparePlaybackRetryUsed
                    )
                    if self.tryAutoSkipOnFailure(failedVideoId: videoId) {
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
                if self.playsAudioOnly {
                    self.handoffProbe("audio.failToEnd", "\(flags) \(err)")
                    let position = max(self.audioResumePosition, self.positionSeconds)
                    if self.advanceAudioCandidate(reason: "fail-to-end", position: position) {
                        return
                    }
                    if self.fallbackAudioToVideo(position: position) {
                        return
                    }
                }
                self.isBuffering = false
                self.isPlaying = false
                self.syncPausedState()
                self.lastError = err
                if self.tryAutoSkipOnFailure(failedVideoId: videoId) {
                    return
                }
                self.refreshRemoteCommandEnabled()
            }
        }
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
            player?.playImmediately(atRate: playbackSpeed)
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
        syncPausedState()
        PlaybackSessionStore.clear()
    }

    /// End-of-queue with Repeat Off — mirrors Android `handlePlaybackEnded` clear path.
    private func stopAndClearQueueForRepeatOff() {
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
        syncPausedState()
        PlaybackSessionStore.clear()
    }

    func seek(to seconds: Double) {
        let upper = durationSeconds > 0 ? durationSeconds : seconds
        let clamped = min(max(0, seconds), upper)
        seekGeneration += 1
        let generation = seekGeneration
        isSeekInProgress = true
        positionSeconds = clamped
        updateNowPlayingInfo()

        guard let player else {
            isSeekInProgress = false
            return
        }

        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        // Zero tolerance avoids "near enough" snaps that feel like the thumb jumped back.
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                guard generation == self.seekGeneration else { return }
                self.isSeekInProgress = false
                if finished {
                    let actual = player.currentTime().seconds
                    if actual.isFinite {
                        self.positionSeconds = actual
                    }
                    self.updateNowPlayingInfo()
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
        player?.playImmediately(atRate: playbackSpeed)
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
        player?.playImmediately(atRate: playbackSpeed)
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
                    player.playImmediately(atRate: self.playbackSpeed)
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
        player?.playImmediately(atRate: playbackSpeed)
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
        player?.playImmediately(atRate: playbackSpeed)
        persistSession(immediate: true)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            // Only keep playing under our own muted full-screen ad. Yield to every other interrupter
            // (YouTube / Safari / Podcasts / …) so two players never run at once.
            if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting {
                if isPlaying {
                    syncPlayingState()
                    player?.playImmediately(atRate: playbackSpeed)
                }
                return
            }
            if isFullScreenAdAudioHold {
                endFullScreenAdPlaybackHold()
            }
            // A game can interrupt just by opening. Don't release the session
            // until its audio has actually stayed in front of ours.
            interruptionYieldTask?.cancel()
            interruptionYieldTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                guard resumeAfterInterruption || isPlaying else { return }
                guard AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint else { return }
                yieldToOtherApp()
            }
        case .ended:
            interruptionYieldTask?.cancel()
            if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting {
                if resumeAfterInterruption || isPlaying {
                    isPlaying = true
                    syncPlayingState()
                    player?.playImmediately(atRate: playbackSpeed)
                }
                resumeAfterInterruption = false
                return
            }
            let session = AVAudioSession.sharedInstance()
            // Games often interrupt on launch and never set `.shouldResume`.
            // Resume when they are not still asking us to stay silent.
            if resumeAfterInterruption,
               !session.secondaryAudioShouldBeSilencedHint
            {
                resumeAfterInterruption = false
                if player != nil, !isPlaying {
                    isPlaying = true
                }
                if isPlaying {
                    syncPlayingState()
                    player?.playImmediately(atRate: playbackSpeed)
                } else {
                    syncPausedState()
                }
            } else {
                resumeAfterInterruption = false
                syncPausedState()
            }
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
            guard resumeAfterSecondaryAudioSilence else { return }
            resumeAfterSecondaryAudioSilence = false
            guard nowPlaying != nil, player != nil else { return }
            guard !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint else { return }
            isPlaying = true
            syncPlayingState()
            player?.playImmediately(atRate: playbackSpeed)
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
                if let item = player.currentItem {
                    self.applyPendingAudioSeek(on: item)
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
                    #if targetEnvironment(macCatalyst)
                    self.checkPlaybackStoreThreshold(position: position, duration: duration)
                    #endif
                    self.persistHistoryProgressIfNeeded(force: false)
                    self.noteLibrarySavePrompt(position: position, duration: duration)
                }
                self.checkSleepTimerExpired()
                self.refreshNextPrepareIfNeeded()
                self.noteOtherAppAudioIfNeeded()
                self.updateNowPlayingElapsed()
                self.persistSession(immediate: false)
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
        libraryStore?.updateLastPlayedProgress(trackId: videoId, progressMs: progressMs)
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
    }

    /// Record history / gates only after AVPlayer is actually playing (not resolve-only).
    private func noteSuccessfulPlaybackIfNeeded(videoId: String?) {
        guard let videoId, !videoId.isEmpty else { return }
        guard videoId == nowPlaying?.videoId else { return }
        guard successfulPlaybackRecordedVideoId != videoId else { return }
        successfulPlaybackRecordedVideoId = videoId
        consecutiveAutoSkipFailures = 0
        guard let playing = nowPlaying else { return }

        let openMs = probeStreamElapsedMs()
        AppAnalytics.playStart(videoId: videoId, openMs: openMs, source: analyticsPlaySource)

        let playedBefore = libraryStore?.successfullyPlayedSongCount() ?? 0
        libraryStore?.recordPlayback(
            playing,
            durationSeconds: pendingResolvedDurationSeconds,
            progressMs: Int64(max(0, positionSeconds) * 1000)
        )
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
                if self.playsAudioOnly {
                    self.handleAudioItemEnded(ended)
                    return
                }
                self.handlePlaybackEnded()
            }
        }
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
            player?.playImmediately(atRate: playbackSpeed)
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
    func publishPhoneWidgetSnapshot(force: Bool = false) {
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
            reloadImmediately: force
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
                player?.playImmediately(atRate: playbackSpeed)
            }
            return
        }
        // Already paused, including a yield while resigning active. Re-activating
        // here takes the session back, so the video app never gets it.
        guard isPlaying else { return }
        player?.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        // Already playing: do not call `setActive` again. That races the other
        // app and both stay audible, with no interruption delivered to us.
        if player?.timeControlStatus != .playing,
           !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint
        {
            activatePlaybackAudioSession(allowMixWithOthers: isFullScreenAdAudioHold)
            player?.playImmediately(atRate: playbackSpeed)
        }
        publishNowPlaying()
        scheduleOtherAppYieldWatch()
    }

    /// Pause locally, push that paused state, then release the session.
    /// Now Playing is ignored if the session is already inactive, so sync comes first.
    private func yieldToOtherApp() {
        if isFullScreenAdAudioHold, AdFullScreenCoordinator.isPresenting { return }
        otherAudioPlayingSince = nil
        if isPlaying {
            resumeAfterSecondaryAudioSilence = true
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
            if AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint {
                yieldToOtherApp()
                return
            }
            // Switching apps often pauses AVPlayer for a moment. Releasing the
            // session here stops music that should keep playing in the background.
            guard !didAttemptBackgroundResume else { return }
            didAttemptBackgroundResume = true
            syncPlayingState()
            player?.playImmediately(atRate: playbackSpeed)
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
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            #if DEBUG
            print("[YTLite.Playback] AVAudioSession deactivate failed: \(error)")
            #endif
        }
    }

    private func updateNowPlayingInfo() {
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
        publishPhoneWidgetSnapshot()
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
        guard let url = PlaybackCachedCover.resolvedThumbnail(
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
                    // Force widget reload after cover lands — WidgetKit often
                    // coalesces the earlier nil-artwork timeline refresh.
                    self.updateNowPlayingInfo()
                    self.publishPhoneWidgetSnapshot(force: true)
                }
            }
        }
    }

    /// Prefer an already-decoded cover so skip-to-next can update the widget immediately.
    private static func syncArtworkCandidate(videoId: String, url: URL) -> UIImage? {
        // Prefer bytes for this exact thumbnail URL (memory/disk) over a possibly
        // stale per-videoId widget cache from an older artwork URL.
        if let fresh = ImageStore.shared.syncImage(for: url, maxPixelSize: 640) {
            return fresh
        }
        return PhoneWidgetArtworkStore.load(videoId: videoId)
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
            thumbnailURL: PlaybackCachedCover.resolvedThumbnail(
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
        positionSeconds = max(0, snapshot.positionSeconds)
        durationSeconds = max(0, snapshot.durationSeconds)
        pendingSeekSeconds = positionSeconds
        isPlaying = false
        isBuffering = false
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
            guard title != item.title || channel != item.channelName else { return item }
            return VideoItem(
                videoId: item.videoId,
                title: title,
                channelName: channel,
                subtitle: item.subtitle,
                thumbnailURL: item.thumbnailURL,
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
            if title != playing.title || channel != playing.channelName {
                nowPlaying = NowPlayingItem(
                    videoId: playing.videoId,
                    title: title,
                    channelName: channel,
                    thumbnailURL: playing.thumbnailURL ?? item.thumbnailURL,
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
        persistSession(immediate: true)
    }

    private func persistSession(immediate: Bool) {
        persistTask?.cancel()
        persistTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled else { return }
            writeSessionSnapshot()
        }
        if immediate {
            // Also write synchronously so force-quit after background still has data.
            writeSessionSnapshot()
        }
    }

    private func writeSessionSnapshot() {
        guard nowPlaying != nil, !queue.isEmpty else {
            cachedPersistedQueueIds = []
            cachedPersistedItems = []
            cachedPersistedOriginalIds = []
            cachedPersistedOriginal = nil
            PlaybackSessionStore.clear()
            return
        }
        let snapshot = PlaybackSessionSnapshot(
            items: persistedItems(for: queue),
            currentIndex: queueIndex.clamped(to: 0...(queue.count - 1)),
            sourcePlaylistId: sourcePlaylistId,
            positionSeconds: positionSeconds,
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
        let ids = items.map(\.videoId)
        if ids == cachedPersistedQueueIds {
            return cachedPersistedItems
        }
        let mapped = items.map(PersistedQueueItem.from)
        cachedPersistedQueueIds = ids
        cachedPersistedItems = mapped
        return mapped
    }

    private func persistedOriginalOrder() -> [PersistedQueueItem]? {
        guard let originalOrder else {
            cachedPersistedOriginalIds = []
            cachedPersistedOriginal = nil
            return nil
        }
        let ids = originalOrder.map(\.videoId)
        if ids == cachedPersistedOriginalIds, let cached = cachedPersistedOriginal {
            return cached
        }
        let mapped = originalOrder.map(PersistedQueueItem.from)
        cachedPersistedOriginalIds = ids
        cachedPersistedOriginal = mapped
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

/// Fetches a YouTube adaptive audio URL for AVPlayer.
///
/// itag 140/139 are DASH fMP4. AVPlayer rejects the `dash` major brand (OSStatus -12935)
/// and often receives HTTP 403 when it probes the CDN itself. This loader performs the
/// range requests with the app's stream headers and rewrites that brand to `mp42`.
final class AudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "ytlite-audio"

    let callbackQueue = DispatchQueue(label: "ytlite.audio-loader")
    private let remoteURL: URL
    private let headers: [String: String]
    private let fallbackHeaders: [String: String]
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var didLog = false

    init(remoteURL: URL, headers: [String: String], fallbackHeaders: [String: String]) {
        self.remoteURL = remoteURL
        self.headers = headers
        self.fallbackHeaders = fallbackHeaders
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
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
            guard let self else { return }
            await self.fulfill(loadingRequest)
            self.lock.lock()
            self.tasks.removeValue(forKey: id)
            self.lock.unlock()
        }
        lock.lock()
        tasks[id] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let id = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = tasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }

    private func fulfill(_ loadingRequest: AVAssetResourceLoadingRequest) async {
        do {
            try await transfer(loadingRequest)
            if Task.isCancelled { return }
            loadingRequest.finishLoading()
        } catch {
            if Task.isCancelled { return }
            loadingRequest.finishLoading(with: error)
        }
    }

    private func transfer(_ loadingRequest: AVAssetResourceLoadingRequest) async throws {
        let dataRequest = loadingRequest.dataRequest
        var offset = dataRequest?.requestedOffset ?? 0
        var remaining = remainingBytes(dataRequest)
        var filledInfo = false
        while remaining > 0 {
            if Task.isCancelled { return }
            let ask = min(remaining, 512 * 1024)
            let result = try await fetch(offset: offset, length: ask)
            if result.http.statusCode == 416 {
                if offset == 0 {
                    logOnce(status: 416, total: result.total ?? -1, body: result.data, fileOffset: offset, retry: result.usedFallback)
                    throw NSError(domain: "YTLiteAudio", code: 416, userInfo: [NSLocalizedDescriptionKey: "HTTP 416"])
                }
                return
            }
            if result.http.statusCode >= 400 {
                logOnce(status: result.http.statusCode, total: result.total ?? -1, body: result.data, fileOffset: offset, retry: result.usedFallback)
                throw NSError(
                    domain: "YTLiteAudio",
                    code: result.http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(result.http.statusCode)"]
                )
            }
            let piece = slice(result.data, http: result.http, offset: offset, length: ask)
            let patched = rewriteDashBrand(piece, fileOffset: offset)
            logOnce(status: result.http.statusCode, total: result.total ?? -1, body: piece, fileOffset: offset, retry: result.usedFallback)
            if !filledInfo, let info = loadingRequest.contentInformationRequest {
                let total = result.total ?? (offset + Int64(patched.count))
                info.contentType = AVFileType.mp4.rawValue
                info.isByteRangeAccessSupported = true
                info.contentLength = max(total, 1)
                filledInfo = true
            }
            if dataRequest == nil { return }
            if patched.isEmpty { return }
            dataRequest?.respond(with: patched)
            offset += Int64(patched.count)
            remaining -= Int64(patched.count)
            if let total = result.total, offset >= total { return }
            if Int64(patched.count) < ask { return }
        }
    }

    private func remainingBytes(_ dataRequest: AVAssetResourceLoadingDataRequest?) -> Int64 {
        guard let dataRequest else { return 2 }
        if dataRequest.requestsAllDataToEndOfResource || dataRequest.requestedLength > 8_000_000 {
            return Int64.max
        }
        return max(Int64(dataRequest.requestedLength), 1)
    }

    private func fetch(offset: Int64, length: Int64) async throws -> FetchResult {
        let first = try await send(offset: offset, length: length, headers: headers)
        if first.statusCode != 403 {
            return FetchResult(data: first.data, http: first, total: resolvedLength(http: first, bodyCount: first.data.count, offset: offset), usedFallback: false)
        }
        let second = try await send(offset: offset, length: length, headers: fallbackHeaders)
        return FetchResult(
            data: second.data,
            http: second,
            total: resolvedLength(http: second, bodyCount: second.data.count, offset: offset),
            usedFallback: true
        )
    }

    private func send(offset: Int64, length: Int64, headers: [String: String]) async throws -> HTTPURLResponseBox {
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 20
        let end = offset + length - 1
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return HTTPURLResponseBox(statusCode: http.statusCode, headers: http.allHeaderFields, data: data)
    }

    private func resolvedLength(http: HTTPURLResponseBox, bodyCount: Int, offset: Int64) -> Int64? {
        totalLength(http: http, bodyCount: bodyCount, offset: offset) ?? contentLengthQuery()
    }

    private func contentLengthQuery() -> Int64? {
        URLComponents(url: remoteURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "clen" }?
            .value
            .flatMap(Int64.init)
    }

    private func totalLength(http: HTTPURLResponseBox, bodyCount: Int, offset: Int64) -> Int64? {
        if let header = http.value(forHTTPHeaderField: "Content-Range") {
            let total = header.split(separator: "/").last.map(String.init) ?? ""
            if total != "*", let n = Int64(total), n > 0 { return n }
        }
        if http.statusCode == 200 {
            if let header = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(header), n > 0 {
                return n
            }
            if offset == 0, bodyCount > 0 { return Int64(bodyCount) }
        }
        return nil
    }

    /// A 200 that ignored `Range` is the whole file. Keep only the window AVPlayer asked for.
    private func slice(_ data: Data, http: HTTPURLResponseBox, offset: Int64, length: Int64) -> Data {
        if http.statusCode == 206 { return data }
        let start = Int(offset)
        guard start < data.count else { return Data() }
        let end = min(data.count, start + Int(length))
        return data.subdata(in: start..<end)
    }

    /// YouTube adaptive AAC uses major brand `dash`, which AVPlayer rejects.
    private func rewriteDashBrand(_ data: Data, fileOffset: Int64) -> Data {
        let start = Int(fileOffset)
        guard start < 64, data.count >= 8 else { return data }
        var copy = data
        let ftyp = Array("ftyp".utf8)
        let dash = Array("dash".utf8)
        let mp42 = Array("mp42".utf8)
        let limit = min(copy.count - 8, max(0, 64 - start))
        var index = 0
        while index <= limit {
            let tag = index + 4
            if copy[index..<tag].elementsEqual(ftyp), tag + 4 <= copy.count,
               copy[tag..<(tag + 4)].elementsEqual(dash) {
                copy.replaceSubrange(tag..<(tag + 4), with: mp42)
                return copy
            }
            index += 1
        }
        return data
    }

    private func logOnce(status: Int, total: Int64, body: Data, fileOffset: Int64, retry: Bool) {
        lock.lock()
        let first = !didLog
        didLog = true
        lock.unlock()
        guard first else { return }
        let brand = brandLabel(body, fileOffset: fileOffset)
        print(
            "[YTLite.Handoff] [audio.http] status=\(status) total=\(total) bytes=\(body.count) brand=\(brand) retry=\(retry ? 1 : 0) host=\(remoteURL.host ?? "-")"
        )
    }

    private func brandLabel(_ data: Data, fileOffset: Int64) -> String {
        let start = Int(fileOffset)
        guard start <= 8, start + data.count >= 12 else { return "-" }
        let local = 8 - start
        let bytes = data[local..<(local + 4)]
        return String(bytes: bytes, encoding: .ascii) ?? "-"
    }
}

private struct FetchResult {
    let data: Data
    let http: HTTPURLResponseBox
    let total: Int64?
    let usedFallback: Bool
}

private struct HTTPURLResponseBox {
    let statusCode: Int
    let headers: [AnyHashable: Any]
    let data: Data

    func value(forHTTPHeaderField field: String) -> String? {
        for (key, value) in headers {
            guard let name = key as? String, name.caseInsensitiveCompare(field) == .orderedSame else { continue }
            return value as? String
        }
        return nil
    }
}

