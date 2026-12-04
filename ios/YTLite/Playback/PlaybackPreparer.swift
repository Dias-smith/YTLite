import Foundation

/// In-memory next-track stream prepare.
/// googlevideo URLs go stale if they are resolved early and never downloaded.
/// Without auto-cache, a URL fetched at the start of the current song is often
/// dead by the time that song ends — so playback only accepts a recently resolved URL.
@MainActor
final class PlaybackPreparer {
    static let shared = PlaybackPreparer()

    /// Do not start playback from a resolve older than this.
    static let playbackMaxAge: TimeInterval = 3 * 60
    /// Re-resolve the upcoming track before `playbackMaxAge` elapses.
    private static let refreshAge: TimeInterval = 150
    /// In the final minute, replace a resolve older than this so handoff does not open a nearly expired URL.
    static let handoffMaxAge: TimeInterval = 150
    /// In the last 30 seconds, refresh a URL older than this once, then keep it and its buffer.
    /// Longer than that window so a fresh resolve is not thrown away before the song ends.
    static let imminentPlaybackMaxAge: TimeInterval = 60
    /// Give up on an in-flight prepare when playback actually needs a URL.
    private static let consumeWait: TimeInterval = 2
    /// A background resolve still running after this is replaced.
    private static let stuckResolveAge: TimeInterval = 8
    /// Refuse URLs that expire within this margin.
    static let expireSafetyMargin: TimeInterval = 90

    private enum Entry {
        case loading(UUID, Task<VideoPlayback?, Never>, startedAt: Date, fallback: Stored?)
        case ready(Stored)
    }

    private struct Stored {
        let playback: VideoPlayback
        let resolvedAt: Date
        let expireAt: Date?
    }

    private var entries: [String: Entry] = [:]

    private init() {}

    /// Start (or reuse) resolve for `videoId`. No-op when a fresh ready entry exists.
    func prepare(videoId: String, preferLiveHLS: Bool = false) {
        guard !videoId.isEmpty else { return }
        if case .ready(let stored) = entries[videoId], isFresh(stored) {
            return
        }
        if case .loading = entries[videoId] {
            return
        }
        startResolve(videoId: videoId, fallback: nil, preferLiveHLS: preferLiveHLS)
    }

    /// Begin a resolve. `fallback` stays readable until this attempt succeeds.
    private func startResolve(videoId: String, fallback: Stored?, preferLiveHLS: Bool) {
        if case .loading(_, let existing, _, _) = entries[videoId] {
            existing.cancel()
        }
        PlayProbe.log(
            "prepare.start",
            videoId: videoId,
            "\(preferLiveHLS ? "liveHLS" : "vod") fallback=\(fallback == nil ? 0 : 1) \(PlayProbe.concurrencySnapshot())"
        )
        let requestId = UUID()
        let startedAt = Date()
        let task = Task { () -> VideoPlayback? in
            do {
                let playback = try await Self.resolveWithRetry(
                    videoId: videoId,
                    preferLiveHLS: preferLiveHLS
                )
                guard !Task.isCancelled else { return nil }
                let expireAt = Self.expireDate(from: playback)
                let stored = Stored(
                    playback: playback,
                    resolvedAt: Date(),
                    expireAt: expireAt
                )
                await MainActor.run {
                    guard case .loading(let id, _, _, let kept) = self.entries[videoId], id == requestId else { return }
                    self.entries[videoId] = .ready(stored)
                    // Drop the buffer that still points at the previous URL.
                    if kept != nil {
                        NextTrackPrimer.shared.invalidate(videoId: videoId)
                    }
                }
                PlayProbe.log(
                    "prepare.ready",
                    videoId: videoId,
                    expireAt.map { "expire=\(Int($0.timeIntervalSince1970))" } ?? "expire=none"
                )
                return playback
            } catch is CancellationError {
                return nil
            } catch {
                PlayProbe.log("prepare.fail", videoId: videoId, error.localizedDescription)
                await MainActor.run {
                    guard case .loading(let id, _, _, let kept) = self.entries[videoId], id == requestId else { return }
                    if let kept, self.isFresh(kept) {
                        self.entries[videoId] = .ready(kept)
                        PlayProbe.log("prepare.restore", videoId: videoId, "refresh failed")
                    } else {
                        self.entries.removeValue(forKey: videoId)
                    }
                }
                return nil
            }
        }
        entries[videoId] = .loading(requestId, task, startedAt: startedAt, fallback: fallback)
    }

    /// Non-destructive read of a fresh ready entry (for AVPlayerItem prime).
    func peekReady(videoId: String) -> VideoPlayback? {
        readySnapshot(videoId: videoId)?.playback
    }

    /// Wait until resolve finishes without consuming the store entry.
    func waitUntilReady(videoId: String) async -> VideoPlayback? {
        guard !videoId.isEmpty else { return nil }
        guard let entry = entries[videoId] else { return nil }
        switch entry {
        case .ready(let stored):
            return isFresh(stored) ? stored.playback : nil
        case .loading(_, let task, _, let fallback):
            if let fallback, isFresh(fallback) {
                return fallback.playback
            }
            guard let playback = await Self.awaitLoading(
                task,
                timeout: Self.consumeWait,
                videoId: videoId,
                cancelOnTimeout: false
            ) else { return nil }
            if case .ready(let stored) = entries[videoId] {
                return isFresh(stored) ? stored.playback : nil
            }
            // Entry may have been consumed while we awaited; still validate the payload.
            let stored = Stored(
                playback: playback,
                resolvedAt: Date(),
                expireAt: Self.expireDate(from: playback)
            )
            return isFresh(stored) ? playback : nil
        }
    }

    /// Take a fresh result for playback. Awaits in-flight resolve when needed.
    func consume(videoId: String) async -> VideoPlayback? {
        guard !videoId.isEmpty else { return nil }
        guard let entry = entries.removeValue(forKey: videoId) else {
            PlayProbe.log("prepare.miss", videoId: videoId)
            return nil
        }
        switch entry {
        case .ready(let stored):
            if isFresh(stored) {
                PlayProbe.log("prepare.hit", videoId: videoId)
                return stored.playback
            }
            PlayProbe.log("prepare.stale", videoId: videoId, "ready")
            return nil
        case .loading(_, let task, _, let fallback):
            if let fallback, isFresh(fallback) {
                task.cancel()
                PlayProbe.log("prepare.hit", videoId: videoId, "fallback")
                return fallback.playback
            }
            PlayProbe.log("prepare.await", videoId: videoId)
            guard let playback = await Self.awaitLoading(
                task,
                timeout: Self.consumeWait,
                videoId: videoId,
                cancelOnTimeout: true
            ) else {
                PlayProbe.log("prepare.miss", videoId: videoId, "await nil")
                return nil
            }
            let expireAt = Self.expireDate(from: playback)
            let stored = Stored(playback: playback, resolvedAt: Date(), expireAt: expireAt)
            if isFresh(stored) {
                PlayProbe.log("prepare.hit", videoId: videoId, "await")
                return playback
            }
            PlayProbe.log("prepare.stale", videoId: videoId, "await")
            return nil
        }
    }

    /// Metadata for a fresh ready entry, including when the URL was resolved.
    func readySnapshot(videoId: String) -> (playback: VideoPlayback, resolvedAt: Date, expireAt: Date?)? {
        guard !videoId.isEmpty else { return nil }
        let stored: Stored?
        switch entries[videoId] {
        case .ready(let ready):
            stored = ready
        case .loading(_, _, _, let fallback):
            stored = fallback
        case .none:
            stored = nil
        }
        guard let stored, isFresh(stored) else { return nil }
        return (stored.playback, stored.resolvedAt, stored.expireAt)
    }

    /// If a ready entry is aging out or already unusable, replace it with a new resolve.
    /// Mac keeps the resolved URL and saves the file instead of refreshing it.
    func refreshIfStale(videoId: String, preferLiveHLS: Bool = false) {
        #if targetEnvironment(macCatalyst)
        return
        #endif
        guard !videoId.isEmpty else { return }
        guard case .ready(let stored) = entries[videoId] else { return }
        let age = Date().timeIntervalSince(stored.resolvedAt)
        guard age >= Self.refreshAge || !isFresh(stored) else { return }
        PlayProbe.log(
            "prepare.refresh",
            videoId: videoId,
            "age=\(Int(age))s fresh=\(isFresh(stored))"
        )
        let fallback = isFresh(stored) ? stored : nil
        startResolve(videoId: videoId, fallback: fallback, preferLiveHLS: preferLiveHLS)
    }

    /// Last-minute handoff: replace a resolve that is too old to open.
    /// The previous URL stays available until the new one succeeds.
    func refreshForHandoff(videoId: String, preferLiveHLS: Bool = false) {
        #if targetEnvironment(macCatalyst)
        return
        #endif
        guard !videoId.isEmpty else { return }
        if replaceStuckLoad(videoId: videoId, preferLiveHLS: preferLiveHLS, log: "prepare.handoff.stuck") {
            return
        }
        if case .loading = entries[videoId] { return }
        if case .ready(let stored) = entries[videoId] {
            let age = Date().timeIntervalSince(stored.resolvedAt)
            if isFresh(stored), age < Self.handoffMaxAge { return }
            PlayProbe.log(
                "prepare.handoff",
                videoId: videoId,
                "age=\(Int(age))s"
            )
            startResolve(
                videoId: videoId,
                fallback: isFresh(stored) ? stored : nil,
                preferLiveHLS: preferLiveHLS
            )
            return
        }
        PlayProbe.log("prepare.handoff", videoId: videoId, "missing")
        startResolve(videoId: videoId, fallback: nil, preferLiveHLS: preferLiveHLS)
    }

    /// Last few seconds: fetch a new URL so the player can buffer the next opening
    /// without keeping a file on disk. Mac saves the file instead.
    func refreshForImminentPlayback(videoId: String, preferLiveHLS: Bool = false) {
        #if targetEnvironment(macCatalyst)
        return
        #endif
        guard !videoId.isEmpty else { return }
        if replaceStuckLoad(videoId: videoId, preferLiveHLS: preferLiveHLS, log: "prepare.imminent.stuck") {
            return
        }
        if case .loading = entries[videoId] { return }
        if case .ready(let stored) = entries[videoId] {
            let age = Date().timeIntervalSince(stored.resolvedAt)
            if isFresh(stored), age < Self.imminentPlaybackMaxAge { return }
            PlayProbe.log(
                "prepare.imminent",
                videoId: videoId,
                "age=\(Int(age))s"
            )
            startResolve(
                videoId: videoId,
                fallback: isFresh(stored) ? stored : nil,
                preferLiveHLS: preferLiveHLS
            )
            return
        }
        PlayProbe.log("prepare.imminent", videoId: videoId, "missing")
        startResolve(videoId: videoId, fallback: nil, preferLiveHLS: preferLiveHLS)
    }

    /// Cancel a resolve that has been running too long and start another, keeping any usable URL.
    private func replaceStuckLoad(videoId: String, preferLiveHLS: Bool, log: String) -> Bool {
        guard case .loading(_, let task, let startedAt, let fallback) = entries[videoId] else { return false }
        let age = Date().timeIntervalSince(startedAt)
        guard age >= Self.stuckResolveAge else { return false }
        PlayProbe.log(log, videoId: videoId, "age=\(Int(age))s")
        task.cancel()
        startResolve(videoId: videoId, fallback: fallback, preferLiveHLS: preferLiveHLS)
        return true
    }

    /// Near-end health check. Returns true only when resolve has completed and
    /// the stored stream URL is still usable. Missing/stale entries are restarted.
    @discardableResult
    func ensureCompletedAndValid(
        videoId: String,
        preferLiveHLS: Bool = false
    ) -> Bool {
        guard !videoId.isEmpty else { return false }
        guard let entry = entries[videoId] else {
            PlayProbe.log("prepare.near_end.missing", videoId: videoId)
            prepare(videoId: videoId, preferLiveHLS: preferLiveHLS)
            return false
        }

        switch entry {
        case .loading(_, _, _, let fallback):
            if let fallback, isFresh(fallback) {
                PlayProbe.log("prepare.near_end.valid", videoId: videoId, "fallback")
                return true
            }
            PlayProbe.log("prepare.near_end.pending", videoId: videoId)
            return false
        case .ready(let stored):
            guard isFresh(stored) else {
                PlayProbe.log("prepare.near_end.invalid", videoId: videoId)
                entries.removeValue(forKey: videoId)
                NextTrackPrimer.shared.invalidate(videoId: videoId)
                prepare(videoId: videoId, preferLiveHLS: preferLiveHLS)
                return false
            }
            PlayProbe.log("prepare.near_end.valid", videoId: videoId)
            return true
        }
    }

    func invalidate(videoId: String) {
        if case .loading(_, let task, _, _) = entries.removeValue(forKey: videoId) {
            task.cancel()
        }
        // Prime can outlive the resolve store entry after it was consumed.
        NextTrackPrimer.shared.invalidate(videoId: videoId)
    }

    /// Keep at most one entry (the track about to play); drop everything else.
    func retainOnly(videoId: String) {
        let keys = Array(entries.keys)
        for key in keys where key != videoId {
            invalidate(videoId: key)
        }
        NextTrackPrimer.shared.retainOnly(videoId: videoId)
    }

    func clear() {
        for (_, entry) in entries {
            if case .loading(_, let task, _, _) = entry {
                task.cancel()
            }
        }
        entries.removeAll()
        NextTrackPrimer.shared.clear()
    }

    // MARK: - Freshness

    static func isUsable(resolvedAt: Date, expireAt: Date?, hasPlayableURL: Bool, now: Date = Date()) -> Bool {
        guard hasPlayableURL else { return false }
        #if !targetEnvironment(macCatalyst)
        if now.timeIntervalSince(resolvedAt) > playbackMaxAge { return false }
        #endif
        if let expireAt, expireAt.timeIntervalSince(now) < expireSafetyMargin { return false }
        return true
    }

    private func isFresh(_ stored: Stored) -> Bool {
        let hasURL = stored.playback.preferredStreamURL(preferVideo: true) != nil
            || stored.playback.preferredStreamURL(preferVideo: false) != nil
        return Self.isUsable(
            resolvedAt: stored.resolvedAt,
            expireAt: stored.expireAt,
            hasPlayableURL: hasURL
        )
    }

    static func expireDate(from playback: VideoPlayback) -> Date? {
        let url = playback.preferredStreamURL(preferVideo: true)
            ?? playback.preferredStreamURL(preferVideo: false)
        return url.flatMap(expireDate(from:))
    }

    static func expireDate(from url: URL) -> Date? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        for key in ["expire", "expireat"] {
            if let raw = items.first(where: { $0.name.lowercased() == key })?.value,
               let seconds = TimeInterval(raw),
               seconds > 1_000_000_000
            {
                return Date(timeIntervalSince1970: seconds)
            }
        }
        return nil
    }

    private enum LoadRace {
        case value(VideoPlayback?)
        case timeout
    }

    /// Wait for a prepare that has no usable URL yet. Playback must not sit on a stuck bridge.
    private static func awaitLoading(
        _ task: Task<VideoPlayback?, Never>,
        timeout: TimeInterval,
        videoId: String,
        cancelOnTimeout: Bool
    ) async -> VideoPlayback? {
        let winner: LoadRace = await withTaskGroup(of: LoadRace.self) { group in
            group.addTask {
                let value = await task.value
                return .value(value)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return .timeout
            }
            let first = await group.next() ?? .timeout
            group.cancelAll()
            return first
        }
        switch winner {
        case .value(let playback):
            return playback
        case .timeout:
            if cancelOnTimeout {
                task.cancel()
            }
            PlayProbe.log("prepare.await.timeout", videoId: videoId, "sec=\(Int(timeout))")
            return nil
        }
    }

    private static func resolveWithRetry(
        videoId: String,
        preferLiveHLS: Bool
    ) async throws -> VideoPlayback {
        do {
            return try await StreamResolver.shared.resolvePlayback(
                videoId: videoId,
                preferLiveHLS: preferLiveHLS
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if case StreamResolver.StreamResolverError.timeout = error { throw error }
            let lower = error.localizedDescription.lowercased()
            if lower.contains("timed out") || lower.contains("timeout") { throw error }
            try await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { throw CancellationError() }
            return try await StreamResolver.shared.resolvePlayback(
                videoId: videoId,
                preferLiveHLS: preferLiveHLS
            )
        }
    }
}
