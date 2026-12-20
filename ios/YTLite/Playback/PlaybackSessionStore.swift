import Foundation
import UIKit

/// Persisted playback queue — mirrors Android `PlaybackSessionSnapshot`.
struct PlaybackSessionSnapshot: Codable, Equatable, Sendable {
    var items: [PersistedQueueItem]
    var currentIndex: Int
    var sourcePlaylistId: String?
    var positionSeconds: Double
    var durationSeconds: Double
    var channelId: String?
    var channelAvatarURL: String?
    var repeatMode: QueueRepeatMode
    var shuffleEnabled: Bool
    var originalOrder: [PersistedQueueItem]?

    enum CodingKeys: String, CodingKey {
        case items, currentIndex, sourcePlaylistId, positionSeconds, durationSeconds
        case channelId, channelAvatarURL, repeatMode, shuffleEnabled, originalOrder
    }

    init(
        items: [PersistedQueueItem],
        currentIndex: Int,
        sourcePlaylistId: String? = nil,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        channelId: String? = nil,
        channelAvatarURL: String? = nil,
        repeatMode: QueueRepeatMode = .all,
        shuffleEnabled: Bool = true,
        originalOrder: [PersistedQueueItem]? = nil
    ) {
        self.items = items
        self.currentIndex = currentIndex
        self.sourcePlaylistId = sourcePlaylistId
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.channelId = channelId
        self.channelAvatarURL = channelAvatarURL
        self.repeatMode = repeatMode
        self.shuffleEnabled = shuffleEnabled
        self.originalOrder = originalOrder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decode([PersistedQueueItem].self, forKey: .items)
        currentIndex = try c.decode(Int.self, forKey: .currentIndex)
        sourcePlaylistId = try c.decodeIfPresent(String.self, forKey: .sourcePlaylistId)
        positionSeconds = try c.decodeIfPresent(Double.self, forKey: .positionSeconds) ?? 0
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        channelId = try c.decodeIfPresent(String.self, forKey: .channelId)
        channelAvatarURL = try c.decodeIfPresent(String.self, forKey: .channelAvatarURL)
        if let raw = try c.decodeIfPresent(String.self, forKey: .repeatMode),
           let mode = QueueRepeatMode(rawValue: raw)
        {
            repeatMode = mode
        } else if let mode = try c.decodeIfPresent(QueueRepeatMode.self, forKey: .repeatMode) {
            repeatMode = mode
        } else {
            repeatMode = .all
        }
        shuffleEnabled = try c.decodeIfPresent(Bool.self, forKey: .shuffleEnabled) ?? true
        originalOrder = try c.decodeIfPresent([PersistedQueueItem].self, forKey: .originalOrder)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encode(currentIndex, forKey: .currentIndex)
        try c.encodeIfPresent(sourcePlaylistId, forKey: .sourcePlaylistId)
        try c.encode(positionSeconds, forKey: .positionSeconds)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encodeIfPresent(channelId, forKey: .channelId)
        try c.encodeIfPresent(channelAvatarURL, forKey: .channelAvatarURL)
        try c.encode(repeatMode.rawValue, forKey: .repeatMode)
        try c.encode(shuffleEnabled, forKey: .shuffleEnabled)
        try c.encodeIfPresent(originalOrder, forKey: .originalOrder)
    }
}

struct PersistedQueueItem: Codable, Equatable, Sendable {
    var videoId: String
    var title: String
    var channelName: String
    var thumbnailURL: String?
    var durationText: String?

    static func from(_ item: VideoItem) -> PersistedQueueItem {
        PersistedQueueItem(
            videoId: item.videoId,
            title: item.title,
            channelName: item.channelName,
            thumbnailURL: item.thumbnailURL?.absoluteString,
            durationText: item.durationText
        )
    }

    func toVideoItem() -> VideoItem {
        VideoItem(
            videoId: videoId,
            title: title,
            channelName: channelName,
            thumbnailURL: PlaybackCachedCover.resolvedThumbnail(
                videoId: videoId,
                remote: thumbnailURL.flatMap(URL.init(string:))
            ),
            durationText: durationText
        )
    }
}

enum PlaybackSessionStore {
    private static let key = "playback_session_v1"
    private static let positionKey = "playback_session_position_v1"
    private static let lock = NSLock()
    private static let ioQueue = DispatchQueue(label: "ytlite.playback.session", qos: .utility)
    private static var memory: PlaybackSessionSnapshot?
    private static var writeGeneration: UInt = 0

    private struct Position: Codable {
        var positionSeconds: Double
        var durationSeconds: Double
        var currentIndex: Int
    }

    static func load() -> PlaybackSessionSnapshot? {
        lock.lock()
        let cached = memory
        lock.unlock()
        guard var snapshot = cached ?? readSnapshotFromDisk() else { return nil }
        applyPosition(to: &snapshot)
        return snapshot
    }

    /// Keeps the latest queue in memory and writes the file off the main thread.
    static func save(_ snapshot: PlaybackSessionSnapshot) {
        lock.lock()
        memory = snapshot
        writeGeneration &+= 1
        let generation = writeGeneration
        lock.unlock()
        let app = UIApplication.shared
        var token: UIBackgroundTaskIdentifier = .invalid
        token = app.beginBackgroundTask(withName: "playback-session") {
            if token != .invalid {
                app.endBackgroundTask(token)
            }
        }
        ioQueue.async {
            defer {
                DispatchQueue.main.async {
                    if token != .invalid {
                        app.endBackgroundTask(token)
                    }
                }
            }
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            lock.lock()
            let stillCurrent = writeGeneration == generation
            lock.unlock()
            guard stillCurrent else { return }
            let url = fileURL
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                return
            }
            lock.lock()
            let stillCurrentAfterWrite = writeGeneration == generation
            lock.unlock()
            guard stillCurrentAfterWrite else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static func savePosition(positionSeconds: Double, durationSeconds: Double, currentIndex: Int) {
        let position = Position(
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            currentIndex: currentIndex
        )
        guard let data = try? JSONEncoder().encode(position) else { return }
        UserDefaults.standard.set(data, forKey: positionKey)
    }

    static func clear() {
        lock.lock()
        memory = nil
        writeGeneration &+= 1
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: positionKey)
        let url = fileURL
        ioQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("PlaybackSession", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private static func readSnapshotFromDisk() -> PlaybackSessionSnapshot? {
        if let data = try? Data(contentsOf: fileURL),
           let snapshot = try? JSONDecoder().decode(PlaybackSessionSnapshot.self, from: data) {
            return snapshot
        }
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PlaybackSessionSnapshot.self, from: data)
    }

    private static func applyPosition(to snapshot: inout PlaybackSessionSnapshot) {
        guard let data = UserDefaults.standard.data(forKey: positionKey),
              let position = try? JSONDecoder().decode(Position.self, from: data)
        else { return }
        snapshot.positionSeconds = position.positionSeconds
        snapshot.durationSeconds = position.durationSeconds
        snapshot.currentIndex = position.currentIndex
    }
}
