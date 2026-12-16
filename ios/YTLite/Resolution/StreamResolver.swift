import Foundation
import WebKit

/// WKWebView bridge mirroring Android JS stream engine + `VsPlayerBridge`.
@MainActor
final class StreamResolver: NSObject, WKScriptMessageHandler {
    enum StreamResolverError: LocalizedError {
        case missingBridgeAsset
        case notReady
        case timeout
        case resolveFailed(String)
        case invalidResponse(String)
        case bundleUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .missingBridgeAsset: return "Stream resolver not installed yet"
            case .notReady: return "Stream resolver not ready"
            case .timeout: return "Stream resolver timed out"
            case .resolveFailed(let msg): return msg
            case .invalidResponse(let msg): return "Invalid resolve response: \(msg)"
            case .bundleUnavailable(let msg): return msg
            }
        }
    }

    static let shared = StreamResolver()

    private var webView: WKWebView?
    private var readyContinuations: [CheckedContinuation<Void, Error>] = []
    private var isReady = false
    private var isPreparing = false
    private var pendingResults: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private let invokeTimeoutSeconds: TimeInterval = 20
    private let visitorTTL: TimeInterval = 30 * 60
    private let visitorRefreshDeadlineSeconds: TimeInterval = 5
    private var visitorData: String?
    private var visitorFetchedAt: Date?
    /// Muxed resolve results for this process. A failed open drops the entry so the next play asks again.
    private var cachedMuxedPlayback: [String: VideoPlayback] = [:]
    /// A newer script was installed while this bridge was already loaded.
    private var bundleStale = false
    /// Bumped when a failed resolve throws away the page. A load already in flight must not put it back.
    private var bridgeGeneration = 0
    /// Single WKWebView cannot safely run concurrent resolves (HTTP callbacks interleave).
    private var bridgeLocked = false
    private struct BridgeWaiter {
        let id: UUID
        let cont: CheckedContinuation<Void, Error>
    }
    private var bridgeWaiters: [BridgeWaiter] = []

    /// Probe-only: which bridge invoke is currently running (for correlating HTTP logs).
    private var probeActiveInvokeUID: String?
    private var probeActiveInvokeVideoId: String?
    private var probeActiveInvokeStartedAt: CFAbsoluteTime?


    /// JS / asset names that must match the published remote bundle.
    private enum RemoteContract {
        static var scriptFile: String { SaltedLiteral.scriptResolution }
        static let onReady = "onResolverReady"
        /// Shipped `bridge-ios.html` still posts this name. Same signal as `onResolverReady`.
        static let onReadyLegacy = "onExtractorReady"
        static let onError = "onResolverError"
        static let onErrorLegacy = "onExtractorError"
        static let configGlobal = "window.__resolverConfig"
    }

    /// Load the bridge page without resolving a video, so the first play skips WebKit startup.
    func warm() {
        guard !isReady, !isPreparing else { return }
        Task { @MainActor in
            _ = try? await self.ensureReady()
        }
    }

    func ensureReady() async throws {
        if isReady {
            PlayProbe.log("resolve.bridge.ensureReady.hit", "alreadyReady=1")
            return
        }
        let t0 = PlayProbe.now()
        PlayProbe.log(
            "resolve.bridge.ensureReady.wait",
            "preparing=\(isPreparing) waiters=\(readyContinuations.count)"
        )
        if !isPreparing {
            isPreparing = true
            Task { @MainActor in
                do {
                    try await self.prepareWebViewFromBundle()
                } catch {
                    self.markFailed(error.localizedDescription)
                }
            }
        }
        let parkedAt = PlayProbe.now()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !self.isReady else { return }
            let url = self.webView?.url?.lastPathComponent ?? "-"
            PlayProbe.log(
                "resolve.bridge.ensureReady.still",
                "ms=\(PlayProbe.ms(since: parkedAt)) preparing=\(self.isPreparing) waiters=\(self.readyContinuations.count) webView=\(self.webView != nil) inWindow=\(self.webView?.window != nil) url=\(url)"
            )
        }
        // A bridge that never posts ready used to park the play task forever, so the
        // canvas spinner never came down after a failed load.
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            if self.isReady {
                                cont.resume()
                            } else {
                                self.readyContinuations.append(cont)
                            }
                        }
                    } onCancel: {
                        Task { @MainActor in
                            self.cancelReadyWaiters()
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.invokeTimeoutSeconds * 1_000_000_000))
                    throw StreamResolverError.timeout
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            let cancelled = error is CancellationError
            if !isReady, !cancelled {
                PlayProbe.log(
                    "resolve.bridge.ensureReady.timeout",
                    "ms=\(PlayProbe.ms(since: t0)) \(error.localizedDescription)"
                )
                expireReadyWaiters(error)
            }
            throw error
        }
        PlayProbe.log(
            "resolve.bridge.ensureReady.done",
            "ms=\(PlayProbe.ms(since: t0)) ready=\(isReady)"
        )
    }

    /// Drop waiters parked on a bridge that never became ready, and let the next play reload it.
    private func expireReadyWaiters(_ error: Error) {
        guard !isReady else { return }
        isPreparing = false
        let waiters = readyContinuations
        readyContinuations.removeAll()
        waiters.forEach { $0.resume(throwing: error) }
        webView?.stopLoading()
        webView = nil
    }

    /// User moved on. Release parked waiters without tearing down a bridge that may still load.
    private func cancelReadyWaiters() {
        guard !isReady else { return }
        let waiters = readyContinuations
        readyContinuations.removeAll()
        waiters.forEach { $0.resume(throwing: CancellationError()) }
    }

    /// The installed script changed. The next resolve reloads the bridge.
    func markBundleStale() {
        bundleStale = true
    }

    /// Drops a remembered muxed result so the next resolve goes back to the bridge.
    func dropCachedPlayback(videoId: String) {
        let id = CatalogURL.videoId(from: videoId) ?? videoId
        cachedMuxedPlayback[id] = nil
        if id != videoId {
            cachedMuxedPlayback[videoId] = nil
        }
    }

    private func rememberMuxed(_ playback: VideoPlayback) -> VideoPlayback {
        guard playback.formats.contains(where: \.isMuxed) else { return playback }
        let id = CatalogURL.videoId(from: playback.videoId) ?? playback.videoId
        cachedMuxedPlayback[id] = playback
        return playback
    }

    func resolvePlayback(videoId: String, preferLiveHLS: Bool = false) async throws -> VideoPlayback {
        reloadBridgeIfBundleReplaced()
        let id = CatalogURL.videoId(from: videoId) ?? videoId
        let trace = PlayProbe.newTraceId()
        let t0 = PlayProbe.now()
        let inflight = PlayProbe.markResolveEnter()
        PlayProbe.log(
            "resolve.start",
            videoId: id,
            trace: trace,
            "raw=\(videoId) preferLiveHLS=\(preferLiveHLS) inflight=\(inflight) \(PlayProbe.concurrencySnapshot())"
        )
        defer {
            let left = PlayProbe.markResolveLeave()
            PlayProbe.log(
                "resolve.end",
                videoId: id,
                trace: trace,
                "ms=\(PlayProbe.ms(since: t0)) inflightLeft=\(left)"
            )
        }
        if !preferLiveHLS, let cached = cachedMuxedPlayback[id], cached.formats.contains(where: \.isMuxed) {
            PlayProbe.log(
                "resolve.cache.hit",
                videoId: id,
                trace: trace,
                "formats=\(cached.formats.count)"
            )
            return cached
        }
        if preferLiveHLS {
            PlayProbe.log("resolve.live.preferFallback", videoId: id, trace: trace)
            do {
                let fallback = try await WatchPagePlayerFallback.extract(videoId: id)
                if fallback.hlsManifestURL != nil
                    || fallback.formats.contains(where: \.isMuxed)
                {
                    PlayProbe.log(
                        "resolve.live.fallback.ok",
                        videoId: fallback.videoId,
                        trace: trace,
                        "formats=\(fallback.formats.count) hls=\(fallback.hlsManifestURL != nil) ms=\(PlayProbe.ms(since: t0))"
                    )
                    return rememberMuxed(fallback)
                }
                PlayProbe.log(
                    "resolve.live.fallback.weak",
                    videoId: id,
                    trace: trace,
                    "no hls/muxed → try bridge"
                )
            } catch {
                PlayProbe.log(
                    "resolve.live.fallback.fail",
                    videoId: id,
                    trace: trace,
                    error.localizedDescription
                )
            }
        }
        #if DEBUG
        PlayProbe.log(
            "resolve.path.fast.skip",
            videoId: id,
            trace: trace,
            "debug uses the published resolver"
        )
        #else
        if !preferLiveHLS {
            let fastT0 = PlayProbe.now()
            PlayProbe.log("resolve.path.fast.try", videoId: id, trace: trace)
            if let fast = await WatchPagePlayerFallback.extractFast(videoId: id) {
                PlayProbe.log(
                    "resolve.fast.ok",
                    videoId: fast.videoId,
                    trace: trace,
                    "formats=\(fast.formats.count) ms=\(PlayProbe.ms(since: fastT0)) totalMs=\(PlayProbe.ms(since: t0))"
                )
                return rememberMuxed(fast)
            }
            PlayProbe.log(
                "resolve.path.fast.miss",
                videoId: id,
                trace: trace,
                "ms=\(PlayProbe.ms(since: fastT0)) → bridge"
            )
        }
        #endif
        do {
            let bridgeT0 = PlayProbe.now()
            PlayProbe.log("resolve.path.bridge.try", videoId: id, trace: trace)
            let result = try await resolvePlaybackViaBridge(videoId: videoId, trace: trace)
            PlayProbe.log(
                "resolve.bridge.ok",
                videoId: result.videoId,
                trace: trace,
                "formats=\(result.formats.count) hls=\(result.hlsManifestURL != nil) ms=\(PlayProbe.ms(since: bridgeT0)) totalMs=\(PlayProbe.ms(since: t0))"
            )
            // Live / HLS-only: bridge may still return empty muxed — fall through to player.
            if preferLiveHLS,
               result.hlsManifestURL == nil,
               !result.formats.contains(where: \.isMuxed)
            {
                PlayProbe.log("resolve.live.bridge.noHls", videoId: id, trace: trace, "try fallback")
                if let fallback = try? await WatchPagePlayerFallback.extract(videoId: id),
                   fallback.hlsManifestURL != nil || fallback.formats.contains(where: \.isMuxed)
                {
                    return rememberMuxed(fallback)
                }
            }
            return rememberMuxed(result)
        } catch is CancellationError {
            PlayProbe.log(
                "resolve.cancelled",
                videoId: id,
                trace: trace,
                "ms=\(PlayProbe.ms(since: t0))"
            )
            throw CancellationError()
        } catch {
            // The page keeps the visitor id, and the HTTP client keeps cookies.
            // Both survive this failure and make every later song fail the same way.
            await discardResolverSession()
            let isTimeout: Bool = {
                if case StreamResolverError.timeout = error { return true }
                let lower = error.localizedDescription.lowercased()
                return lower.contains("timed out") || lower.contains("timeout")
            }()
            PlayProbe.log(
                isTimeout ? "resolve.timeout" : "resolve.bridge.fail",
                videoId: id,
                trace: trace,
                "err=\(error.localizedDescription) ms=\(PlayProbe.ms(since: t0)) \(PlayProbe.concurrencySnapshot()) visitor=\(visitorData != nil) ready=\(isReady) locked=\(bridgeLocked) waiters=\(bridgeWaiters.count) pending=\(pendingResults.count)"
            )
            #if DEBUG
            PlayProbe.log(
                "resolve.debug.stop",
                videoId: id,
                trace: trace,
                "published resolver error is final: \(error.localizedDescription)"
            )
            #else
            if Self.shouldTryWatchPageFallback(error) || preferLiveHLS {
                PlayProbe.log("resolve.fallback.eligible", videoId: id, trace: trace)
                do {
                    let fallback = try await WatchPagePlayerFallback.extract(videoId: id)
                    PlayProbe.log(
                        "resolve.fallback.return",
                        videoId: fallback.videoId,
                        trace: trace,
                        "formats=\(fallback.formats.count) hls=\(fallback.hlsManifestURL != nil) ms=\(PlayProbe.ms(since: t0))"
                    )
                    return rememberMuxed(fallback)
                } catch {
                    PlayProbe.log(
                        "resolve.fallback.throw",
                        videoId: id,
                        trace: trace,
                        error.localizedDescription
                    )
                }
            } else {
                PlayProbe.log(
                    "resolve.fallback.skip",
                    videoId: id,
                    trace: trace,
                    "error not eligible timeout=\(isTimeout)"
                )
            }
            #endif
            throw error
        }
    }

    private static func shouldTryWatchPageFallback(_ error: Error) -> Bool {
        if Task.isCancelled { return false }
        if case StreamResolverError.timeout = error { return false }
        let cfg = ResolverRemoteConfigStore.current
        guard cfg.enableWatchPageFallback || cfg.enableAndroidPlayerFallback else { return false }
        let msg = error.localizedDescription.lowercased()
        if msg.contains("timed out") || msg.contains("timeout") { return false }
        return msg.contains("unplayable")
            || msg.contains("not available")
            || msg.contains("video unavailable")
            || msg.contains("unable to resolve playable stream")
            || msg.contains("no formats")
            || msg.contains("missing payload")
            || msg.contains("stream resolver not installed")
            || msg.contains("stream resolver fetch failed")
            || msg.contains("bundle")
            || msg.contains("login required")
            || msg.contains("login_required")
            || msg.contains("sign in to confirm")
            || msg.contains("confirm you're not a bot")
            || msg.contains("confirm you")
    }

    private func resolvePlaybackViaBridge(
        videoId: String,
        trace: String? = nil
    ) async throws -> VideoPlayback {
        let phaseT0 = PlayProbe.now()
        PlayProbe.log("resolve.bridge.ensureReady", videoId: videoId, trace: trace)
        try await ensureReady()
        PlayProbe.log(
            "resolve.bridge.ensureReady.elapsed",
            videoId: videoId,
            trace: trace,
            "ms=\(PlayProbe.ms(since: phaseT0))"
        )
        // Inject stored visitor (or refresh briefly) before JS InnerTube — avoids per-song
        // homepage fetch races and empty-visitor hangs inside the bridge.
        let visitorT0 = PlayProbe.now()
        await ensureVisitorData(trace: trace, videoId: videoId)
        PlayProbe.log(
            "resolve.bridge.visitor.elapsed",
            videoId: videoId,
            trace: trace,
            "ms=\(PlayProbe.ms(since: visitorT0)) hasVisitor=\(visitorData != nil)"
        )
        let lockT0 = PlayProbe.now()
        try await acquireBridgeLock(trace: trace, videoId: videoId)
        defer { releaseBridgeLock(trace: trace, videoId: videoId) }
        PlayProbe.log(
            "resolve.bridge.lock.acquired",
            videoId: videoId,
            trace: trace,
            "waitMs=\(PlayProbe.ms(since: lockT0)) waitersLeft=\(bridgeWaiters.count)"
        )
        PlayProbe.log("resolve.bridge.ready", videoId: videoId, trace: trace)
        // Always resolve via canonical watch URL (Shorts URLs → /watch?v=…).
        let id = CatalogURL.videoId(from: videoId) ?? videoId
        let watchURL = CatalogURL.canonicalWatchURL(CatalogURL.watchURL(videoId: id))
        PlayProbe.log("resolve.normalize", videoId: id, trace: trace, "url=\(watchURL)")
        let uid = UUID().uuidString
        let envelope: [String: Any] = [
            "uid": uid,
            "event": 0,
            "source": 0,
            "data": ["url": watchURL],
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: envelope)
        guard let payloadString = String(data: payloadData, encoding: .utf8) else {
            throw StreamResolverError.invalidResponse("encode failed")
        }

        do {
            let invokeT0 = PlayProbe.now()
            let bridgeInflight = PlayProbe.markBridgeInvokeEnter()
            probeActiveInvokeUID = uid
            probeActiveInvokeVideoId = id
            probeActiveInvokeStartedAt = invokeT0
            PlayProbe.log(
                "resolve.bridge.invoke",
                videoId: id,
                trace: trace,
                "uid=\(uid) timeoutSec=\(Int(invokeTimeoutSeconds)) bridgeInflight=\(bridgeInflight) \(PlayProbe.concurrencySnapshot())"
            )
            defer {
                if probeActiveInvokeUID == uid {
                    probeActiveInvokeUID = nil
                    probeActiveInvokeVideoId = nil
                    probeActiveInvokeStartedAt = nil
                }
                PlayProbe.markBridgeInvokeLeave()
            }
            let response: [String: Any] = try await withThrowingTaskGroup(of: [String: Any].self) { group in
                group.addTask { @MainActor in
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                            self.pendingResults[uid] = cont
                            let quoted = Self.jsonQuoted(payloadString)
                            // The seeded bundle exposes `window.extractor`; newer pages use `window.resolver`.
                            let script =
                                "(function(){try{var bridge=window.resolver||window.extractor;" +
                                "if(!bridge||typeof bridge.postMessageToJSBridge!=='function'){throw new Error('stream resolver not installed');}" +
                                "return bridge.postMessageToJSBridge(\(quoted));}" +
                                "catch(e){var native=window.AndroidBridge;" +
                                "var report=native&&(native.onResolverError||native.onExtractorError);" +
                                "if(report){report(String(e));}}})()"
                            self.webView?.evaluateJavaScript(script, completionHandler: nil)
                        }
                    } onCancel: {
                        Task { @MainActor in
                            if let cont = self.pendingResults.removeValue(forKey: uid) {
                                cont.resume(throwing: CancellationError())
                            }
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.invokeTimeoutSeconds * 1_000_000_000))
                    throw StreamResolverError.timeout
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            let dataKeys = (response["data"] as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "-"
            PlayProbe.log(
                "resolve.bridge.response",
                videoId: id,
                trace: trace,
                "uid=\(uid) dataKeys=\(dataKeys) invokeMs=\(PlayProbe.ms(since: invokeT0))"
            )
            return try ResolveResultMapper.map(envelope: response, fallbackVideoId: id)
        } catch {
            if let cont = pendingResults.removeValue(forKey: uid) {
                cont.resume(throwing: error)
            }
            let isTimeout: Bool = {
                if case StreamResolverError.timeout = error { return true }
                let lower = error.localizedDescription.lowercased()
                return lower.contains("timed out") || lower.contains("timeout")
            }()
            let invokeMs = probeActiveInvokeStartedAt.map { PlayProbe.ms(since: $0) } ?? -1
            PlayProbe.log(
                isTimeout ? "resolve.bridge.invoke.timeout" : "resolve.bridge.invoke.fail",
                videoId: id,
                trace: trace,
                "uid=\(uid) err=\(error.localizedDescription) invokeMs=\(invokeMs) timeoutSec=\(Int(invokeTimeoutSeconds)) pending=\(pendingResults.count) \(PlayProbe.concurrencySnapshot())"
            )
            throw error
        }
    }

    private func acquireBridgeLock(trace: String? = nil, videoId: String? = nil) async throws {
        if !bridgeLocked {
            bridgeLocked = true
            PlayProbe.log(
                "resolve.bridge.lock.free",
                videoId: videoId,
                trace: trace,
                "waiters=\(bridgeWaiters.count)"
            )
            return
        }
        let waitT0 = PlayProbe.now()
        PlayProbe.log(
            "resolve.bridge.wait",
            videoId: videoId,
            trace: trace,
            "queueDepth=\(bridgeWaiters.count) activeUid=\(probeActiveInvokeUID ?? "-") activeId=\(probeActiveInvokeVideoId ?? "-")"
        )
        let waiterId = UUID()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            bridgeWaiters.append(BridgeWaiter(id: waiterId, cont: cont))
            let timeoutNs = UInt64(self.invokeTimeoutSeconds * 1_000_000_000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                self?.expireBridgeWaiter(waiterId, videoId: videoId, trace: trace)
            }
        }
        PlayProbe.log(
            "resolve.bridge.wait.done",
            videoId: videoId,
            trace: trace,
            "waitMs=\(PlayProbe.ms(since: waitT0))"
        )
    }

    /// A waiter whose holder never released the lock must fail, or the next song spins forever.
    private func expireBridgeWaiter(_ id: UUID, videoId: String?, trace: String?) {
        guard let index = bridgeWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = bridgeWaiters.remove(at: index)
        PlayProbe.log(
            "resolve.bridge.wait.timeout",
            videoId: videoId,
            trace: trace,
            "waitersLeft=\(bridgeWaiters.count)"
        )
        waiter.cont.resume(throwing: StreamResolverError.timeout)
    }

    private func releaseBridgeLock(trace: String? = nil, videoId: String? = nil) {
        if !bridgeWaiters.isEmpty {
            let next = bridgeWaiters.removeFirst()
            PlayProbe.log(
                "resolve.bridge.lock.handoff",
                videoId: videoId,
                trace: trace,
                "waitersLeft=\(bridgeWaiters.count)"
            )
            next.cont.resume()
        } else {
            bridgeLocked = false
            PlayProbe.log(
                "resolve.bridge.lock.release",
                videoId: videoId,
                trace: trace
            )
        }
    }

    // MARK: - WKScriptMessageHandler

    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let body = message.body as? [String: Any]
        let method = body?["method"] as? String
        Task { @MainActor in
            guard message.webView == nil || message.webView === self.webView else {
                PlayProbe.log("resolve.bridge.msg.drop", "staleWebView")
                return
            }
            guard let body, let method else {
                PlayProbe.log("resolve.bridge.msg.drop", "type=\(type(of: message.body))")
                return
            }
            PlayProbe.log("resolve.bridge.msg", "method=\(method)")
            switch method {
            case RemoteContract.onReady, RemoteContract.onReadyLegacy:
                self.markReady()
            case RemoteContract.onError, RemoteContract.onErrorLegacy:
                let msg = body["message"] as? String ?? "stream resolver error"
                self.markFailed(msg)
            case "requestWithCallback":
                await self.handleHTTPRequest(body)
            case "sendMessageToNative":
                self.handleSendMessage(body["message"] as? String ?? "")
            case "queryUserInfo":
                await self.completeSimpleCallback(
                    callbackId: body["callbackId"] as? String ?? "",
                    value: "{}"
                )
            case "queryFIRRemoteConfigThen":
                await self.completeSimpleCallback(
                    callbackId: body["callbackId"] as? String ?? "",
                    value: ""
                )
            case "probeLog":
                let kind = body["kind"] as? String ?? "js"
                let text = body["message"] as? String ?? ""
                PlayProbe.log("resolve.bridge.\(kind)", text)
            default:
                PlayProbe.log("resolve.bridge.msg.unknown", method)
            }
        }
    }

    // MARK: - Private

    private func reloadBridgeIfBundleReplaced() {
        guard bundleStale else { return }
        guard !isPreparing, !bridgeLocked else { return }
        bundleStale = false
        isReady = false
        webView?.stopLoading()
        webView = nil
        cachedMuxedPlayback.removeAll()
        PlayProbe.log("resolver.bundle.reload", "bridge dropped for newer script")
    }

    /// Forget the bridge and the HTTP session so the next song starts like a fresh launch.
    private func discardResolverSession() async {
        bridgeGeneration += 1
        isReady = false
        isPreparing = false
        visitorData = nil
        visitorFetchedAt = nil
        if let view = webView {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "AndroidBridge")
            view.navigationDelegate = nil
            view.stopLoading()
        }
        webView = nil
        PlayProbe.log("resolve.session.discard", "generation=\(bridgeGeneration)")
        await CatalogHTTPClient.shared.resetSession()
    }

    private func prepareWebViewFromBundle() async throws {
        let generation = bridgeGeneration
        PlayProbe.log("resolver.bundle.ensure")
        let dir: URL
        do {
            dir = try await ResolverBundleStore.shared.ensureBundle()
        } catch {
            PlayProbe.log("resolver.bundle.fail", error.localizedDescription)
            throw StreamResolverError.bundleUnavailable(error.localizedDescription)
        }
        let bridgeURL = dir.appendingPathComponent("bridge-ios.html")
        let jsURL = dir.appendingPathComponent(RemoteContract.scriptFile)
        guard FileManager.default.fileExists(atPath: bridgeURL.path),
              FileManager.default.fileExists(atPath: jsURL.path)
        else {
            throw StreamResolverError.missingBridgeAsset
        }
        PlayProbe.log("resolver.bundle.ready", "dir=\(dir.lastPathComponent)")

        let config = WKWebViewConfiguration()
        config.preferences.javaScriptEnabled = true
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.probeConsoleScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        config.userContentController.add(self, name: "AndroidBridge")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isHidden = true
        view.navigationDelegate = self
        guard generation == bridgeGeneration else { return }
        webView = view
        let navigation = view.loadFileURL(bridgeURL, allowingReadAccessTo: dir)
        PlayProbe.log(
            "resolve.bridge.load",
            "nav=\(navigation != nil) inWindow=\(view.window != nil) file=\(bridgeURL.lastPathComponent)"
        )
    }

    /// Posts page errors back to the native probe. Does not change resolver decisions.
    private static let probeConsoleScript = """
    (function(){
      function post(kind, text){
        try {
          window.webkit.messageHandlers.AndroidBridge.postMessage({
            method:'probeLog',
            kind:kind,
            message:String(text).slice(0,400)
          });
        } catch (e) {}
      }
      window.addEventListener('error', function(ev){
        post('js.error', (ev.message||'error') + ' @' + (ev.filename||'') + ':' + (ev.lineno||0));
      });
      window.addEventListener('unhandledrejection', function(ev){
        var reason = ev.reason;
        var text = reason && reason.message ? reason.message : String(reason);
        post('js.reject', text);
      });
    })();
    """

    private func injectResolverConfig() async {
        guard let webView else { return }
        let cfg = ResolverRemoteConfigStore.current
        guard let data = try? JSONEncoder().encode(cfg),
              let json = String(data: data, encoding: .utf8)
        else { return }
        _ = try? await webView.evaluateJavaScript("\(RemoteContract.configGlobal) = \(json);")
    }

    private func markReady() {
        guard webView != nil else {
            PlayProbe.log("resolve.bridge.ready.mark", "ignored webView=nil")
            return
        }
        PlayProbe.log("resolve.bridge.ready.mark", "waiters=\(readyContinuations.count)")
        isReady = true
        isPreparing = false
        let waiters = readyContinuations
        readyContinuations.removeAll()
        waiters.forEach { $0.resume() }
        Task {
            await injectResolverConfig()
            await refreshVisitorData()
        }
    }

    private func markFailed(_ message: String) {
        PlayProbe.log(
            "resolve.bridge.fail.mark",
            "waiters=\(readyContinuations.count) pending=\(pendingResults.count) \(message)"
        )
        isPreparing = false
        let error = StreamResolverError.resolveFailed(message)
        let waiters = readyContinuations
        readyContinuations.removeAll()
        waiters.forEach { $0.resume(throwing: error) }
        for (_, cont) in pendingResults {
            cont.resume(throwing: error)
        }
        pendingResults.removeAll()
    }

    private func handleSendMessage(_ messageJson: String) {
        guard let data = messageJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = obj["uid"] as? String,
              let cont = pendingResults.removeValue(forKey: uid)
        else {
            PlayProbe.log(
                "resolve.bridge.message.drop",
                "activeUid=\(probeActiveInvokeUID ?? "-") pending=\(pendingResults.count) bytes=\(messageJson.utf8.count)"
            )
            return
        }
        let invokeMs = probeActiveInvokeStartedAt.map { PlayProbe.ms(since: $0) } ?? -1
        PlayProbe.log(
            "resolve.bridge.message",
            videoId: probeActiveInvokeVideoId,
            "uid=\(uid) invokeMs=\(invokeMs) pendingLeft=\(pendingResults.count)"
        )
        cont.resume(returning: obj)
    }

    private func handleHTTPRequest(_ body: [String: Any]) async {
        let callbackId = body["callbackId"] as? String ?? ""
        let url = body["url"] as? String ?? ""
        let method = body["httpMethod"] as? String ?? "GET"
        let headersJson = body["headers"] as? String ?? "{}"
        let requestBody = body["body"] as? String ?? ""
        let headers = Self.parseHeaders(headersJson)

        let shortURL = url.count > 120 ? String(url.prefix(120)) + "…" : url
        let kind = PlayProbe.httpKind(url: url)
        let httpInflight = PlayProbe.markHTTPEnter()
        let t0 = PlayProbe.now()
        PlayProbe.log(
            "resolve.http.req",
            videoId: probeActiveInvokeVideoId,
            "\(method) kind=\(kind) \(shortURL) cb=\(callbackId.prefix(8)) activeUid=\(probeActiveInvokeUID ?? "-") httpInflight=\(httpInflight) \(PlayProbe.concurrencySnapshot())"
        )

        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: method,
            headers: headers,
            body: requestBody.isEmpty ? nil : requestBody
        )
        PlayProbe.markHTTPLeave()
        PlayProbe.log(
            "resolve.http.res",
            videoId: probeActiveInvokeVideoId,
            "ok=\(result.success) code=\(result.errCode) bytes=\(result.body.utf8.count) ms=\(PlayProbe.ms(since: t0)) kind=\(kind) err=\(result.errMsg) activeUid=\(probeActiveInvokeUID ?? "-")"
        )
        await completeHTTPCallback(callbackId: callbackId, result: result)
    }

    private func completeSimpleCallback(callbackId: String, value: String) async {
        await completeHTTPCallback(
            callbackId: callbackId,
            result: HttpStringResult(success: true, body: value, errCode: 0, errMsg: "")
        )
    }

    private func completeHTTPCallback(callbackId: String, result: HttpStringResult) async {
        guard let webView else {
            PlayProbe.log("resolve.http.callback.skip", "cb=\(callbackId.prefix(8)) reason=noWebView")
            return
        }
        // WKWebView cannot sync-return like Android JavascriptInterface; bridge-ios.html
        // reads window.__requestResults[id]. Large player JSON must be chunked — a single
        // callAsyncJavaScript argument often fails and left music=null with success:true.
        let callbackT0 = PlayProbe.now()
        PlayProbe.log(
            "resolve.http.deposit",
            "cb=\(callbackId.prefix(8)) bytes=\(result.body.utf8.count)"
        )
        let ok = await depositHTTPBody(callbackId: callbackId, body: result.body)
        let success = result.success && ok
        let errCode = ok ? result.errCode : -1
        let errMsg = ok ? result.errMsg : "Failed to deposit HTTP body into JS bridge"
        let script =
            "window.AndroidBridge_invokeCallback(" +
            "\(Self.jsonQuoted(callbackId)),\(success ? "true" : "false"),null," +
            "\(errCode),\(Self.jsonQuoted(errMsg)));"
        do {
            _ = try await webView.evaluateJavaScript(script)
            PlayProbe.log(
                "resolve.http.callback",
                "cb=\(callbackId.prefix(8)) ok=\(success) ms=\(PlayProbe.ms(since: callbackT0))"
            )
        } catch {
            PlayProbe.log(
                "resolve.http.callback.fail",
                "cb=\(callbackId.prefix(8)) \(error.localizedDescription)"
            )
            webView.evaluateJavaScript(
                "window.AndroidBridge_invokeCallback(\(Self.jsonQuoted(callbackId)),false,null,-1,\(Self.jsonQuoted(error.localizedDescription)));",
                completionHandler: nil
            )
        }
    }

    /// Splits large responses into JSON-safe chunks and assigns `window.__requestResults[id]`.
    private func depositHTTPBody(callbackId: String, body: String) async -> Bool {
        guard let webView else { return false }
        let idLit = Self.jsonQuoted(callbackId)
        do {
            _ = try await webView.evaluateJavaScript("window.__requestResults[\(idLit)]='';")
            // Keep chunks small enough for evaluateJavaScript / JSON escaping.
            let chunkSize = 80_000
            var start = body.startIndex
            while start < body.endIndex {
                let end = body.index(start, offsetBy: chunkSize, limitedBy: body.endIndex) ?? body.endIndex
                let chunk = String(body[start..<end])
                let script = "window.__requestResults[\(idLit)]+=\(Self.jsonQuoted(chunk));"
                _ = try await webView.evaluateJavaScript(script)
                start = end
            }
            return true
        } catch {
            PlayProbe.log(
                "resolve.http.deposit.fail",
                "cb=\(callbackId.prefix(8)) \(error.localizedDescription)"
            )
            return false
        }
    }

    private func ensureVisitorData(trace: String? = nil, videoId: String? = nil) async {
        if let visitorData,
           let visitorFetchedAt,
           Date().timeIntervalSince(visitorFetchedAt) < visitorTTL
        {
            let age = Int(Date().timeIntervalSince(visitorFetchedAt))
            PlayProbe.log(
                "resolve.visitor.store",
                videoId: videoId,
                trace: trace,
                "ageSec=\(age) ttlSec=\(Int(visitorTTL))"
            )
            await setVisitorData(visitorData)
            return
        }
        PlayProbe.log(
            "resolve.visitor.refresh",
            videoId: videoId,
            trace: trace,
            "deadlineSec=\(Int(visitorRefreshDeadlineSeconds))"
        )
        let t0 = PlayProbe.now()
        await withTaskGroup(of: Void.self) { group in
            let deadline = visitorRefreshDeadlineSeconds
            group.addTask { @MainActor in
                await self.refreshVisitorData()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
        }
        PlayProbe.log(
            "resolve.visitor.done",
            videoId: videoId,
            trace: trace,
            "ms=\(PlayProbe.ms(since: t0)) hasVisitor=\(visitorData != nil)"
        )
    }

    private func refreshVisitorData() async {
        if let visitorData,
           let visitorFetchedAt,
           Date().timeIntervalSince(visitorFetchedAt) < visitorTTL
        {
            await setVisitorData(visitorData)
            return
        }
        let t0 = PlayProbe.now()
        let result = await CatalogHTTPClient.shared.request(
            url: "\(CatalogConstants.baseURL)/",
            method: "GET",
            headers: [:],
            body: nil,
            timeout: visitorRefreshDeadlineSeconds
        )
        guard result.success else {
            PlayProbe.log(
                "resolve.visitor.http.fail",
                "ms=\(PlayProbe.ms(since: t0)) code=\(result.errCode) err=\(result.errMsg)"
            )
            return
        }
        let pattern = #"VISITOR_DATA":"([^"]+)""#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: result.body, range: NSRange(result.body.startIndex..., in: result.body)),
           let range = Range(match.range(at: 1), in: result.body)
        {
            let value = String(result.body[range])
            visitorData = value
            visitorFetchedAt = Date()
            PlayProbe.log(
                "resolve.visitor.http.ok",
                "ms=\(PlayProbe.ms(since: t0)) bytes=\(result.body.utf8.count)"
            )
            await setVisitorData(value)
        } else {
            PlayProbe.log(
                "resolve.visitor.parse.miss",
                "ms=\(PlayProbe.ms(since: t0)) bytes=\(result.body.utf8.count)"
            )
        }
    }

    private func setVisitorData(_ value: String) async {
        guard let webView else { return }
        _ = try? await webView.callAsyncJavaScript(
            "window.__visitorData = value; return true;",
            arguments: ["value": value],
            contentWorld: .page
        )
    }

    private static func parseHeaders(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            out[k] = "\(v)"
        }
        return out
    }

    private static func jsonQuoted(_ string: String) -> String {
        // JSONSerialization rejects String as a top-level object; encode via array and unwrap.
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2
        else {
            return "\"\""
        }
        return String(wrapped.dropFirst().dropLast())
    }
}

extension StreamResolver: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.logBridgeNav("start")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.logBridgeNav("finish")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.logBridgeNav("fail", error: error)
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        Task { @MainActor in
            self.logBridgeNav("failProvisional", error: error)
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.logBridgeNav("processDead")
        }
    }

    private func logBridgeNav(_ stage: String, error: Error? = nil) {
        let url = webView?.url?.lastPathComponent ?? "-"
        let ns = error as NSError?
        let err = ns.map { "\($0.domain)/\($0.code) \($0.localizedDescription)" } ?? ""
        PlayProbe.log(
            "resolve.bridge.nav.\(stage)",
            "url=\(url) inWindow=\(webView?.window != nil) ready=\(isReady) \(err)"
        )
    }
}
