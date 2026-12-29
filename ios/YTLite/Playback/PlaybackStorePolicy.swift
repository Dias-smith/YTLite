import Combine
import Foundation
import Network

/// Rules for automatic local playback media persistence.
enum PlaybackStorePolicy {
    static let maxStorableDurationSeconds = 30 * 60

    static func isStorableDuration(seconds: Double?) -> Bool {
        guard let seconds, seconds.isFinite, seconds > 0 else { return true }
        #if targetEnvironment(macCatalyst)
        let limit = Double(MacPlaybackSaveStore.maxMinutes * 60)
        #else
        let limit = Double(maxStorableDurationSeconds)
        #endif
        return seconds <= limit
    }

    static func storeKey(videoId: String, itag: Int?) -> String {
        if let itag { return "\(videoId):\(itag)" }
        return videoId
    }

    static func fileExtension(for mimeType: String) -> String {
        let mime = mimeType.lowercased()
        if mime.contains("audio/mp4") || mime.contains("audio/aac") || mime.contains("audio/m4a") {
            return "m4a"
        }
        if mime.contains("audio/mpeg") || mime.contains("audio/mp3") {
            return "mp3"
        }
        if mime.contains("video/mp4") || mime.contains("mp4") {
            return "mp4"
        }
        return "bin"
    }

    /// iPhone stream files are an online replay save. Mac stores streams when its own switch is on.
    static var isMediaSavePolicyEnabled: Bool {
        #if targetEnvironment(macCatalyst)
        return MacPlaybackSaveStore.isEnabled
        #else
        return false
        #endif
    }

    /// Mac may play a stored file while offline. iPhone online save is gated separately.
    static var allowsDirectKickoffPlayback: Bool {
        isMediaSavePolicyEnabled
    }

    /// iPhone and iPad keep a replay copy after the song has been heard far enough.
    static var isPhoneOnlineSaveEnabled: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return true
        #endif
    }

    /// History songs keep a phone replay copy only while they are among the newest plays.
    static let phoneOnlineSaveHistoryKeepCount = 50

    /// Start the phone replay save at 10 seconds, or once progress is past 10%.
    static func phoneOnlineSaveThresholdMet(position: Double, duration: Double?) -> Bool {
        guard position.isFinite, position >= 0 else { return false }
        if position >= 10 { return true }
        guard let duration, duration.isFinite, duration > 0 else { return false }
        return position / duration > 0.10
    }
}

/// Current network path. Phone replay-save files are readable only while this is connected.
enum PlaybackNetworkReachability {
    static let pathDidChangeNotification = Notification.Name("ytlite.playback.networkPathDidChange")

    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    private static var started = false
    private static var connected = false
    private static var hasPath = false

    static func prepare() {
        startIfNeeded()
    }

    static func isConnected() async -> Bool {
        startIfNeeded()
        for _ in 0..<20 {
            if snapshot().hasPath { return snapshot().connected }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return snapshot().connected
    }

    /// Last known path. False until the monitor has reported, so a save file is not opened early.
    static func isConnectedNow() -> Bool {
        startIfNeeded()
        let snap = snapshot()
        return snap.hasPath && snap.connected
    }

    private static func startIfNeeded() {
        lock.lock()
        let already = started
        if !already { started = true }
        lock.unlock()
        guard !already else { return }
        monitor.pathUpdateHandler = { path in
            let isConnected = path.status == .satisfied
            lock.lock()
            let changed = !hasPath || connected != isConnected
            connected = isConnected
            hasPath = true
            lock.unlock()
            guard changed else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: pathDidChangeNotification,
                    object: nil,
                    userInfo: ["connected": isConnected]
                )
            }
        }
        monitor.start(queue: DispatchQueue(label: "playback.network.reachability"))
    }

    private static func snapshot() -> (connected: Bool, hasPath: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (connected, hasPath)
    }
}

/// Phone replay-save membership. Rows read this set; download progress is not published.
@MainActor
final class PhoneOnlineSaveIndex: ObservableObject {
    static let shared = PhoneOnlineSaveIndex()
    @Published private(set) var videoIds: Set<String> = []

    func replace(_ ids: Set<String>) {
        if videoIds != ids {
            videoIds = ids
        }
    }

    func contains(_ videoId: String) -> Bool {
        videoIds.contains(videoId)
    }
}

#if targetEnvironment(macCatalyst)
/// One song's download ring. Other songs' progress does not publish this object.
@MainActor
final class MacSaveSongState: ObservableObject {
    @Published private(set) var fraction: Double?
    @Published private(set) var saved = false
    @Published private(set) var queued = false
    @Published private(set) var stalled = false

    fileprivate func apply(fraction: Double?, saved: Bool, queued: Bool, stalled: Bool) {
        if self.fraction != fraction { self.fraction = fraction }
        if self.saved != saved { self.saved = saved }
        if self.queued != queued { self.queued = queued }
        if self.stalled != stalled { self.stalled = stalled }
    }
}

/// Finished playback files, plus in-flight download fractions for the song-card control.
@MainActor
final class MacSavedMediaIndex: ObservableObject {
    static let shared = MacSavedMediaIndex()

    @Published private(set) var videoIds: Set<String> = []
    /// 0...0.99 while a file is downloading. Readable by the phone-sync board. Not published.
    private(set) var fractions: [String: Double] = [:]
    /// Songs whose byte progress has been still for `stallAfter`.
    private var stalledVideoIds: Set<String> = []
    private var songStates: [String: MacSaveSongState] = [:]
    private static let idleSong = MacSaveSongState()
    private var stallWatch: Task<Void, Never>?
    /// Bumped when a download starts or the user cancels, so a stale task cannot clear the next one.
    private var downloadGeneration: [String: UInt] = [:]
    private var activityAt: [String: Date] = [:]
    /// Queued, not started. The row keeps the download button until this is cleared.
    private var held: Set<String> = []
    /// No byte progress for this long means the ring can be tapped to cancel.
    static let stallAfter: TimeInterval = 8

    func songState(videoId: String) -> MacSaveSongState {
        if videoId.isEmpty { return Self.idleSong }
        if let existing = songStates[videoId] { return existing }
        let state = MacSaveSongState()
        songStates[videoId] = state
        publishSong(videoId)
        return state
    }

    private func publishSong(_ videoId: String) {
        songStates[videoId]?.apply(
            fraction: fractions[videoId],
            saved: videoIds.contains(videoId),
            queued: held.contains(videoId),
            stalled: stalledVideoIds.contains(videoId)
        )
    }

    /// Starts a visible download and returns the generation later progress updates must match.
    func beginDownload(videoId: String) -> UInt {
        let next = (downloadGeneration[videoId] ?? 0) &+ 1
        downloadGeneration[videoId] = next
        activityAt[videoId] = Date()
        held.remove(videoId)
        guard !videoIds.contains(videoId) else {
            publishSong(videoId)
            return next
        }
        fractions[videoId] = 0
        publishSong(videoId)
        ensureStallWatch()
        return next
    }

    func hold(videoId: String) {
        held.insert(videoId)
        publishSong(videoId)
    }

    func releaseHold(videoId: String) {
        guard held.remove(videoId) != nil else { return }
        activityAt[videoId] = Date()
        publishSong(videoId)
    }

    /// Waiting for a download slot. The row still shows the download button.
    func isQueued(videoId: String) -> Bool {
        held.contains(videoId)
    }

    func cancelDownload(videoId: String) {
        downloadGeneration[videoId] = (downloadGeneration[videoId] ?? 0) &+ 1
        activityAt.removeValue(forKey: videoId)
        held.remove(videoId)
        fractions.removeValue(forKey: videoId)
        dropStalled(videoId)
        publishSong(videoId)
    }

    func isStalled(videoId: String, now: Date = Date()) -> Bool {
        if held.contains(videoId) { return false }
        guard fractions[videoId] != nil, !videoIds.contains(videoId) else { return false }
        guard let at = activityAt[videoId] else { return true }
        return now.timeIntervalSince(at) >= Self.stallAfter
    }

    func owns(videoId: String, generation: UInt) -> Bool {
        downloadGeneration[videoId] == generation
    }

    func replace(_ ids: Set<String>) {
        let nextFractions = fractions.filter { !ids.contains($0.key) }
        guard ids != videoIds || nextFractions.count != fractions.count else { return }
        let touched = videoIds.symmetricDifference(ids)
            .union(Set(fractions.keys).subtracting(nextFractions.keys))
        videoIds = ids
        if nextFractions.count != fractions.count {
            fractions = nextFractions
        }
        for id in touched { publishSong(id) }
    }

    /// Record files that just finished. Does not drop other ids still shown as saved.
    func includeSaved(_ ids: Set<String>) {
        let merged = videoIds.union(ids)
        let nextFractions = fractions.filter { !merged.contains($0.key) }
        guard merged != videoIds || nextFractions.count != fractions.count else { return }
        let touched = videoIds.symmetricDifference(merged)
            .union(Set(fractions.keys).subtracting(nextFractions.keys))
        videoIds = merged
        if nextFractions.count != fractions.count {
            fractions = nextFractions
        }
        for id in touched { publishSong(id) }
    }

    func removeAll() {
        let touched = Set(songStates.keys)
        videoIds = []
        fractions = [:]
        stalledVideoIds = []
        for id in touched { publishSong(id) }
    }

    func setFraction(videoId: String, _ value: Double, generation: UInt? = nil) {
        if let generation, downloadGeneration[videoId] != generation { return }
        guard !videoIds.contains(videoId) else { return }
        activityAt[videoId] = Date()
        dropStalled(videoId)
        let clamped = min(0.99, max(0, value))
        if let current = fractions[videoId], abs(current - clamped) < 0.005 { return }
        fractions[videoId] = clamped
        publishSong(videoId)
        ensureStallWatch()
    }

    func clearFraction(videoId: String, generation: UInt? = nil) {
        if let generation, downloadGeneration[videoId] != generation { return }
        activityAt.removeValue(forKey: videoId)
        guard fractions[videoId] != nil else { return }
        fractions.removeValue(forKey: videoId)
        dropStalled(videoId)
        publishSong(videoId)
    }

    private func dropStalled(_ videoId: String) {
        guard stalledVideoIds.remove(videoId) != nil else { return }
        publishSong(videoId)
    }

    private func ensureStallWatch() {
        guard stallWatch == nil, !fractions.isEmpty else { return }
        stallWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.refreshStalledIds()
                if self.fractions.isEmpty { break }
            }
            guard let self else { return }
            self.stallWatch = nil
            if !self.fractions.isEmpty {
                self.ensureStallWatch()
            }
        }
    }

    private func refreshStalledIds() {
        let now = Date()
        var next = Set<String>()
        for videoId in fractions.keys where isStalled(videoId: videoId, now: now) {
            next.insert(videoId)
        }
        guard next != stalledVideoIds else { return }
        let changed = stalledVideoIds.symmetricDifference(next)
        stalledVideoIds = next
        for id in changed { publishSong(id) }
    }
}

/// Progressive URL the player is using for the song that is on now.
struct MacPlaybackStreamSource: Sendable {
    let videoId: String
    let streamURL: URL
    let itag: Int
    let mimeType: String
    let title: String
    let channelName: String
    let thumbnailURL: URL?
    let durationSeconds: Int
}

/// Starts a manual playback-file download for one song and refreshes the card indicator.
@MainActor
enum MacSongSaveDownloads {
    static func start(
        items: [VideoItem],
        libraryStore: LibraryStore?,
        playback: PlaybackController
    ) {
        for item in items {
            guard !item.isLive else { continue }
            let isCurrent = playback.nowPlaying?.videoId == item.videoId
            start(
                videoId: item.videoId,
                thumbnailURL: item.thumbnailURL,
                libraryStore: libraryStore,
                playingSource: isCurrent ? playback.macPlaybackStreamSource() : nil
            )
        }
    }

    /// Saved files are itag 18 when that muxed stream exists. The open player URL is reused only when it is already itag 18.
    private static func savedFormat(in formats: [StreamFormat]) -> StreamFormat? {
        if let itag18 = formats.first(where: { $0.itag == 18 && $0.isMuxed }) {
            return itag18
        }
        return PlaybackFormatSelector.select(formats: formats, preferVideo: true)
    }

    /// Up to three downloads at once. Later songs stay queued so a stall tap does not cancel them before they start.
    private static let maxConcurrent = 3
    private static var active = 0
    private static var queue: [DownloadJob] = []
    private static var pending: Set<String> = []
    private static var cancelled: Set<String> = []
    /// Phone asked the Mac to fetch a song. Called on the main actor when that download finishes.
    static var onSettled: (@MainActor (String, Bool) -> Void)?

    private struct DownloadJob {
        let videoId: String
        let thumbnailURL: URL?
        let libraryStore: LibraryStore?
        let direct: MacPlaybackStreamSource?
        let metadataSource: MacPlaybackStreamSource?
        let generation: UInt
    }

    /// Save a track from a URL that was just resolved for upcoming playback.
    static func startPrepared(
        playback: VideoPlayback,
        title: String,
        channelName: String,
        thumbnailURL: URL?,
        libraryStore: LibraryStore?
    ) {
        guard PlaybackStorePolicy.isMediaSavePolicyEnabled else { return }
        guard PlaybackStorePolicy.isStorableDuration(seconds: Double(playback.durationSeconds)) else { return }
        guard let format = savedFormat(in: playback.formats) else { return }
        let source = MacPlaybackStreamSource(
            videoId: playback.videoId,
            streamURL: format.url,
            itag: format.itag,
            mimeType: format.mimeType,
            title: title,
            channelName: channelName,
            thumbnailURL: thumbnailURL ?? playback.thumbnailURL,
            durationSeconds: playback.durationSeconds
        )
        start(
            videoId: playback.videoId,
            thumbnailURL: source.thumbnailURL,
            libraryStore: libraryStore,
            playingSource: source,
            trustPlayingSource: true
        )
    }

    static func start(
        videoId: String,
        thumbnailURL: URL?,
        libraryStore: LibraryStore?,
        playingSource: MacPlaybackStreamSource? = nil,
        trustPlayingSource: Bool = false
    ) {
        guard !videoId.isEmpty, !LocalTrackID.isLocal(videoId) else { return }
        let index = MacSavedMediaIndex.shared
        guard !index.videoIds.contains(videoId), index.fractions[videoId] == nil, !pending.contains(videoId) else { return }
        cancelled.remove(videoId)
        pending.insert(videoId)
        let generation = index.beginDownload(videoId: videoId)
        index.hold(videoId: videoId)
        let current = playingSource?.videoId == videoId ? playingSource : nil
        let direct: MacPlaybackStreamSource?
        if trustPlayingSource {
            direct = current
        } else {
            direct = current?.itag == 18 ? current : nil
        }
        queue.append(
            DownloadJob(
                videoId: videoId,
                thumbnailURL: thumbnailURL,
                libraryStore: libraryStore,
                direct: direct,
                metadataSource: current,
                generation: generation
            )
        )
        pump()
    }

    private static func pump() {
        while active < maxConcurrent, !queue.isEmpty {
            let job = queue.removeFirst()
            active += 1
            Task { @MainActor in
                pending.remove(job.videoId)
                MacSavedMediaIndex.shared.releaseHold(videoId: job.videoId)
                if cancelled.remove(job.videoId) != nil {
                    MacSavedMediaIndex.shared.clearFraction(videoId: job.videoId, generation: job.generation)
                } else if MacSavedMediaIndex.shared.owns(videoId: job.videoId, generation: job.generation),
                          !MacSavedMediaIndex.shared.videoIds.contains(job.videoId) {
                    await runDownload(
                        videoId: job.videoId,
                        thumbnailURL: job.thumbnailURL,
                        libraryStore: job.libraryStore,
                        direct: job.direct,
                        metadataSource: job.metadataSource,
                        generation: job.generation
                    )
                }
                active -= 1
                pump()
            }
        }
    }

    private static func runDownload(
        videoId: String,
        thumbnailURL: URL?,
        libraryStore: LibraryStore?,
        direct: MacPlaybackStreamSource?,
        metadataSource: MacPlaybackStreamSource?,
        generation: UInt
    ) async {
        var saved = false
        var resolved: VideoPlayback?
        for _ in 0..<2 {
            guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
            await PlaybackMediaStore.shared.cancelPersist(videoId: videoId)
            resolved = nil
            do {
                if let direct {
                    saved = await PlaybackMediaStore.shared.schedulePersist(
                        videoId: videoId,
                        sourceURL: direct.streamURL,
                        itag: direct.itag,
                        mimeType: direct.mimeType,
                        thumbnailURL: thumbnailURL ?? direct.thumbnailURL,
                        generation: generation
                    )
                } else {
                    let playback = try await StreamResolver.shared.resolvePlayback(videoId: videoId)
                    resolved = playback
                    guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
                    guard let format = savedFormat(in: playback.formats) else {
                        throw URLError(.unsupportedURL)
                    }
                    saved = await PlaybackMediaStore.shared.schedulePersist(
                        videoId: videoId,
                        sourceURL: format.url,
                        itag: format.itag,
                        mimeType: format.mimeType,
                        thumbnailURL: thumbnailURL ?? playback.thumbnailURL,
                        generation: generation
                    )
                }
            } catch {
                saved = false
            }
            if saved { break }
        }
        let saved = await PlaybackMediaStore.shared.savedSnapshots()
        let playback = resolved
        guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
        if saved {
            let coverSource = thumbnailURL ?? metadataSource?.thumbnailURL ?? playback?.thumbnailURL
            await PlaybackMediaStore.shared.allowCovers(videoIds: [videoId])
            guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
            _ = await PlaybackMediaStore.shared.ensureCover(videoId: videoId, thumbnailURL: coverSource)
            guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
            MacSavedMediaIndex.shared.includeSaved([videoId])
        } else {
            MacSavedMediaIndex.shared.clearFraction(videoId: videoId, generation: generation)
        }
        guard MacSavedMediaIndex.shared.owns(videoId: videoId, generation: generation) else { return }
        if saved, let metadataSource, let libraryStore {
            _ = libraryStore.upsertTrack(
                from: VideoItem(
                    videoId: videoId,
                    title: metadataSource.title,
                    channelName: metadataSource.channelName,
                    thumbnailURL: PlaybackSavedCover.resolveURL(videoId: videoId)
                        ?? thumbnailURL
                        ?? metadataSource.thumbnailURL,
                    durationText: DurationFormat.text(seconds: metadataSource.durationSeconds)
                ),
                durationSeconds: metadataSource.durationSeconds
            )
            libraryStore.saveLocalOnly()
        } else if saved, let playback, let libraryStore {
            _ = libraryStore.upsertTrack(
                from: VideoItem(
                    videoId: videoId,
                    title: playback.title,
                    channelName: playback.channelName,
                    thumbnailURL: PlaybackSavedCover.resolveURL(videoId: videoId)
                        ?? thumbnailURL
                        ?? playback.thumbnailURL,
                    durationText: DurationFormat.text(seconds: playback.durationSeconds)
                ),
                durationSeconds: playback.durationSeconds
            )
            libraryStore.saveLocalOnly()
        }
        if saved {
            libraryStore?.applySavedCovers(videoIds: [videoId])
        }
        libraryStore?.syncOfflinePlaylist(saved: saved)
        onSettled?(videoId, saved)
    }

    /// Stops the in-flight file so the row can show the download button again.
    static func cancel(videoId: String) {
        guard !videoId.isEmpty else { return }
        queue.removeAll { $0.videoId == videoId }
        cancelled.insert(videoId)
        pending.remove(videoId)
        MacSavedMediaIndex.shared.cancelDownload(videoId: videoId)
        Task { await PlaybackMediaStore.shared.cancelPersist(videoId: videoId) }
    }
}

/// Mac playback-file switch. On until the user turns it off.
enum MacPlaybackSaveStore {
    private static let enabledKey = "mac.playback_media_save.v1"
    private static let percentKey = "mac.playback_media_save.percent.v1"
    private static let minutesKey = "mac.playback_media_save.max_minutes.v1"
    private static let legacyEnabledKey = "mac.playback_media_cache.v1"
    private static let legacyPercentKey = "mac.playback_media_cache.percent.v1"
    private static let legacyMinutesKey = "mac.playback_media_cache.max_minutes.v1"

    static var isEnabled: Bool {
        get {
            migrateDefaultsIfNeeded()
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Playback progress, 5...100 in steps of 5, before the current song is saved.
    static var startPercent: Int {
        get {
            migrateDefaultsIfNeeded()
            return stepped(UserDefaults.standard.object(forKey: percentKey) == nil ? 10 : UserDefaults.standard.integer(forKey: percentKey), 5, 100, 5)
        }
        set { UserDefaults.standard.set(stepped(newValue, 5, 100, 5), forKey: percentKey) }
    }

    /// Videos longer than this are not downloaded automatically. 5...240 in steps of 5.
    static var maxMinutes: Int {
        get {
            migrateDefaultsIfNeeded()
            return stepped(UserDefaults.standard.object(forKey: minutesKey) == nil ? 30 : UserDefaults.standard.integer(forKey: minutesKey), 5, 240, 5)
        }
        set { UserDefaults.standard.set(stepped(newValue, 5, 240, 5), forKey: minutesKey) }
    }

    private static func migrateDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: enabledKey) == nil, let legacy = defaults.object(forKey: legacyEnabledKey) {
            defaults.set(legacy, forKey: enabledKey)
        }
        if defaults.object(forKey: percentKey) == nil, let legacy = defaults.object(forKey: legacyPercentKey) {
            defaults.set(legacy, forKey: percentKey)
        }
        if defaults.object(forKey: minutesKey) == nil, let legacy = defaults.object(forKey: legacyMinutesKey) {
            defaults.set(legacy, forKey: minutesKey)
        }
    }

    private static func stepped(_ value: Int, _ lower: Int, _ upper: Int, _ step: Int) -> Int {
        let clamped = min(upper, max(lower, value))
        let snapped = lower + ((clamped - lower + step / 2) / step) * step
        return min(upper, max(lower, snapped))
    }
}
#endif
