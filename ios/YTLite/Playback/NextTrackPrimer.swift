import AVFoundation
import Foundation

/// Preloads the next track's `AVURLAsset` / `AVPlayerItem` so auto-advance
/// can `replaceCurrentItem` without a cold googlevideo open.
@MainActor
final class NextTrackPrimer {
    static let shared = NextTrackPrimer()

    struct Prepared {
        let videoId: String
        let playback: VideoPlayback
        let url: URL
        let playerItem: AVPlayerItem
        let resolvedAt: Date
        let expireAt: Date?
    }

    private var prepared: Prepared?
    private var primingVideoId: String?
    private var primeTask: Task<Void, Never>?
    private var generation = 0
    /// Paused, muted player that pulls the next opening into memory. Not a saved file.
    private var preloadPlayer: AVPlayer?

    private init() {}

    var readyVideoId: String? { prepared?.videoId }

    /// True when the primed item is still young enough to open.
    func isUsable(videoId: String) -> Bool {
        guard let prepared, prepared.videoId == videoId else { return false }
        guard prepared.playerItem.status != .failed else { return false }
        return PlaybackPreparer.isUsable(
            resolvedAt: prepared.resolvedAt,
            expireAt: prepared.expireAt,
            hasPlayableURL: true
        )
    }

    /// True once the paused preload player is actually holding this item.
    func isBuffering(videoId: String) -> Bool {
        guard let prepared, prepared.videoId == videoId else { return false }
        guard preloadPlayer?.currentItem === prepared.playerItem else { return false }
        if prepared.playerItem.status == .readyToPlay { return true }
        let buffered = prepared.playerItem.loadedTimeRanges.reduce(0.0) { partial, value in
            partial + value.timeRangeValue.duration.seconds
        }
        return buffered >= 0.5
    }

    func bufferedURL(videoId: String) -> URL? {
        guard prepared?.videoId == videoId else { return nil }
        return prepared?.url
    }

    /// Start (or reuse) asset load for `playback`. No-op when already ready for this id+url.
    /// `preferAudio` buffers 141, then 140, then 139. `bufferAhead` attaches a muted paused player.
    func prime(
        videoId: String,
        playback: VideoPlayback,
        resolvedAt: Date,
        expireAt: Date?,
        preferAudio: Bool = false,
        bufferAhead: Bool = false
    ) {
        guard !videoId.isEmpty else { return }
        guard let url = PlaybackFormatSelector.playbackURL(in: playback, preferAudio: preferAudio)
        else {
            PlayProbe.log("prime.skip", videoId: videoId, "no url")
            return
        }

        if let prepared,
           prepared.videoId == videoId,
           prepared.url == url,
           prepared.playerItem.status != .failed,
           PlaybackPreparer.isUsable(
               resolvedAt: prepared.resolvedAt,
               expireAt: prepared.expireAt,
               hasPlayableURL: true
           )
        {
            if bufferAhead {
                startBuffering(prepared.playerItem)
            }
            return
        }
        if primingVideoId == videoId, primeTask != nil {
            return
        }

        cancelPrimeTask()
        prepared = nil
        primingVideoId = videoId
        generation += 1
        let gen = generation
        let t0 = PlayProbe.now()
        PlayProbe.log(
            "prime.start",
            videoId: videoId,
            PlayProbe.streamSummary(url: url)
        )

        primeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let asset = AVURLAsset(
                    url: url,
                    options: ["AVURLAssetHTTPHeaderFieldsKey": CatalogConstants.streamPlaybackHeaders]
                )
                let isPlayable = try await asset.load(.isPlayable)
                guard !Task.isCancelled, gen == self.generation else { return }
                guard isPlayable else {
                    PlayProbe.log(
                        "prime.fail",
                        videoId: videoId,
                        "not playable ms=\(PlayProbe.ms(since: t0)) isTimeout=0 \(PlayProbe.streamSummary(url: url))"
                    )
                    self.finishPriming(videoId: videoId)
                    return
                }
                let item = AVPlayerItem(asset: asset)
                // Opening only. This stays in the player's memory buffer, not a file.
                item.preferredForwardBufferDuration = bufferAhead ? 30 : 8
                self.prepared = Prepared(
                    videoId: videoId,
                    playback: playback,
                    url: url,
                    playerItem: item,
                    resolvedAt: resolvedAt,
                    expireAt: expireAt
                )
                if bufferAhead {
                    self.startBuffering(item)
                }
                self.finishPriming(videoId: videoId)
                PlayProbe.log(
                    "prime.ready",
                    videoId: videoId,
                    "ms=\(PlayProbe.ms(since: t0)) \(PlayProbe.streamSummary(url: url))"
                )
            } catch is CancellationError {
                return
            } catch {
                guard gen == self.generation else { return }
                PlayProbe.log(
                    "prime.fail",
                    videoId: videoId,
                    "\(PlayProbe.networkFailFlags(error)) ms=\(PlayProbe.ms(since: t0)) err=\(error.localizedDescription) \(PlayProbe.streamSummary(url: url))"
                )
                self.finishPriming(videoId: videoId)
            }
        }
    }

    /// Take a primed item for immediate playback. Clears the store entry.
    /// The preload player must not hand over its current item: an AVPlayerItem
    /// cannot belong to two players, and Release crashes when the song ends
    /// and that item is moved onto the main player.
    func consume(videoId: String) -> Prepared? {
        guard let prepared, prepared.videoId == videoId else { return nil }
        let item = prepared.playerItem
        self.prepared = nil
        cancelPrimeTask()
        primingVideoId = nil

        let wasPreloading = preloadPlayer?.currentItem === item
        if wasPreloading {
            preloadPlayer?.replaceCurrentItem(with: nil)
        }
        if item.status == .failed {
            PlayProbe.log("prime.miss", videoId: videoId, "item failed")
            return nil
        }
        guard PlaybackPreparer.isUsable(
            resolvedAt: prepared.resolvedAt,
            expireAt: prepared.expireAt,
            hasPlayableURL: true
        ) else {
            PlayProbe.log(
                "prime.stale",
                videoId: videoId,
                "age=\(Int(Date().timeIntervalSince(prepared.resolvedAt)))s"
            )
            return nil
        }
        let playbackItem: AVPlayerItem
        if wasPreloading {
            playbackItem = AVPlayerItem(asset: item.asset)
            playbackItem.preferredForwardBufferDuration = item.preferredForwardBufferDuration
        } else {
            playbackItem = item
        }
        PlayProbe.log(
            "prime.hit",
            videoId: videoId,
            "status=\(Self.statusLabel(item.status)) preloaded=\(wasPreloading)"
        )
        let pos = item.currentTime().seconds
        let dur = item.duration.seconds
        print("[YTLite.Handoff] [prime.consume] id=\(videoId) preloaded=\(wasPreloading) status=\(Self.statusLabel(item.status)) pos=\(pos) dur=\(dur)")
        return Prepared(
            videoId: prepared.videoId,
            playback: prepared.playback,
            url: prepared.url,
            playerItem: playbackItem,
            resolvedAt: prepared.resolvedAt,
            expireAt: prepared.expireAt
        )
    }

    func invalidate(videoId: String) {
        if prepared?.videoId == videoId {
            if preloadPlayer?.currentItem === prepared?.playerItem {
                stopBuffering()
            }
            prepared = nil
        }
        if primingVideoId == videoId {
            cancelPrimeTask()
            primingVideoId = nil
        }
    }

    func retainOnly(videoId: String) {
        if let prepared, prepared.videoId != videoId {
            if preloadPlayer?.currentItem === prepared.playerItem {
                stopBuffering()
            }
            self.prepared = nil
        }
        if let primingVideoId, primingVideoId != videoId {
            cancelPrimeTask()
            self.primingVideoId = nil
        }
    }

    func clear() {
        stopBuffering()
        prepared = nil
        cancelPrimeTask()
        primingVideoId = nil
        generation += 1
    }

    /// Hold `item` on a muted paused player so AVFoundation fills its forward buffer.
    private func startBuffering(_ item: AVPlayerItem) {
        let player = preloadPlayer ?? AVPlayer()
        preloadPlayer = player
        player.isMuted = true
        player.volume = 0
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.actionAtItemEnd = .pause
        if player.currentItem !== item {
            player.replaceCurrentItem(with: item)
        }
        player.pause()
        let summary = (item.asset as? AVURLAsset).map { PlayProbe.streamSummary(url: $0.url) } ?? "host=-"
        PlayProbe.log("prime.buffer", videoId: prepared?.videoId, summary)
        print("[YTLite.Handoff] [prime.buffer] id=\(prepared?.videoId ?? "-") \(summary)")
    }

    private func stopBuffering() {
        preloadPlayer?.pause()
        preloadPlayer?.replaceCurrentItem(with: nil)
    }

    private func finishPriming(videoId: String) {
        if primingVideoId == videoId {
            primingVideoId = nil
        }
        primeTask = nil
    }

    private func cancelPrimeTask() {
        primeTask?.cancel()
        primeTask = nil
    }

    private static func statusLabel(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .unknown: return "unknown"
        case .readyToPlay: return "readyToPlay"
        case .failed: return "failed"
        @unknown default: return "other"
        }
    }
}
