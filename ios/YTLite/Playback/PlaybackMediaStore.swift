import Foundation
import UIKit

private struct PlaybackStoreEntry: Codable, Equatable {
    let videoId: String
    let storeKey: String
    let itag: Int
    let relativePath: String
    let fileSize: Int64
    var storedAt: Date
    var lastPlayedAt: Date
}

/// Local cover JPEG kept next to kickoff-saved media (`{videoId}/cover.jpg`).
enum PlaybackSavedCover {
    static let fileName = "cover.jpg"

    static var rootDirectory: URL {
        #if targetEnvironment(macCatalyst)
        // The system temporary folder is purgeable. macOS deletes it between launches, then the offline
        // list drops every row whose file is gone. Keep Mac downloads with app data.
        macPersistentRoot()
        #else
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(SaltedLiteral.playbackMediaFolder, isDirectory: true)
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private static let migrationLock = NSLock()
    private static var didMigrateLegacySave = false

    private static func macPersistentRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let directory = base.appendingPathComponent("PlaybackMedia", isDirectory: true)
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !didMigrateLegacySave else { return directory }
        didMigrateLegacySave = true
        let fm = FileManager.default
        if let saves = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let legacy = saves.appendingPathComponent(SaltedLiteral.playbackMediaFolder, isDirectory: true)
            if fm.fileExists(atPath: legacy.path) {
                try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
                if let items = try? fm.contentsOfDirectory(
                    at: legacy,
                    includingPropertiesForKeys: nil
                ) {
                    for item in items {
                        let dest = directory.appendingPathComponent(item.lastPathComponent)
                        guard !fm.fileExists(atPath: dest.path) else { continue }
                        try? fm.moveItem(at: item, to: dest)
                    }
                }
            }
        }
        return directory
    }
    #endif

    static func fileURL(videoId: String) -> URL {
        #if targetEnvironment(macCatalyst)
        // Mac covers stay beside the downloaded media, which already lives in Application Support.
        return rootDirectory
            .appendingPathComponent(videoId, isDirectory: true)
            .appendingPathComponent(fileName)
        #else
        // iPhone must not keep the only copy of a playlist cover in the system temporary folder.
        // The system can delete that folder, and the library row then points at nothing.
        return persistentCoverRoot
            .appendingPathComponent(videoId, isDirectory: true)
            .appendingPathComponent(fileName)
        #endif
    }

    private static var coverFileSave: [String: URL] = [:]
    private static var coverMisses: Set<String> = []

    /// Drop a remembered file lookup after a cover is saved or deleted.
    static func invalidateCoverLookup(videoId: String) {
        coverFileSave[videoId] = nil
        coverMisses.remove(videoId)
    }

    /// File URL when a saved cover exists (save-busted for `RemoteImage`).
    static func resolveURL(videoId: String) -> URL? {
        guard !videoId.isEmpty else { return nil }
        if coverMisses.contains(videoId) { return nil }
        if let saved = coverFileSave[videoId] { return saved }
        let candidates = [fileURL(videoId: videoId), legacySavesFileURL(videoId: videoId)]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            let busted = saveBustedFileURL(url)
            coverFileSave[videoId] = busted
            return busted
        }
        coverMisses.insert(videoId)
        return nil
    }

    /// On-disk cover when the file is still there. A missing `file://` row falls back to the remote poster.
    /// Imported songs keep their JPEG under `ImportMedia/<trackId>/cover.jpg`. A restored queue
    /// often has no thumbnail URL, and those tracks have no YouTube poster to fall back to.
    static func resolvedThumbnail(videoId: String, remote: URL?) -> URL? {
        if let custom = TrackThumbnailStorage.resolveURL(TrackThumbnailStorage.token(for: videoId)) {
            return custom
        }
        if let local = resolveURL(videoId: videoId) { return local }
        if let imported = ImportCoverStorage.existingURL(trackId: videoId) { return imported }
        if let remote, isLoadableThumbnail(remote) { return remote }
        return youtubePosterURL(videoId: videoId)
    }

    /// Covers saved before this build lived under the system temporary folder and may already have been purged.
    private static func legacySavesFileURL(videoId: String) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent(SaltedLiteral.playbackMediaFolder, isDirectory: true)
            .appendingPathComponent(videoId, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private static var persistentCoverRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PlaybackCovers", isDirectory: true)
    }

    private static func isMissingLocalFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    /// `importcover:` / `localthumb:` tokens parse as URLs, but nothing can load them.
    private static func isLoadableThumbnail(_ url: URL) -> Bool {
        if url.isFileURL { return !isMissingLocalFile(url) }
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "http" || scheme == "https"
    }

    private static func youtubePosterURL(videoId: String) -> URL? {
        guard !videoId.isEmpty, !LocalTrackID.isLocal(videoId) else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    private static func saveBustedFileURL(_ url: URL) -> URL {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate)?
            .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let stamp = Int(mtime * 1000)
        return URL(string: "\(url.absoluteString)#v=\(stamp)") ?? url
    }
}

/// Downloads a stream to disk and reports byte progress. The temp file must be moved
/// before `didFinishDownloadingTo` returns.
private final class PlaybackFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Result: Sendable {
        let fileURL: URL
        let statusCode: Int
    }

    private let startByte: Int64
    private let progressHandler: (@Sendable (Double) -> Void)?
    private let scratchURL: URL
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var paused = false
    private var started = false
    private var continuation: CheckedContinuation<Result, Error>?
    private var movedURL: URL?
    private var moveError: Error?
    private var lastReported = -1.0
    private var lastActivityReport = Date.distantPast
    private let fileManager = FileManager.default

    init(startByte: Int64, onProgress: (@Sendable (Double) -> Void)?) {
        self.startByte = startByte
        self.progressHandler = onProgress
        self.scratchURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ytlite-dl-\(UUID().uuidString)")
        super.init()
    }

    func download(_ request: URLRequest) async throws -> Result {
        let config = URLSessionConfiguration.ephemeral
        // A resolve can hold this download. Keep the request alive across that pause.
        config.timeoutIntervalForRequest = 20 * 60
        config.timeoutIntervalForResource = 20 * 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            let task = session.downloadTask(with: request)
            lock.lock()
            self.task = task
            let shouldStart = !paused
            if shouldStart { started = true }
            lock.unlock()
            if shouldStart { task.resume() }
        }
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        self.paused = paused
        let task = self.task
        var shouldResume = false
        var shouldSuspend = false
        if let task {
            if paused {
                shouldSuspend = started
            } else if !started {
                started = true
                shouldResume = true
            } else {
                shouldResume = true
            }
        }
        lock.unlock()
        if shouldSuspend { task?.suspend() }
        if shouldResume { task?.resume() }
    }

    func cancel() {
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 206, startByte > 0 {
                fraction = Double(startByte + totalBytesWritten) / Double(startByte + totalBytesExpectedToWrite)
            } else {
                fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            }
        } else {
            fraction = lastReported < 0 ? 0 : lastReported
        }
        let clamped = min(0.99, max(0, fraction))
        let changed = abs(clamped - lastReported) >= 0.005
        let due = now.timeIntervalSince(lastActivityReport) >= 0.2
        guard changed || due else { return }
        if changed { lastReported = clamped }
        lastActivityReport = now
        progressHandler?(clamped)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            if fileManager.fileExists(atPath: scratchURL.path) {
                try fileManager.removeItem(at: scratchURL)
            }
            try fileManager.moveItem(at: location, to: scratchURL)
            movedURL = scratchURL
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error {
            try? fileManager.removeItem(at: scratchURL)
            continuation.resume(throwing: error)
            return
        }
        if let moveError {
            continuation.resume(throwing: moveError)
            return
        }
        guard let file = movedURL, let http = task.response as? HTTPURLResponse else {
            continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        continuation.resume(returning: Result(fileURL: file, statusCode: http.statusCode))
    }
}

/// ***
actor PlaybackMediaStore {
    static let shared = PlaybackMediaStore()

    private let fileManager = FileManager.default
    private var index: [String: PlaybackStoreEntry] = [:]
    #if !targetEnvironment(macCatalyst)
    /// Phone replay copies. Kept out of `index` so Offline and the airplane badge stay unchanged.
    private var phoneOnlineIndex: [String: PlaybackStoreEntry] = [:]
    private var phoneOnlineLoaded = false
    /// Songs saved in Liked, Watch Later, or a custom playlist. Budget eviction leaves these files.
    private var phoneOnlinePlaylistProtected: Set<String> = []
    #endif
    private var inflightVideoIds: Set<String> = []
    private var inflightTokens: [String: InflightToken] = [:]
    private var persistTasks: [String: Task<Bool, Never>] = [:]
    /// Play resolve holds save downloads so the stream lookup gets the network first.
    private var resolveSaveHoldCount = 0
    private var resolveSaveHoldWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeDownloaders: [UUID: PlaybackFileDownloader] = [:]
    /// Bumped when every saved cover is wiped, so an in-flight save cannot rewrite one.
    private var coverEpoch: UInt = 0
    /// Bumped per song when that song's cover must be deleted.
    private var coverGeneration: [String: UInt] = [:]
    /// Songs whose cover must stay deleted until the next explicit save.
    private var coverBlocked: Set<String> = []

    private final class InflightToken {}
    private var loadedIndex = false

    /// Pause every save download. Nested resolves keep the hold until the last one ends.
    func beginSaveHoldForResolve() {
        resolveSaveHoldCount += 1
        guard resolveSaveHoldCount == 1 else { return }
        for downloader in activeDownloaders.values {
            downloader.setPaused(true)
        }
    }

    /// Resume save downloads after the matching resolve hold ends.
    func endSaveHoldForResolve() {
        guard resolveSaveHoldCount > 0 else { return }
        resolveSaveHoldCount -= 1
        guard resolveSaveHoldCount == 0 else { return }
        for downloader in activeDownloaders.values {
            downloader.setPaused(false)
        }
        let waiters = resolveSaveHoldWaiters
        resolveSaveHoldWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Completed offline copies. Partial downloads are not included.
    func savedSnapshots() -> [(videoId: String, fileSize: Int64)] {
        loadIndexIfNeeded()
        return index.values.map { ($0.videoId, $0.fileSize) }
    }

    /// Same completed copies, including when each file finished downloading.
    func savedDetails() -> [(videoId: String, fileSize: Int64, storedAt: Date)] {
        loadIndexIfNeeded()
        return index.values.map { ($0.videoId, $0.fileSize, $0.storedAt) }
    }

    #if targetEnvironment(macCatalyst)
    func localFileURL(videoId: String) -> URL? {
        loadIndexIfNeeded()
        guard let entry = index[videoId] else { return nil }
        let url = rootDirectory.appendingPathComponent(entry.relativePath)
        guard fileManager.fileExists(atPath: url.path) else {
            index.removeValue(forKey: videoId)
            persistIndex()
            return nil
        }
        return url
    }

    func touchLastPlayed(videoId: String) {
        loadIndexIfNeeded()
        guard var entry = index[videoId] else { return }
        entry.lastPlayedAt = Date()
        index[videoId] = entry
        persistIndex()
    }
    #endif

    func localCoverURL(videoId: String) -> URL? {
        PlaybackSavedCover.resolveURL(videoId: videoId)
    }

    #if !targetEnvironment(macCatalyst)
    /// Replay file for a song already saved on this phone. Starting playback must require a live network.
    func phoneOnlineSaveFileURL(videoId: String) -> URL? {
        loadPhoneOnlineIndexIfNeeded()
        guard let entry = phoneOnlineIndex[videoId] else { return nil }
        let url = phoneOnlineRoot.appendingPathComponent(entry.relativePath)
        guard fileManager.fileExists(atPath: url.path) else {
            phoneOnlineIndex.removeValue(forKey: videoId)
            persistPhoneOnlineIndex()
            publishPhoneOnlineSaveIdsToUI()
            return nil
        }
        return url
    }

    func phoneOnlineSavedIds() -> Set<String> {
        loadPhoneOnlineIndexIfNeeded()
        return Set(phoneOnlineIndex.keys)
    }

    func publishPhoneOnlineSaveIdsToUI() {
        let ids = Set(phoneOnlineIndex.keys)
        Task { @MainActor in
            PhoneOnlineSaveIndex.shared.replace(ids)
        }
    }

    func touchPhoneOnlineSave(videoId: String) {
        loadPhoneOnlineIndexIfNeeded()
        guard var entry = phoneOnlineIndex[videoId] else { return }
        entry.lastPlayedAt = Date()
        phoneOnlineIndex[videoId] = entry
        persistPhoneOnlineIndex()
    }

    /// Drop replay copies for history songs older than the keep window, unless a playlist still holds them.
    /// Songs that are not in history stay until the size budget removes them.
    func applyPhoneOnlineSaveRetention(
        playlistProtected: Set<String>,
        recentHistory: Set<String>,
        staleHistory: Set<String>
    ) {
        loadPhoneOnlineIndexIfNeeded()
        phoneOnlinePlaylistProtected = playlistProtected
        let victims = phoneOnlineIndex.keys.filter { videoId in
            guard !playlistProtected.contains(videoId) else { return false }
            guard !recentHistory.contains(videoId) else { return false }
            return staleHistory.contains(videoId)
        }
        for videoId in victims {
            removePhoneOnlineSave(videoId: videoId)
        }
        publishPhoneOnlineSaveIdsToUI()
    }

    @discardableResult
    func schedulePhoneOnlineSavePersist(
        videoId: String,
        sourceURL: URL,
        itag: Int,
        mimeType: String,
        thumbnailURL: URL? = nil
    ) async -> Bool {
        loadPhoneOnlineIndexIfNeeded()
        if phoneOnlineSaveFileURL(videoId: videoId) != nil {
            await persistCoverIfNeeded(videoId: videoId, thumbnailURL: thumbnailURL)
            return true
        }
        if inflightVideoIds.contains(videoId) {
            await persistTasks[videoId]?.value
            return phoneOnlineSaveFileURL(videoId: videoId) != nil
        }

        inflightVideoIds.insert(videoId)
        let token = InflightToken()
        inflightTokens[videoId] = token
        persistTasks[videoId]?.cancel()
        let task = Task { () -> Bool in
            var saved = false
            defer {
                Task { await self.clearInflight(videoId: videoId, token: token) }
            }
            do {
                try await self.fetchRemoteBytes(
                    videoId: videoId,
                    sourceURL: sourceURL,
                    itag: itag,
                    mimeType: mimeType,
                    destinationRoot: self.phoneOnlineRoot,
                    recordsPhoneOnlineSave: true
                )
                saved = self.phoneOnlineSaveFileURL(videoId: videoId) != nil
                if saved {
                    self.evictPhoneOnlineSaveIfNeeded(keeping: videoId)
                    PlayProbe.log(SaltedLiteral.probeSaved, videoId: videoId, "itag=\(itag) online-save")
                    await self.persistCoverIfNeeded(videoId: videoId, thumbnailURL: thumbnailURL)
                    self.publishPhoneOnlineSaveIdsToUI()
                }
            } catch is CancellationError {
                PlayProbe.log(SaltedLiteral.probeCancelled, videoId: videoId)
            } catch let error as URLError where error.code == .cancelled {
                PlayProbe.log(SaltedLiteral.probeCancelled, videoId: videoId)
            } catch {
                PlayProbe.log(
                    SaltedLiteral.probeFail,
                    videoId: videoId,
                    error.localizedDescription
                )
            }
            return saved
        }
        persistTasks[videoId] = task
        return await task.value
    }
    #endif

    #if targetEnvironment(macCatalyst)
    @discardableResult
    func schedulePersist(
        videoId: String,
        sourceURL: URL,
        itag: Int,
        mimeType: String,
        thumbnailURL: URL? = nil,
        generation: UInt? = nil
    ) async -> Bool {
        loadIndexIfNeeded()
        if localFileURL(videoId: videoId) != nil {
            await persistCoverIfNeeded(videoId: videoId, thumbnailURL: thumbnailURL)
            return true
        }
        if inflightVideoIds.contains(videoId) {
            await persistTasks[videoId]?.value
            return localFileURL(videoId: videoId) != nil
        }

        let boundGeneration: UInt?
        let ownsUI: Bool
        if let generation {
            boundGeneration = generation
            ownsUI = false
        } else {
            boundGeneration = await MainActor.run {
                MacSavedMediaIndex.shared.beginDownload(videoId: videoId)
            }
            ownsUI = true
        }
        inflightVideoIds.insert(videoId)
        let token = InflightToken()
        inflightTokens[videoId] = token
        persistTasks[videoId]?.cancel()
        let task = Task { () -> Bool in
            var saved = false
            defer {
                Task { await self.clearInflight(videoId: videoId, token: token) }
            }
            do {
                try await self.fetchRemoteBytes(
                    videoId: videoId,
                    sourceURL: sourceURL,
                    itag: itag,
                    mimeType: mimeType,
                    generation: boundGeneration
                )
                saved = self.localFileURL(videoId: videoId) != nil
                PlayProbe.log(SaltedLiteral.probeSaved, videoId: videoId, "itag=\(itag)")
                await self.persistCoverIfNeeded(videoId: videoId, thumbnailURL: thumbnailURL)
            } catch is CancellationError {
                PlayProbe.log(SaltedLiteral.probeCancelled, videoId: videoId)
            } catch let error as URLError where error.code == .cancelled {
                PlayProbe.log(SaltedLiteral.probeCancelled, videoId: videoId)
            } catch {
                PlayProbe.log(
                    SaltedLiteral.probeFail,
                    videoId: videoId,
                    error.localizedDescription
                )
            }
            if !saved, ownsUI {
                let id = videoId
                let gen = boundGeneration
                Task { @MainActor in
                    MacSavedMediaIndex.shared.clearFraction(videoId: id, generation: gen)
                }
            }
            return saved
        }
        persistTasks[videoId] = task
        return await task.value
    }
    #endif

    func cancelPersist(videoId: String) {
        persistTasks[videoId]?.cancel()
        persistTasks.removeValue(forKey: videoId)
        inflightVideoIds.remove(videoId)
        inflightTokens.removeValue(forKey: videoId)
    }

    /// ***
    func clearAll() {
        loadIndexIfNeeded()
        for videoId in Array(persistTasks.keys) {
            cancelPersist(videoId: videoId)
        }
        inflightVideoIds.removeAll()
        index.removeAll()
        coverEpoch &+= 1
        coverGeneration.removeAll()
        coverBlocked.removeAll()
        if fileManager.fileExists(atPath: rootDirectory.path) {
            try? fileManager.removeItem(at: rootDirectory)
        }
        loadedIndex = false
        #if !targetEnvironment(macCatalyst)
        phoneOnlineIndex.removeAll()
        phoneOnlineLoaded = false
        if fileManager.fileExists(atPath: phoneOnlineRoot.path) {
            try? fileManager.removeItem(at: phoneOnlineRoot)
        }
        publishPhoneOnlineSaveIdsToUI()
        #endif
        #if targetEnvironment(macCatalyst)
        publishSavedIdsToUI(clearProgress: true)
        #endif
    }

    /// ***
    func remove(videoId: String) {
        loadIndexIfNeeded()
        cancelPersist(videoId: videoId)
        discardLocalCover(videoId: videoId)
        if let entry = index.removeValue(forKey: videoId) {
            let fileURL = rootDirectory.appendingPathComponent(entry.relativePath)
            try? fileManager.removeItem(at: fileURL)
            try? fileManager.removeItem(at: fileURL.appendingPathExtension("partial"))
        }
        let videoDir = rootDirectory.appendingPathComponent(videoId, isDirectory: true)
        if fileManager.fileExists(atPath: videoDir.path) {
            try? fileManager.removeItem(at: videoDir)
        }
        persistIndex()
        #if !targetEnvironment(macCatalyst)
        removePhoneOnlineSave(videoId: videoId)
        #endif
        #if targetEnvironment(macCatalyst)
        publishSavedIdsToUI()
        #endif
    }

    #if targetEnvironment(macCatalyst)
    func publishSavedIdsToUI(clearProgress: Bool = false) {
        let ids = Set(savedSnapshots().map(\.videoId))
        Task { @MainActor in
            if clearProgress {
                MacSavedMediaIndex.shared.removeAll()
            } else {
                MacSavedMediaIndex.shared.replace(ids)
            }
        }
    }
    #endif

    // MARK: - Private

    private var rootDirectory: URL {
        PlaybackSavedCover.rootDirectory
    }

    private var indexURL: URL {
        rootDirectory.appendingPathComponent(SaltedLiteral.indexFileName)
    }

    private func waitForSaveHoldToEnd() async {
        while resolveSaveHoldCount > 0 {
            await withCheckedContinuation { continuation in
                resolveSaveHoldWaiters.append(continuation)
            }
        }
    }

    private func clearInflight(videoId: String, token: InflightToken) {
        guard inflightTokens[videoId] === token else { return }
        inflightTokens.removeValue(forKey: videoId)
        inflightVideoIds.remove(videoId)
        persistTasks.removeValue(forKey: videoId)
    }

    private func loadIndexIfNeeded() {
        guard !loadedIndex else { return }
        loadedIndex = true
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([PlaybackStoreEntry].self, from: data) {
            index = Dictionary(uniqueKeysWithValues: decoded.map { ($0.videoId, $0) })
            pruneMissingFiles()
        }
        adoptMediaFilesOnDisk()
    }

    /// A finished file stays downloaded even when `index.json` missed it.
    private func adoptMediaFilesOnDisk() {
        guard let folders = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return }
        var changed = false
        for folder in folders {
            let videoId = folder.lastPathComponent
            if videoId == SaltedLiteral.indexFileName || index[videoId] != nil { continue }
            let isDirectory = (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDirectory else { continue }
            guard let files = try? fileManager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else { continue }
            guard let media = files.first(where: { url in
                let name = url.lastPathComponent
                return name != PlaybackSavedCover.fileName && !name.hasSuffix(".partial")
            }) else { continue }
            let size = (try? media.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let itag = Int(media.deletingPathExtension().lastPathComponent) ?? 0
            let now = Date()
            index[videoId] = PlaybackStoreEntry(
                videoId: videoId,
                storeKey: PlaybackStorePolicy.storeKey(videoId: videoId, itag: itag),
                itag: itag,
                relativePath: "\(videoId)/\(media.lastPathComponent)",
                fileSize: size,
                storedAt: now,
                lastPlayedAt: now
            )
            changed = true
        }
        if changed { persistIndex() }
    }

    private func persistIndex() {
        let entries = index.values.sorted { $0.videoId < $1.videoId }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func pruneMissingFiles() {
        var changed = false
        for (videoId, entry) in index {
            let url = rootDirectory.appendingPathComponent(entry.relativePath)
            if !fileManager.fileExists(atPath: url.path) {
                index.removeValue(forKey: videoId)
                changed = true
            }
        }
        if changed { persistIndex() }
    }

    private func destinationRelativePath(videoId: String, itag: Int, mimeType: String) -> String {
        let ext = PlaybackStorePolicy.fileExtension(for: mimeType)
        return "\(videoId)/\(itag).\(ext)"
    }

    private func fetchRemoteBytes(
        videoId: String,
        sourceURL: URL,
        itag: Int,
        mimeType: String,
        generation: UInt? = nil,
        destinationRoot: URL? = nil,
        recordsPhoneOnlineSave: Bool = false
    ) async throws {
        let relativePath = destinationRelativePath(videoId: videoId, itag: itag, mimeType: mimeType)
        let destination = (destinationRoot ?? rootDirectory).appendingPathComponent(relativePath)
        let partial = destination.appendingPathExtension("partial")
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var request = URLRequest(url: sourceURL)
        request.httpMethod = "GET"
        for (key, value) in CatalogConstants.streamPlaybackHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var startByte: Int64 = 0
        if fileManager.fileExists(atPath: partial.path) {
            let attrs = try fileManager.attributesOfItem(atPath: partial.path)
            startByte = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if startByte > 0 {
                request.setValue("bytes=\(startByte)-", forHTTPHeaderField: "Range")
            }
        }

        await waitForSaveHoldToEnd()
        try Task.checkCancellation()

        let downloader = PlaybackFileDownloader(startByte: startByte) { fraction in
            #if targetEnvironment(macCatalyst)
            let id = videoId
            let gen = generation
            Task { @MainActor in
                MacSavedMediaIndex.shared.setFraction(videoId: id, fraction, generation: gen)
            }
            #else
            _ = fraction
            _ = generation
            #endif
        }
        let downloaderID = UUID()
        activeDownloaders[downloaderID] = downloader
        if resolveSaveHoldCount > 0 {
            downloader.setPaused(true)
        }
        defer { activeDownloaders.removeValue(forKey: downloaderID) }
        let result = try await withTaskCancellationHandler {
            try await downloader.download(request)
        } onCancel: {
            downloader.cancel()
        }
        try Task.checkCancellation()

        let status = result.statusCode
        guard (200...299).contains(status) || status == 206 else {
            try? fileManager.removeItem(at: result.fileURL)
            throw URLError(.badServerResponse)
        }

        if startByte > 0, status == 206 {
            if !fileManager.fileExists(atPath: partial.path) {
                fileManager.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            try handle.seekToEnd()
            let incoming = try FileHandle(forReadingFrom: result.fileURL)
            defer { try? incoming.close() }
            while let chunk = try incoming.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
            }
            try? fileManager.removeItem(at: result.fileURL)
        } else {
            try? fileManager.removeItem(at: partial)
            try moveReplacingItem(at: result.fileURL, to: destination)
            registerStoredFile(
                videoId: videoId,
                itag: itag,
                relativePath: relativePath,
                fileURL: destination,
                recordsPhoneOnlineSave: recordsPhoneOnlineSave
            )
            return
        }

        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try moveReplacingItem(at: partial, to: destination)
        registerStoredFile(
            videoId: videoId,
            itag: itag,
            relativePath: relativePath,
            fileURL: destination,
            recordsPhoneOnlineSave: recordsPhoneOnlineSave
        )
    }

    private func moveReplacingItem(at source: URL, to destination: URL) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.moveItem(at: source, to: destination)
        } catch {
            try fileManager.copyItem(at: source, to: destination)
            try? fileManager.removeItem(at: source)
        }
    }

    /// Let a new save store covers again after those songs were deleted.
    func allowCovers(videoIds: [String]) {
        for videoId in videoIds where !videoId.isEmpty {
            coverBlocked.remove(videoId)
        }
    }

    /// Download remote artwork into `{videoId}/cover.jpg`.
    func ensureCover(videoId: String, thumbnailURL: URL?) async -> URL? {
        guard !coverBlocked.contains(videoId) else { return nil }
        await persistCoverIfNeeded(videoId: videoId, thumbnailURL: thumbnailURL)
        guard !coverBlocked.contains(videoId) else {
            let dest = PlaybackSavedCover.fileURL(videoId: videoId)
            if fileManager.fileExists(atPath: dest.path) {
                try? fileManager.removeItem(at: dest)
            }
            return nil
        }
        let url = PlaybackSavedCover.fileURL(videoId: videoId)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        PlaybackSavedCover.invalidateCoverLookup(videoId: videoId)
        return url
    }

    /// Drop the local cover and ignore a download that is already in flight.
    private func discardLocalCover(videoId: String) {
        coverBlocked.insert(videoId)
        coverGeneration[videoId, default: 0] &+= 1
        let dest = PlaybackSavedCover.fileURL(videoId: videoId)
        if fileManager.fileExists(atPath: dest.path) {
            try? fileManager.removeItem(at: dest)
        }
        PlaybackSavedCover.invalidateCoverLookup(videoId: videoId)
        Task { await invalidateCoverImageSave(at: dest) }
    }

    private func coverStamp(videoId: String) -> (epoch: UInt, generation: UInt) {
        (coverEpoch, coverGeneration[videoId] ?? 0)
    }

    private func coverStillCurrent(videoId: String, stamp: (epoch: UInt, generation: UInt)) -> Bool {
        coverEpoch == stamp.epoch && (coverGeneration[videoId] ?? 0) == stamp.generation
    }

    private func persistCoverIfNeeded(videoId: String, thumbnailURL: URL?) async {
        guard !coverBlocked.contains(videoId) else { return }
        let stamp = coverStamp(videoId: videoId)
        let dest = PlaybackSavedCover.fileURL(videoId: videoId)
        if fileManager.fileExists(atPath: dest.path) { return }

        var candidates: [URL] = []
        if let thumbnailURL {
            let clean = Self.strippingFragment(thumbnailURL)
            if clean.isFileURL {
                if await copyLocalCover(from: clean, to: dest, videoId: videoId, stamp: stamp) { return }
            } else {
                candidates.append(clean)
            }
        }
        if let poster = Self.youtubePosterURL(videoId: videoId),
           !candidates.contains(where: { $0.absoluteString == poster.absoluteString }) {
            candidates.append(poster)
        }
        for url in candidates {
            if await downloadCover(from: url, to: dest, videoId: videoId, stamp: stamp) { return }
        }
    }

    private func copyLocalCover(
        from source: URL,
        to dest: URL,
        videoId: String,
        stamp: (epoch: UInt, generation: UInt)
    ) async -> Bool {
        let sourcePath = source.path
        guard fileManager.fileExists(atPath: sourcePath), sourcePath != dest.path else { return false }
        guard !coverBlocked.contains(videoId), coverStillCurrent(videoId: videoId, stamp: stamp) else { return false }
        do {
            try fileManager.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            try fileManager.copyItem(at: URL(fileURLWithPath: sourcePath), to: dest)
            guard !coverBlocked.contains(videoId), coverStillCurrent(videoId: videoId, stamp: stamp) else {
                try? fileManager.removeItem(at: dest)
                return false
            }
            await invalidateCoverImageSave(at: dest)
            PlayProbe.log("play.cover_saved", videoId: videoId, "local")
            return true
        } catch {
            return false
        }
    }

    private func downloadCover(
        from url: URL,
        to dest: URL,
        videoId: String,
        stamp: (epoch: UInt, generation: UInt)
    ) async -> Bool {
        do {
            // ImageStore returns disk or URL-save bytes and only downloads when neither has the cover.
            guard let data = await ImageStore.shared.data(for: url), !data.isEmpty else { return false }
            try Task.checkCancellation()
            guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9), !jpeg.isEmpty else {
                return false
            }
            guard !coverBlocked.contains(videoId), coverStillCurrent(videoId: videoId, stamp: stamp) else { return false }

            try fileManager.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try jpeg.write(to: dest, options: .atomic)
            guard !coverBlocked.contains(videoId), coverStillCurrent(videoId: videoId, stamp: stamp) else {
                try? fileManager.removeItem(at: dest)
                return false
            }
            await invalidateCoverImageSave(at: dest)
            PlayProbe.log("play.cover_saved", videoId: videoId)
            return true
        } catch is CancellationError {
            return false
        } catch {
            PlayProbe.log("play.cover_fail", videoId: videoId, error.localizedDescription)
            return false
        }
    }

    private static func strippingFragment(_ url: URL) -> URL {
        guard url.fragment != nil else { return url }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.url ?? url
    }

    /// Public poster used when the playback item has no usable artwork URL.
    private static func youtubePosterURL(videoId: String) -> URL? {
        guard !videoId.isEmpty, !LocalTrackID.isLocal(videoId) else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    private func invalidateCoverImageSave(at dest: URL) async {
        await MainActor.run {
            ImageStore.shared.invalidate(url: dest)
            if let busted = PlaybackSavedCover.resolveURL(
                videoId: dest.deletingLastPathComponent().lastPathComponent
            ) {
                ImageStore.shared.invalidate(url: busted)
            }
        }
    }

    private func registerStoredFile(
        videoId: String,
        itag: Int,
        relativePath: String,
        fileURL: URL,
        recordsPhoneOnlineSave: Bool
    ) {
        let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let now = Date()
        let entry = PlaybackStoreEntry(
            videoId: videoId,
            storeKey: PlaybackStorePolicy.storeKey(videoId: videoId, itag: itag),
            itag: itag,
            relativePath: relativePath,
            fileSize: size,
            storedAt: now,
            lastPlayedAt: now
        )
        #if !targetEnvironment(macCatalyst)
        if recordsPhoneOnlineSave {
            phoneOnlineIndex[videoId] = entry
            persistPhoneOnlineIndex()
            return
        }
        #endif
        #if targetEnvironment(macCatalyst)
        index[videoId] = entry
        persistIndex()
        #else
        _ = recordsPhoneOnlineSave
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private var phoneOnlineRoot: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let root = base.appendingPathComponent("PlaybackOnlineSave", isDirectory: true)
        let legacy = base.appendingPathComponent("PlaybackOnlineCache", isDirectory: true)
        SaveFolderMigration.migrateDirectory(from: legacy, to: root)
        return root
    }

    private var phoneOnlineIndexURL: URL {
        phoneOnlineRoot.appendingPathComponent("index.json")
    }

    private func loadPhoneOnlineIndexIfNeeded() {
        guard !phoneOnlineLoaded else { return }
        phoneOnlineLoaded = true
        try? fileManager.createDirectory(at: phoneOnlineRoot, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: phoneOnlineIndexURL),
           let decoded = try? JSONDecoder().decode([PlaybackStoreEntry].self, from: data) {
            phoneOnlineIndex = Dictionary(uniqueKeysWithValues: decoded.map { ($0.videoId, $0) })
        }
        var changed = false
        for (videoId, entry) in phoneOnlineIndex {
            let url = phoneOnlineRoot.appendingPathComponent(entry.relativePath)
            if !fileManager.fileExists(atPath: url.path) {
                phoneOnlineIndex.removeValue(forKey: videoId)
                changed = true
            }
        }
        if changed { persistPhoneOnlineIndex() }
        publishPhoneOnlineSaveIdsToUI()
    }

    private func persistPhoneOnlineIndex() {
        let entries = phoneOnlineIndex.values.sorted { $0.videoId < $1.videoId }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: phoneOnlineIndexURL, options: .atomic)
    }

    private func removePhoneOnlineSave(videoId: String) {
        loadPhoneOnlineIndexIfNeeded()
        if let entry = phoneOnlineIndex.removeValue(forKey: videoId) {
            let fileURL = phoneOnlineRoot.appendingPathComponent(entry.relativePath)
            try? fileManager.removeItem(at: fileURL)
            try? fileManager.removeItem(at: fileURL.appendingPathExtension("partial"))
        }
        let videoDir = phoneOnlineRoot.appendingPathComponent(videoId, isDirectory: true)
        if fileManager.fileExists(atPath: videoDir.path) {
            try? fileManager.removeItem(at: videoDir)
        }
        persistPhoneOnlineIndex()
        publishPhoneOnlineSaveIdsToUI()
    }

    private func evictPhoneOnlineSaveIfNeeded(keeping videoId: String) {
        let budget = ImportSavePolicy.budgetBytes
        var total = phoneOnlineIndex.values.reduce(Int64(0)) { $0 + $1.fileSize }
        guard total > budget else { return }
        let victims = phoneOnlineIndex.values
            .filter { $0.videoId != videoId && !phoneOnlinePlaylistProtected.contains($0.videoId) }
            .sorted { $0.lastPlayedAt < $1.lastPlayedAt }
        for entry in victims {
            guard total > budget else { break }
            total -= entry.fileSize
            removePhoneOnlineSave(videoId: entry.videoId)
        }
    }
    #endif
}
