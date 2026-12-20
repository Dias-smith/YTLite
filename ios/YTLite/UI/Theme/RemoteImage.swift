import Foundation
import UIKit
import SwiftUI
import ImageIO

/// Memory + disk image loader for remote thumbnails.
final class ImageStore: @unchecked Sendable {
    static let shared = ImageStore()

    private let memory = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let folder: URL
    private let ioQueue = DispatchQueue(label: "com.ytlite.image-store", qos: .utility)
    private let stateLock = NSLock()
    /// Waiters for an in-flight load of the same store key.
    private var inFlight: [String: [CheckedContinuation<UIImage?, Never>]] = [:]
    private var leaders: Set<String> = []
    /// One download per URL. Different pixel sizes decode from the same bytes.
    private var rawInFlight: [String: [CheckedContinuation<Data?, Never>]] = [:]
    private var rawLeaders: Set<String> = []

    private init() {
        // Library / feeds keep many thumbnails on screen during fling.
        memory.countLimit = 400
        memory.totalCostLimit = 72 * 1024 * 1024
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("remote_images", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 50
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = URLCache(
            memoryCapacity: 20 * 1024 * 1024,
            diskCapacity: 100 * 1024 * 1024,
            diskPath: "ytlite_url"
        )
        session = URLSession(configuration: config)
    }

    func image(for url: URL, maxPixelSize: Int? = nil) async -> UIImage? {
        let key = storeKey(url: url, maxPixelSize: maxPixelSize)
        if let mem = memory.object(forKey: key as NSString) {
            return mem
        }

        if let joined = await joinOrLead(key: key) {
            return joined
        }

        var loaded: UIImage?
        defer { finishInFlight(key: key, image: loaded) }
        loaded = await loadImage(url: url, maxPixelSize: maxPixelSize)
        if let loaded {
            memory.setObject(loaded, forKey: key as NSString, cost: loaded.approximateCost)
        }
        return loaded
    }

    /// Returns `nil` when this caller should perform the load (leader).
    /// Returns `Optional.some(image)` when this caller waited for another load.
    private func joinOrLead(key: String) async -> UIImage?? {
        let shouldLead: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if leaders.contains(key) {
                return false
            }
            leaders.insert(key)
            inFlight[key] = []
            return true
        }()

        if shouldLead {
            // Distinct from "waiter got a nil image": outer nil means lead.
            return nil
        }

        let image: UIImage? = await withCheckedContinuation { cont in
            stateLock.lock()
            if !leaders.contains(key) {
                // Leader already finished between our check and now — shouldn't happen often.
                stateLock.unlock()
                cont.resume(returning: memory.object(forKey: key as NSString))
                return
            }
            inFlight[key, default: []].append(cont)
            stateLock.unlock()
        }
        return .some(image)
    }

    private func finishInFlight(key: String, image: UIImage?) {
        stateLock.lock()
        let waiters = inFlight.removeValue(forKey: key) ?? []
        leaders.remove(key)
        stateLock.unlock()
        for waiter in waiters {
            waiter.resume(returning: image)
        }
    }

    /// Bytes for a cover. Local disk and URL cache win; the network is used only when neither has the image.
    func data(for url: URL) async -> Data? {
        if url.isFileURL {
            return await readFile(url: url)
        }
        return await imageData(for: url)
    }

    private func loadImage(url: URL, maxPixelSize: Int?) async -> UIImage? {
        if url.isFileURL {
            if let image = await decodeFile(url: url, maxPixelSize: maxPixelSize) {
                return image
            }
            // A restored session can still point at an old container path. The cover file itself is keyed by video id.
            guard let current = Self.currentCachedCoverURL(forStale: url) else { return nil }
            return await decodeFile(url: current, maxPixelSize: maxPixelSize)
        }
        guard let data = await imageData(for: url) else { return nil }
        return Self.decodeImage(data: data, maxPixelSize: maxPixelSize)
    }

    /// A previous install path still names the song. Covers live under the track id.
    private static func currentCachedCoverURL(forStale url: URL) -> URL? {
        let parts = url.path.split(separator: "/")
        if let covers = parts.firstIndex(of: "PlaybackCovers"),
           parts.index(after: covers) < parts.endIndex
        {
            let videoId = String(parts[parts.index(after: covers)])
            if !videoId.isEmpty, let current = PlaybackCachedCover.resolveURL(videoId: videoId) {
                return current
            }
        }
        if let media = parts.firstIndex(of: "ImportMedia"),
           parts.index(after: media) < parts.endIndex
        {
            let trackId = String(parts[parts.index(after: media)])
            if !trackId.isEmpty {
                return ImportCoverStorage.existingURL(trackId: trackId)
            }
        }
        return nil
    }

    /// Disk, then URL cache, then one shared download. A cached cover never goes to the network.
    private func imageData(for url: URL) async -> Data? {
        if let local = await localData(for: url) {
            return local
        }
        let key = url.absoluteString
        if let joined = await joinOrLeadRaw(key: key) {
            if let joined { return joined }
            return await localData(for: url)
        }
        var loaded: Data?
        defer { finishRaw(key: key, data: loaded) }
        // Another caller may have filled the cache while this one waited to lead.
        if let local = await localData(for: url) {
            loaded = local
            return local
        }
        loaded = await downloadWithRetry(url: url)
        if let loaded {
            saveToDisk(data: loaded, url: url)
        }
        return loaded
    }

    private func localData(for url: URL) async -> Data? {
        if let disk = await readDisk(url: url) {
            return disk
        }
        guard let cached = urlCacheData(for: url) else { return nil }
        saveToDisk(data: cached, url: url)
        return cached
    }

    /// Cached responses are used as-is. An expired entry still counts, so the cover is not revalidated.
    private func urlCacheData(for url: URL) -> Data? {
        let request = imageRequest(url: url)
        let caches = [session.configuration.urlCache, URLCache.shared]
        for cache in caches {
            guard let cached = cache?.cachedResponse(for: request), !cached.data.isEmpty else { continue }
            return cached.data
        }
        return nil
    }

    private func imageRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataDontLoad
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if let host = url.host,
           host.contains("ggpht.com") || host.contains("googleusercontent.com") || host.contains("ytimg.com")
        {
            request.setValue(SaltedLiteral.refererSlash, forHTTPHeaderField: "Referer")
        }
        return request
    }

    private func joinOrLeadRaw(key: String) async -> Data?? {
        let shouldLead: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if rawLeaders.contains(key) { return false }
            rawLeaders.insert(key)
            rawInFlight[key] = []
            return true
        }()
        if shouldLead { return nil }
        let data: Data? = await withCheckedContinuation { cont in
            stateLock.lock()
            if !rawLeaders.contains(key) {
                stateLock.unlock()
                cont.resume(returning: nil)
                return
            }
            rawInFlight[key, default: []].append(cont)
            stateLock.unlock()
        }
        if let data { return .some(data) }
        // The leader failed. Read disk in case another size finished first, otherwise miss.
        return .some(nil)
    }

    private func finishRaw(key: String, data: Data?) {
        stateLock.lock()
        let waiters = rawInFlight.removeValue(forKey: key) ?? []
        rawLeaders.remove(key)
        stateLock.unlock()
        for waiter in waiters {
            waiter.resume(returning: data)
        }
    }

    private func downloadWithRetry(url: URL) async -> Data? {
        for attempt in 0..<3 {
            if attempt > 0 {
                let pause: UInt64 = attempt == 1 ? 400_000_000 : 1_200_000_000
                try? await Task.sleep(nanoseconds: pause)
            }
            switch await downloadOnce(url: url) {
            case .data(let data):
                return data
            case .retry:
                continue
            case .fail:
                return nil
            }
        }
        return nil
    }

    private enum DownloadResult {
        case data(Data)
        case retry
        case fail
    }

    private func downloadOnce(url: URL) async -> DownloadResult {
        do {
            var request = imageRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .retry }
            if (200..<300).contains(http.statusCode), !data.isEmpty {
                return .data(data)
            }
            if [408, 425, 429, 500, 502, 503, 504].contains(http.statusCode) {
                return .retry
            }
            return .fail
        } catch let error as URLError {
            switch error.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed, .resourceUnavailable,
                 .secureConnectionFailed:
                return .retry
            default:
                return .fail
            }
        } catch {
            return .retry
        }
    }

    private func readDisk(url: URL) async -> Data? {
        let file = diskFile(for: url)
        let fallback = diskFile(for: Self.urlWithoutFragment(url))
        return await withCheckedContinuation { cont in
            ioQueue.async {
                if let data = try? Data(contentsOf: file), !data.isEmpty {
                    cont.resume(returning: data)
                    return
                }
                if fallback != file, let data = try? Data(contentsOf: fallback), !data.isEmpty {
                    cont.resume(returning: data)
                    return
                }
                cont.resume(returning: nil)
            }
        }
    }

    private func readFile(url: URL) async -> Data? {
        let fileURL = URL(fileURLWithPath: url.path)
        return await withCheckedContinuation { cont in
            ioQueue.async {
                cont.resume(returning: try? Data(contentsOf: fileURL))
            }
        }
    }

    private static func urlWithoutFragment(_ url: URL) -> URL {
        guard let stripped = url.absoluteString.split(separator: "#").first.map(String.init),
              stripped != url.absoluteString,
              let base = URL(string: stripped)
        else {
            return url
        }
        return base
    }

    private func decodeFile(url: URL, maxPixelSize: Int?) async -> UIImage? {
        // Strip cache-busting fragments (`#v=…`) so FileManager reads the real path.
        let fileURL = URL(fileURLWithPath: url.path)
        return await withCheckedContinuation { cont in
            ioQueue.async {
                guard let data = try? Data(contentsOf: fileURL) else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: Self.decodeImage(data: data, maxPixelSize: maxPixelSize))
            }
        }
    }

    private func saveToDisk(data: Data, url: URL) {
        let file = diskFile(for: url)
        ioQueue.async {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func diskFile(for url: URL) -> URL {
        let name = url.absoluteString.data(using: .utf8)?
            .base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            ?? UUID().uuidString
        return folder.appendingPathComponent(name)
    }

    func storeKey(url: URL, maxPixelSize: Int?) -> String {
        if let maxPixelSize, maxPixelSize > 0 {
            return "\(url.absoluteString)#\(maxPixelSize)"
        }
        return url.absoluteString
    }

    /// Drop memory entries for a local/remote URL (and common pixel-budget variants).
    /// Used after replacing on-disk track artwork that keeps the same file path.
    func invalidate(url: URL) {
        let variants: [Int?] = [nil, 96, 128, 192, 256, 420, 512, 640, 880, 1260]
        for px in variants {
            memory.removeObject(forKey: storeKey(url: url, maxPixelSize: px) as NSString)
        }
        // Also clear keys that only differ by cache-busting fragment.
        if let stripped = url.absoluteString.split(separator: "#").first.map(String.init),
           stripped != url.absoluteString,
           let base = URL(string: stripped)
        {
            for px in variants {
                memory.removeObject(forKey: storeKey(url: base, maxPixelSize: px) as NSString)
            }
        }
    }

    static func decodeImage(data: Data, maxPixelSize: Int?) -> UIImage? {
        guard let maxPixelSize, maxPixelSize > 0 else {
            return UIImage(data: data)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }
}

private extension UIImage {
    var approximateCost: Int {
        Int(size.width * size.height * scale * scale * 4)
    }
}

/// SwiftUI image that reuses `ImageStore` (memory + disk).
struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    /// Longest edge in points; converted to pixels via display scale for decode.
    var maxPointSize: CGFloat? = nil

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                YTLiteColor.surfaceVariant
            }
        }
        .task(id: taskId) {
            await load()
        }
    }

    private var taskId: String {
        "\(url?.absoluteString ?? "")|\(maxPointSize.map { Int($0) } ?? 0)|\(Int(displayScale * 100))"
    }

    private var maxPixelSize: Int? {
        guard let maxPointSize else { return nil }
        return max(1, Int(maxPointSize * displayScale))
    }

    private func load() async {
        guard let url else {
            image = nil
            return
        }
        if let mem = ImageStore.shared.memoryHit(url, maxPixelSize: maxPixelSize) {
            image = mem
            return
        }
        // A miss on a weak network is retried while this view still wants the same URL.
        for attempt in 0..<4 {
            let loaded = await ImageStore.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            if let loaded {
                image = loaded
                loadFailed = false
                return
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: UInt64(700_000_000 * (attempt + 1)))
            }
        }
        loadFailed = true
    }
}

extension ImageStore {
    /// Synchronous memory peek used by `RemoteImage` to avoid flicker.
    func memoryHit(_ url: URL, maxPixelSize: Int? = nil) -> UIImage? {
        memory.object(forKey: storeKey(url: url, maxPixelSize: maxPixelSize) as NSString)
    }

    /// Memory-only lookup. List cells and Now Playing often decoded this URL
    /// under a different pixel budget, so the vinyl label can paint immediately.
    func memoryImage(for url: URL, maxPixelSize: Int?) -> UIImage? {
        if let hit = memoryHit(url, maxPixelSize: maxPixelSize) {
            return hit
        }
        let candidates: [Int?] = [
            maxPixelSize,
            1260, 880, 640, 512, 420, 256, 192, 128,
            nil,
        ]
        var seen = Set<String>()
        for px in candidates {
            let key = storeKey(url: url, maxPixelSize: px)
            guard seen.insert(key).inserted else { continue }
            if let hit = memory.object(forKey: key as NSString) {
                return hit
            }
        }
        return nil
    }

    /// Best-effort sync decode for Now Playing / widget covers (memory, then disk).
    /// Avoids a blank widget frame while the async loader catches up after a skip.
    func syncImage(for url: URL, maxPixelSize: Int? = nil) -> UIImage? {
        if let hit = memoryHit(url, maxPixelSize: maxPixelSize) {
            return hit
        }
        // Feed / list cells often cache under a different pixel budget.
        let candidates: [Int?] = [
            maxPixelSize,
            nil,
            256, 420, 512, 640, 880, 1260,
        ]
        var seen = Set<String>()
        for px in candidates {
            let key = storeKey(url: url, maxPixelSize: px)
            guard seen.insert(key).inserted else { continue }
            if let hit = memory.object(forKey: key as NSString) {
                return hit
            }
        }
        let data: Data?
        if url.isFileURL {
            let path = URL(fileURLWithPath: url.path)
            data = (try? Data(contentsOf: path)).flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.currentCachedCoverURL(forStale: url).flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0.path)) }
        } else {
            let file = diskFile(for: url)
            data = (try? Data(contentsOf: file)).flatMap { $0.isEmpty ? nil : $0 }
                ?? urlCacheData(for: url)
        }
        guard let data,
              let image = Self.decodeImage(data: data, maxPixelSize: maxPixelSize)
        else {
            return nil
        }
        memory.setObject(
            image,
            forKey: storeKey(url: url, maxPixelSize: maxPixelSize) as NSString,
            cost: image.approximateCost
        )
        return image
    }
}
