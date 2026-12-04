import Foundation

/// Temporary stage probe for diagnosing playback failures (filter Console: `YTLite.PlayProbe`).
/// Timing / concurrency counters are observe-only — they must not drive control flow.
enum PlayProbe {
    static let tag = "YTLite.PlayProbe"

    private static let stateLock = NSLock()
    private static var inflightResolves = 0
    private static var inflightBridgeInvokes = 0
    private static var inflightHTTP = 0

    static func now() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }

    static func ms(since start: CFAbsoluteTime) -> Int {
        max(0, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded()))
    }

    static func newTraceId() -> String {
        String(UUID().uuidString.prefix(8))
    }

    @discardableResult
    static func markResolveEnter() -> Int {
        stateLock.lock()
        inflightResolves += 1
        let n = inflightResolves
        stateLock.unlock()
        return n
    }

    @discardableResult
    static func markResolveLeave() -> Int {
        stateLock.lock()
        inflightResolves = max(0, inflightResolves - 1)
        let n = inflightResolves
        stateLock.unlock()
        return n
    }

    @discardableResult
    static func markBridgeInvokeEnter() -> Int {
        stateLock.lock()
        inflightBridgeInvokes += 1
        let n = inflightBridgeInvokes
        stateLock.unlock()
        return n
    }

    @discardableResult
    static func markBridgeInvokeLeave() -> Int {
        stateLock.lock()
        inflightBridgeInvokes = max(0, inflightBridgeInvokes - 1)
        let n = inflightBridgeInvokes
        stateLock.unlock()
        return n
    }

    @discardableResult
    static func markHTTPEnter() -> Int {
        stateLock.lock()
        inflightHTTP += 1
        let n = inflightHTTP
        stateLock.unlock()
        return n
    }

    @discardableResult
    static func markHTTPLeave() -> Int {
        stateLock.lock()
        inflightHTTP = max(0, inflightHTTP - 1)
        let n = inflightHTTP
        stateLock.unlock()
        return n
    }

    static func concurrencySnapshot() -> String {
        stateLock.lock()
        let e = inflightResolves
        let b = inflightBridgeInvokes
        let h = inflightHTTP
        stateLock.unlock()
        return "inflightResolve=\(e) inflightBridge=\(b) inflightHTTP=\(h)"
    }

    /// Classify resolver HTTP URLs for timeout diagnosis.
    static func httpKind(url: String) -> String {
        let u = url.lowercased()
        if u.contains(SaltedLiteral.pathPlayerNeedle) { return "player" }
        if u.contains(SaltedLiteral.pathNextNeedle) { return "next" }
        if u.contains(SaltedLiteral.pathCatalogApiNeedle) { return "catalog" }
        if u.contains(SaltedLiteral.hostGooglevideo) { return "cdn" }
        if u.contains(SaltedLiteral.hostSiteDomainSlash) || u.contains(SaltedLiteral.hostShortLinkSlash) { return "html" }
        return "other"
    }

    /// Compact stream URL identity for playback probes.
    static func streamSummary(url: URL) -> String {
        let host = url.host ?? "?"
        let path = String(url.path.prefix(48))
        var itag = "-"
        var expire = "-"
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            if let v = items.first(where: { $0.name == "itag" })?.value { itag = v }
            if let v = items.first(where: { $0.name == "expire" })?.value { expire = v }
        }
        let kind: String
        if url.pathExtension.lowercased() == "m3u8" || url.absoluteString.contains("manifest/hls") {
            kind = "hls"
        } else if host.contains(SaltedLiteral.hostGooglevideoShort) {
            kind = "cdn"
        } else {
            kind = "other"
        }
        return "kind=\(kind) host=\(host) itag=\(itag) expire=\(expire) path=\(path)"
    }

    /// NSURLErrorTimedOut (-1001) and close cousins for stream open failures.
    static func networkFailFlags(_ error: Error?) -> String {
        guard let error else { return "isTimeout=0 isCancel=0 code=- errDomain=-" }
        let ns = error as NSError
        var code = ns.code
        var domain = ns.domain
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            // Prefer URL-layer code when AVFoundation wraps it.
            if underlying.domain == NSURLErrorDomain {
                code = underlying.code
                domain = underlying.domain
            }
        }
        let timedOutCode = URLError.timedOut.rawValue
        let cancelledCode = URLError.cancelled.rawValue
        let desc = ns.localizedDescription.lowercased()
        let isTimeout = (domain == NSURLErrorDomain && code == timedOutCode)
            || code == -1001
            || desc.contains("timed out")
            || desc.contains("timeout")
        let isCancel = domain == NSURLErrorDomain && code == cancelledCode
        return "isTimeout=\(isTimeout ? 1 : 0) isCancel=\(isCancel ? 1 : 0) code=\(code) errDomain=\(domain)"
    }

    static func isNetworkTimeout(_ error: Error?) -> Bool {
        networkFailFlags(error).contains("isTimeout=1")
    }

    static func log(_ stage: String, videoId: String? = nil, _ detail: String = "") {
        #if DEBUG
        let idPart = videoId.map { " id=\($0)" } ?? ""
        let detailPart = detail.isEmpty ? "" : " | \(detail)"
        print("[\(tag)] [\(stage)]\(idPart)\(detailPart)")
        #endif
    }

    static func log(
        _ stage: String,
        videoId: String? = nil,
        trace: String?,
        _ detail: String = ""
    ) {
        #if DEBUG
        let tracePart = trace.map { " t=\($0)" } ?? ""
        let idPart = videoId.map { " id=\($0)" } ?? ""
        let detailPart = detail.isEmpty ? "" : " | \(detail)"
        print("[\(tag)] [\(stage)]\(idPart)\(tracePart)\(detailPart)")
        #endif
    }
}

struct StreamFormat: Identifiable, Sendable, Equatable {
    var id: Int { itag }
    let itag: Int
    let url: URL
    let mimeType: String
    let width: Int
    let height: Int
    let acodec: String
    let vcodec: String

    var isAudioOnly: Bool {
        !acodec.isEmpty && acodec != "none" && (vcodec.isEmpty || vcodec == "none")
    }

    var isMuxed: Bool {
        !acodec.isEmpty && acodec != "none" && !vcodec.isEmpty && vcodec != "none"
    }

    /// Progressive MP4 is what `AVPlayerItem(url:)` can open reliably.
    var isLikelyMP4: Bool {
        let lower = mimeType.lowercased()
        return lower.contains("mp4") || lower.contains("m4a") || lower.contains("mpeg")
    }
}

struct VideoPlayback: Sendable, Equatable {
    let videoId: String
    let title: String
    let channelName: String
    /// ***
    let channelId: String?
    let durationSeconds: Int
    let formats: [StreamFormat]
    let thumbnailURL: URL?
    let captionTracks: [CaptionTrack]
    /// HLS master playlist when present (often the only AVPlayer-friendly Shorts stream).
    let hlsManifestURL: URL?

    init(
        videoId: String,
        title: String,
        channelName: String,
        channelId: String?,
        durationSeconds: Int,
        formats: [StreamFormat],
        thumbnailURL: URL?,
        captionTracks: [CaptionTrack],
        hlsManifestURL: URL? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.channelName = channelName
        self.channelId = channelId
        self.durationSeconds = durationSeconds
        self.formats = formats
        self.thumbnailURL = thumbnailURL
        self.captionTracks = captionTracks
        self.hlsManifestURL = hlsManifestURL
    }

    func preferredStreamURL(preferVideo: Bool = true) -> URL? {
        // Prefer progressive muxed itag 18 (then 22/37); HLS only if no muxed URL.
        // Adaptive DASH cannot be opened via AVPlayerItem(url:).
        if let url = PlaybackFormatSelector.select(formats: formats, preferVideo: preferVideo)?.url {
            return url
        }
        if preferVideo {
            return hlsManifestURL
        }
        return nil
    }

    func preferredStreamDescription(preferVideo: Bool = true) -> String {
        if let fmt = PlaybackFormatSelector.select(formats: formats, preferVideo: preferVideo) {
            return "itag=\(fmt.itag) mime=\(fmt.mimeType.prefix(64)) muxed=\(fmt.isMuxed)"
        }
        if preferVideo, hlsManifestURL != nil {
            return "hls"
        }
        return "none"
    }
}

enum PlaybackFormatSelector {
    /// Pure-audio itags offered by the player audio/video toggle, highest quality first.
    static let audioToggleItags = [141, 140, 139]

    /// URL the player will open. Audio mode uses 141, then 140, then 139.
    static func playbackURL(in playback: VideoPlayback, preferAudio: Bool) -> URL? {
        if preferAudio, let audio = selectToggleAudio(in: playback.formats) {
            return audio.url
        }
        return playback.preferredStreamURL(preferVideo: true)
            ?? playback.preferredStreamURL(preferVideo: false)
    }

    /// 141, then 140, then 139. Prefers a pure-audio row when the itag appears more than once.
    static func audioToggleCandidates(in formats: [StreamFormat]) -> [StreamFormat] {
        audioToggleItags.compactMap { itag in
            let matches = formats.filter { $0.itag == itag }
            return matches.first(where: \.isAudioOnly) ?? matches.first
        }
    }

    /// First available toggle audio. Nil when none of 141, 140, 139 are present.
    static func selectToggleAudio(in formats: [StreamFormat]) -> StreamFormat? {
        audioToggleCandidates(in: formats).first
    }

    static func queryItag(_ url: URL) -> Int? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "itag" })?
            .value
            .flatMap(Int.init)
    }

    /// Drop a byte-range cap so AVPlayer can read the whole audio file instead of a short slice.
    static func directFileURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let blocked: Set<String> = ["range", "rn", "rbuf"]
        let kept = components.queryItems?.filter { !blocked.contains($0.name.lowercased()) }
        if kept?.count == components.queryItems?.count { return url }
        components.queryItems = kept
        return components.url ?? url
    }

    /// Muxed A+V only for progressive; preferred order is itag 18 → 22 → 37.
    static func select(formats: [StreamFormat], preferVideo: Bool) -> StreamFormat? {
        if preferVideo {
            for itag in CatalogConstants.preferredVideoItags {
                if let hit = formats.first(where: {
                    $0.itag == itag && $0.isMuxed
                }) {
                    return hit
                }
            }
            if let muxedMP4 = formats
                .filter({ $0.isMuxed && $0.isLikelyMP4 })
                .max(by: { $0.height < $1.height })
            {
                return muxedMP4
            }
            if let muxed = formats.filter(\.isMuxed).max(by: { $0.height < $1.height }) {
                return muxed
            }
            // Never return adaptive video-only — AVPlayer reports "Cannot Open".
            return nil
        } else {
            for itag in CatalogConstants.preferredAudioItags {
                if let hit = formats.first(where: { $0.itag == itag && $0.isAudioOnly }) {
                    return hit
                }
            }
            return formats.first(where: \.isAudioOnly)
        }
    }
}

enum ResolveResultMapper {
    static func map(envelope: [String: Any], fallbackVideoId: String) throws -> VideoPlayback {
        PlayProbe.log("res.map.start", videoId: fallbackVideoId)
        guard let data = envelope["data"] as? [String: Any] else {
            PlayProbe.log("res.map.fail", videoId: fallbackVideoId, "missing data")
            throw StreamResolver.StreamResolverError.invalidResponse("missing data")
        }
        // Remote script `createExtractMsg` always sets success:true; real failures land in
        // errorMsg / music:null (same as Android JsResultMapper.playbackErrorMessage).
        let topError = stringValue(data["errorMsg"]).nilIfEmpty
            ?? stringValue(data["errorMSG"]).nilIfEmpty
        let explicitFail = (data["success"] as? Bool) == false
        if explicitFail {
            PlayProbe.log(
                "res.map.fail",
                videoId: fallbackVideoId,
                "explicitFail err=\(topError ?? "extract failed")"
            )
            throw StreamResolver.StreamResolverError.resolveFailed(
                topError ?? "extract failed"
            )
        }
        guard let payload = data["data"] as? [String: Any] else {
            PlayProbe.log(
                "res.map.fail",
                videoId: fallbackVideoId,
                "missing payload err=\(topError ?? "-")"
            )
            throw StreamResolver.StreamResolverError.invalidResponse(
                topError ?? "missing payload"
            )
        }
        let nestedError = stringValue(payload["errMsg"]).nilIfEmpty
            ?? stringValue(payload["errorMSG"]).nilIfEmpty
            ?? stringValue(payload["errorMsg"]).nilIfEmpty
            ?? topError
        let music = payload["music"] as? [String: Any]
        guard let music else {
            let msg = (nestedError ?? "Unable to extract playable stream")
                .replacingOccurrences(of: "__notRetry@", with: "")
            PlayProbe.log("res.map.fail", videoId: fallbackVideoId, "music=null err=\(msg)")
            throw StreamResolver.StreamResolverError.resolveFailed(msg)
        }
        let rawFormats = music["formats"] as? [[String: Any]] ?? []
        var formats: [StreamFormat] = []
        var hlsFromFormat: URL?
        for item in rawFormats {
            guard let urlString = item["url"] as? String,
                  let url = URL(string: urlString),
                  !urlString.isEmpty
            else { continue }
            let lower = urlString.lowercased()
            if lower.contains(".m3u8") {
                if hlsFromFormat == nil { hlsFromFormat = url }
                continue
            }
            let itag = intValue(item["itag"]) ?? 0
            let mime = (item["type"] as? String)
                ?? (item["mimeType"] as? String)
                ?? ""
            formats.append(
                StreamFormat(
                    itag: itag,
                    url: url,
                    mimeType: mime,
                    width: intValue(item["width"]) ?? 0,
                    height: intValue(item["height"]) ?? 0,
                    acodec: stringValue(item["acodec"]),
                    vcodec: stringValue(item["vcodec"])
                )
            )
        }
        let hlsManifestURL = hlsManifestURL(from: music)
            ?? hlsManifestURL(from: payload)
            ?? hlsFromFormat
        guard !formats.isEmpty || hlsManifestURL != nil else {
            let msg = (nestedError ?? "no formats with url")
                .replacingOccurrences(of: "__notRetry@", with: "")
            PlayProbe.log(
                "res.map.fail",
                videoId: fallbackVideoId,
                "no formats/hls (raw=\(rawFormats.count)) err=\(msg)"
            )
            throw StreamResolver.StreamResolverError.resolveFailed(msg)
        }

        let videoId = stringValue(music["videoId"]).nilIfEmpty
            ?? extractVideoId(from: stringValue(payload["url"]))
            ?? fallbackVideoId
        let title = stringValue(music["title"]).nilIfEmpty ?? videoId
        let channel = stringValue(music["uploader"]).nilIfEmpty
            ?? stringValue(music["channel"]).nilIfEmpty
            ?? ""
        let channelId = stringValue(music["channelID"]).nilIfEmpty
            ?? stringValue(music["channelId"]).nilIfEmpty
            ?? stringValue(music["uploader_id"]).nilIfEmpty
            ?? channelId(fromUploaderURL: stringValue(music["uploader_url"]).nilIfEmpty
                ?? stringValue(music["channel_url"]).nilIfEmpty)
        let duration = intValue(music["duration"]) ?? 0
        let thumb = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
        let captions = mapCaptions(music)

        PlayProbe.log(
            "res.map.ok",
            videoId: videoId,
            "formats=\(formats.count) hls=\(hlsManifestURL != nil) duration=\(duration)s title=\(title.prefix(40))"
        )
        return VideoPlayback(
            videoId: videoId,
            title: title,
            channelName: channel,
            channelId: channelId,
            durationSeconds: duration,
            formats: formats,
            thumbnailURL: thumb,
            captionTracks: captions,
            hlsManifestURL: hlsManifestURL
        )
    }

    /// Live streams often only expose HLS; JS payload may nest it under music / streamingData.
    private static func hlsManifestURL(from root: [String: Any]) -> URL? {
        let directKeys = [
            "hlsManifestUrl", "hls_manifest_url", "manifest_url", "hlsUrl", "hls_url",
        ]
        for key in directKeys {
            if let url = stringValue(root[key]).nilIfEmpty.flatMap(URL.init(string:)) {
                return url
            }
        }
        if let streaming = root["streamingData"] as? [String: Any] {
            for key in directKeys {
                if let url = stringValue(streaming[key]).nilIfEmpty.flatMap(URL.init(string:)) {
                    return url
                }
            }
        }
        if let player = root["player_response"] as? [String: Any]
            ?? root["playerResponse"] as? [String: Any],
           let streaming = player["streamingData"] as? [String: Any]
        {
            for key in directKeys {
                if let url = stringValue(streaming[key]).nilIfEmpty.flatMap(URL.init(string:)) {
                    return url
                }
            }
        }
        return nil
    }

    private static func channelId(fromUploaderURL urlString: String?) -> String? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        if let idx = parts.firstIndex(of: "channel"), parts.indices.contains(idx + 1) {
            let id = parts[idx + 1]
            return id.hasPrefix("UC") ? id : nil
        }
        return nil
    }

    private static func mapCaptions(_ music: [String: Any]) -> [CaptionTrack] {
        var byCode: [String: CaptionTrack] = [:]
        collectCaptionMap(music["subtitles"] as? [String: Any], into: &byCode, isAuto: false)
        collectCaptionMap(music["automatic_captions"] as? [String: Any], into: &byCode, isAuto: true)
        if let arr = music["captionTracks"] as? [[String: Any]] {
            for track in arr {
                let base = stringValue(track["baseUrl"]).nilIfEmpty
                    ?? stringValue(track["url"]).nilIfEmpty
                guard let base else { continue }
                var code = stringValue(track["languageCode"])
                if code.isEmpty {
                    code = stringValue(track["vssId"]).replacingOccurrences(of: ".", with: "")
                }
                if code.isEmpty { code = "und" }
                let nameDict = track["name"] as? [String: Any]
                let display = stringValue(nameDict?["simpleText"]).nilIfEmpty
                    ?? stringValue(track["name"]).nilIfEmpty
                    ?? code
                if byCode[code] == nil {
                    byCode[code] = CaptionTrack(
                        languageCode: code,
                        displayName: display,
                        baseURL: base,
                        isAutoGenerated: track["kind"] as? String == "asr"
                            || (track["isTranslatable"] as? Bool ?? false)
                    )
                }
            }
        }
        return Array(byCode.values)
    }

    private static func collectCaptionMap(
        _ map: [String: Any]?,
        into out: inout [String: CaptionTrack],
        isAuto: Bool
    ) {
        guard let map else { return }
        for (code, value) in map {
            guard let entries = value as? [[String: Any]] else { continue }
            for entry in entries {
                let url = stringValue(entry["url"])
                guard !url.isEmpty else { continue }
                let display = stringValue(entry["name"]).nilIfEmpty ?? code
                if out[code] == nil {
                    out[code] = CaptionTrack(
                        languageCode: code,
                        displayName: display,
                        baseURL: url,
                        isAutoGenerated: isAuto
                    )
                }
            }
        }
    }

    private static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }

    private static func stringValue(_ any: Any?) -> String {
        switch any {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return ""
        }
    }

    private static func extractVideoId(from url: String?) -> String? {
        guard let url else { return nil }
        return CatalogURL.videoId(from: url)
    }
}

/// When InnerTube JS clients return UNPLAYABLE:
/// 1) ANDROID `/catalogi/v1/player` with `signatureTimestamp` (direct googlevideo URLs, no nsig)
/// 2) scrape `ytInitialPlayerResponse` from watch HTML (often 403 without nsig — last resort)
enum WatchPagePlayerFallback {
    /// Cap so a hung ANDROID player never burns the full URLSession request timeout
    /// before the WKWebView bridge can start.
    private static let fastPathDeadlineSeconds: TimeInterval = 6

    /// One-request fast path using the configured Android client and STS.
    /// Falls back to the WKWebView resolver when catalog rejects this client.
    /// Hard-capped so failure is fail-fast (does not wait ~30s HTTP timeout).
    static func extractFast(videoId: String) async -> VideoPlayback? {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let cfg = ResolverRemoteConfigStore.current
        guard cfg.enableAndroidPlayerFallback else {
            PlayProbe.log("res.fast.skip", videoId: id, "androidFallbackDisabled")
            return nil
        }
        let t0 = PlayProbe.now()
        PlayProbe.log(
            "res.fast.begin",
            videoId: id,
            "deadlineSec=\(Int(fastPathDeadlineSeconds)) sts=\(cfg.signatureTimestamp)"
        )
        return await withTaskGroup(of: VideoPlayback?.self) { group in
            group.addTask {
                let androidT0 = PlayProbe.now()
                let result = await extractViaAndroidPlayer(
                    videoId: id,
                    signatureTimestamp: cfg.signatureTimestamp,
                    clientVersion: cfg.androidClientVersion,
                    requestTimeout: fastPathDeadlineSeconds
                )
                PlayProbe.log(
                    "res.fast.android.done",
                    videoId: id,
                    "ms=\(PlayProbe.ms(since: androidT0)) hit=\(result != nil)"
                )
                return result
            }
            group.addTask {
                try? await Task.sleep(
                    nanoseconds: UInt64(fastPathDeadlineSeconds * 1_000_000_000)
                )
                PlayProbe.log(
                    "res.fast.deadline.fire",
                    videoId: id,
                    "limitMs=\(Int(fastPathDeadlineSeconds * 1000))"
                )
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first {
                PlayProbe.log(
                    "res.fast.hit",
                    videoId: id,
                    "ms=\(PlayProbe.ms(since: t0)) formats=\(first.formats.count)"
                )
            } else {
                PlayProbe.log(
                    "res.fast.miss",
                    videoId: id,
                    "ms=\(PlayProbe.ms(since: t0)) deadline_or_reject"
                )
            }
            return first
        }
    }

    static func extract(videoId: String) async throws -> VideoPlayback {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            throw StreamResolver.StreamResolverError.invalidResponse("empty videoId")
        }
        PlayProbe.log("res.fallback.start", videoId: id)
        let cfg = ResolverRemoteConfigStore.current
        // Normalize Shorts → watch before scraping (never hit /shorts/{id}).
        let pages = [
            CatalogURL.canonicalWatchURL(CatalogURL.watchURL(videoId: id)),
            CatalogURL.canonicalWatchURL("\(SaltedLiteral.hostMobile)/watch?v=\(id)"),
        ]
        var lastError: Error = StreamResolver.StreamResolverError.resolveFailed("unplayable")
        var signatureTimestamp = cfg.signatureTimestamp
        for pageURL in pages {
            PlayProbe.log("res.fallback.page", videoId: id, pageURL)
            do {
                let html = try await fetchHTML(pageURL)
                PlayProbe.log(
                    "res.fallback.html",
                    videoId: id,
                    "bytes=\(html.utf8.count)"
                )
                if let sts = extractSignatureTimestamp(from: html) {
                    signatureTimestamp = sts
                }

                // Prefer ANDROID player: WEB HTML progressive URLs commonly 403 without nsig.
                if cfg.enableAndroidPlayerFallback,
                   let androidPlayback = await extractViaAndroidPlayer(
                    videoId: id,
                    signatureTimestamp: signatureTimestamp,
                    clientVersion: cfg.androidClientVersion
                   )
                {
                    PlayProbe.log(
                        "res.fallback.android.ok",
                        videoId: id,
                        "formats=\(androidPlayback.formats.count) sts=\(signatureTimestamp)"
                    )
                    return androidPlayback
                }

                guard cfg.enableWatchPageFallback else {
                    throw StreamResolver.StreamResolverError.resolveFailed("watch page fallback disabled")
                }
                guard let player = extractPlayerResponseJSON(from: html) else {
                    PlayProbe.log("res.fallback.fail", videoId: id, "no player json")
                    continue
                }
                let mapped = try mapPlayerResponse(player, fallbackVideoId: id, source: "html")
                PlayProbe.log(
                    "res.fallback.ok",
                    videoId: id,
                    "formats=\(mapped.formats.count) source=html"
                )
                return mapped
            } catch {
                PlayProbe.log(
                    "res.fallback.fail",
                    videoId: id,
                    error.localizedDescription
                )
                lastError = error
            }
        }

        // HTML fetch may have failed; still try ANDROID with configured STS.
        if cfg.enableAndroidPlayerFallback,
           let androidPlayback = await extractViaAndroidPlayer(
            videoId: id,
            signatureTimestamp: signatureTimestamp,
            clientVersion: cfg.androidClientVersion
           )
        {
            PlayProbe.log(
                "res.fallback.android.ok",
                videoId: id,
                "formats=\(androidPlayback.formats.count) sts=\(signatureTimestamp) no-html"
            )
            return androidPlayback
        }

        PlayProbe.log("res.fallback.exhausted", videoId: id, lastError.localizedDescription)
        throw lastError
    }

    /// ANDROID Innertube player on `www.catalog.com` — returns plain `url` formats (no `n=`).
    private static func extractViaAndroidPlayer(
        videoId: String,
        signatureTimestamp: Int,
        clientVersion: String,
        requestTimeout: TimeInterval? = nil
    ) async -> VideoPlayback? {
        let androidUA =
            "\(SaltedLiteral.androidPackagePrefix)\(clientVersion) (Linux; U; Android 11) gzip"
        PlayProbe.log(
            "res.fallback.android.begin",
            videoId: videoId,
            "sts=\(signatureTimestamp) ver=\(clientVersion) timeout=\(requestTimeout.map { String(Int($0)) } ?? "default")"
        )
        let androidT0 = PlayProbe.now()
        let body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID",
                    "clientVersion": clientVersion,
                    "androidSdkVersion": 30,
                    "userAgent": androidUA,
                    "osName": "Android",
                    "osVersion": "11",
                    "hl": CatalogConstants.hl,
                    "timeZone": "UTC",
                    "utcOffsetMinutes": 0,
                ],
            ],
            "videoId": videoId,
            "playbackContext": [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS",
                    "signatureTimestamp": signatureTimestamp,
                ],
            ],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let bodyText = String(data: data, encoding: .utf8)
        else {
            PlayProbe.log("res.fallback.android.fail", videoId: videoId, "body encode")
            return nil
        }
        let result = await CatalogHTTPClient.shared.request(
            url: "\(SaltedLiteral.hostWWW)\(SaltedLiteral.pathPlayer)",
            method: "POST",
            headers: [
                "User-Agent": androidUA,
                "Content-Type": "application/json",
                SaltedLiteral.headerClientName: "3",
                SaltedLiteral.headerClientVersion: clientVersion,
                "Origin": SaltedLiteral.hostWWW,
                "Referer": SaltedLiteral.refererSlash,
            ],
            body: bodyText,
            timeout: requestTimeout
        )
        PlayProbe.log(
            "res.android.http",
            videoId: videoId,
            "ok=\(result.success) code=\(result.errCode) bytes=\(result.body.utf8.count) ms=\(PlayProbe.ms(since: androidT0)) timeout=\(requestTimeout.map { String(Int($0)) } ?? "default") err=\(result.errMsg)"
        )
        guard result.success,
              let raw = result.body.data(using: .utf8),
              let player = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else {
            PlayProbe.log(
                "res.fallback.android.fail",
                videoId: videoId,
                "http code=\(result.errCode) ms=\(PlayProbe.ms(since: androidT0)) \(result.errMsg)"
            )
            return nil
        }
        do {
            let mapped = try mapPlayerResponse(player, fallbackVideoId: videoId, source: "android")
            guard mapped.formats.contains(where: \.isMuxed) || mapped.hlsManifestURL != nil else {
                PlayProbe.log(
                    "res.fallback.android.fail",
                    videoId: videoId,
                    "no muxed/hls ms=\(PlayProbe.ms(since: androidT0))"
                )
                return nil
            }
            PlayProbe.log(
                "res.fallback.android.ok",
                videoId: videoId,
                "formats=\(mapped.formats.count) ms=\(PlayProbe.ms(since: androidT0))"
            )
            return mapped
        } catch {
            PlayProbe.log(
                "res.fallback.android.fail",
                videoId: videoId,
                "\(error.localizedDescription) ms=\(PlayProbe.ms(since: androidT0))"
            )
            return nil
        }
    }

    private static func extractSignatureTimestamp(from html: String) -> Int? {
        let patterns = [
            #"\"STS\"\s*:\s*(\d+)"#,
            #"signatureTimestamp[=:]\s*(\d+)"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: html,
                   range: NSRange(html.startIndex..., in: html)
               ),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: html),
               let value = Int(html[range])
            {
                return value
            }
        }
        return nil
    }

    private static func fetchHTML(_ url: String) async throws -> String {
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "GET",
            headers: [
                "User-Agent": CatalogConstants.userAgent,
                "Referer": SaltedLiteral.refererSlash,
                "Accept-Language": "en-US,en;q=0.9",
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ],
            body: nil
        )
        guard result.success, !result.body.isEmpty else {
            throw StreamResolver.StreamResolverError.resolveFailed(
                result.errMsg.isEmpty ? "watch page fetch failed" : result.errMsg
            )
        }
        return result.body
    }

    /// Locates `ytInitialPlayerResponse = {...}` (skips `= null` stubs).
    private static func extractPlayerResponseJSON(from html: String) -> [String: Any]? {
        let marker = SaltedLiteral.markerPlayerResponse
        var searchStart = html.startIndex
        while let markerRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            let after = html[markerRange.upperBound...]
              .drop(while: { $0.isWhitespace || $0 == "\n" || $0 == "\r" })
            if after.hasPrefix("null") {
                searchStart = markerRange.upperBound
                continue
            }
            guard after.first == "{" else {
                searchStart = markerRange.upperBound
                continue
            }
            let braceIndex = after.startIndex
            // Map into full-string index
            let absoluteBrace = braceIndex
            if let jsonText = extractBalancedObject(from: html, startingAt: absoluteBrace),
               let data = jsonText.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["videoDetails"] != nil || obj["streamingData"] != nil
            {
                return obj
            }
            searchStart = markerRange.upperBound
        }
        return nil
    }

    private static func extractBalancedObject(from text: String, startingAt start: String.Index) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                switch ch {
                case "\"":
                    inString = true
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...i])
                    }
                default:
                    break
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func mapPlayerResponse(
        _ player: [String: Any],
        fallbackVideoId: String,
        source: String
    ) throws -> VideoPlayback {
        let status = ((player["playabilityStatus"] as? [String: Any])?["status"] as? String)?
            .uppercased() ?? ""
        guard status == "OK" || status.isEmpty else {
            let reason = ((player["playabilityStatus"] as? [String: Any])?["reason"] as? String)?
                .nilIfEmpty
            throw StreamResolver.StreamResolverError.resolveFailed(reason ?? status.lowercased())
        }

        let streaming = player["streamingData"] as? [String: Any] ?? [:]
        let hlsManifestURL = (streaming["hlsManifestUrl"] as? String)?
            .catalogUnescaped
            .nilIfEmpty
            .flatMap(URL.init(string:))
        // Prefer progressive `formats` (muxed) over adaptiveFragments for AVPlayer.
        let progressive = streaming["formats"] as? [[String: Any]] ?? []
        let adaptive = streaming["adaptiveFormats"] as? [[String: Any]] ?? []
        let formats: [StreamFormat] = (progressive + adaptive).compactMap { item in
            guard let urlString = (item["url"] as? String)?.nilIfEmpty,
                  let url = URL(string: urlString.catalogUnescaped)
            else { return nil }
            let mime = (item["mimeType"] as? String) ?? (item["type"] as? String) ?? ""
            let codecs = mimeCodecs(mime)
            let hasAudio = codecs.contains(where: { $0.hasPrefix("mp4a") || $0.hasPrefix("opus") || $0.hasPrefix("aac") })
                || mime.contains("audio/")
                || item["audioQuality"] != nil
                || item["audioSampleRate"] != nil
            let hasVideo = codecs.contains(where: { $0.hasPrefix("avc") || $0.hasPrefix("vp9") || $0.hasPrefix("av01") || $0.hasPrefix("hev") })
                || mime.contains("video/")
                || ((item["width"] as? Int) ?? 0) > 0
                || ((item["height"] as? Int) ?? 0) > 0
            return StreamFormat(
                itag: intValue(item["itag"]) ?? 0,
                url: url,
                mimeType: mime,
                width: intValue(item["width"]) ?? 0,
                height: intValue(item["height"]) ?? 0,
                acodec: hasAudio ? (codecs.first(where: { $0.hasPrefix("mp4a") || $0.hasPrefix("opus") }) ?? "audio") : "none",
                vcodec: hasVideo ? (codecs.first(where: { $0.hasPrefix("avc") || $0.hasPrefix("vp9") || $0.hasPrefix("av01") }) ?? "video") : "none"
            )
        }
        let muxedCount = formats.filter(\.isMuxed).count
        PlayProbe.log(
            "res.fallback.formats",
            videoId: fallbackVideoId,
            "source=\(source) total=\(formats.count) muxed=\(muxedCount) hls=\(hlsManifestURL != nil) progressive=\(progressive.count) adaptive=\(adaptive.count)"
        )
        guard !formats.isEmpty || hlsManifestURL != nil else {
            throw StreamResolver.StreamResolverError.resolveFailed("watch page: no formats with url")
        }

        let details = player["videoDetails"] as? [String: Any] ?? [:]
        let videoId = (details["videoId"] as? String)?.nilIfEmpty ?? fallbackVideoId
        let title = (details["title"] as? String)?.nilIfEmpty ?? videoId
        let micro = (player["microformat"] as? [String: Any])
            .flatMap { $0["playerMicroformatRenderer"] as? [String: Any] }
        let channel = (details["author"] as? String)?.nilIfEmpty
            ?? (micro?["ownerChannelName"] as? String)?.nilIfEmpty
            ?? ""
        let channelId = (details["channelId"] as? String)?.nilIfEmpty
        let duration = intValue(details["lengthSeconds"]) ?? 0

        return VideoPlayback(
            videoId: videoId,
            title: title,
            channelName: channel,
            channelId: channelId,
            durationSeconds: duration,
            formats: formats,
            thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
            captionTracks: [],
            hlsManifestURL: hlsManifestURL
        )
    }

    private static func mimeCodecs(_ mime: String) -> [String] {
        guard let range = mime.range(of: "codecs=\"") else { return [] }
        let rest = mime[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return [] }
        return String(rest[..<end])
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }

    private static func stringValue(_ any: Any?) -> String {
        switch any {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return ""
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func nested(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    /// catalog HTML embeds `&` as `\u0026`.
    var catalogUnescaped: String {
        replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\/", with: "/")
    }
}
