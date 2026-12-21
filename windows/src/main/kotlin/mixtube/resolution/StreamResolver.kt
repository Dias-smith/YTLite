package mixtube.resolution

import com.microsoft.playwright.Browser
import com.microsoft.playwright.BrowserType
import com.microsoft.playwright.Page
import com.microsoft.playwright.Playwright
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mixtube.AppConfig
import mixtube.model.ResolvedPlayback
import mixtube.model.StreamFormat
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit

class StreamResolver(
    private val bundleStore: ResolverBundleStore,
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()
    private val lock = Any()
    private var playwright: Playwright? = null
    private var browser: Browser? = null
    private var page: Page? = null
    private val cache = mutableMapOf<String, ResolvedPlayback>()

    fun resolve(videoId: String): ResolvedPlayback {
        cache[videoId]?.let { return it }
        synchronized(lock) {
            cache[videoId]?.let { return it }
            ensurePage()
            val page = page ?: error("解析页面未就绪")
            injectVisitor(page)
            pump(page, 500)
            val uid = UUID.randomUUID().toString()
            val watch = "${AppConfig.hostWWW}/watch?v=$videoId"
            val envelope = """{"uid":"$uid","event":0,"source":0,"data":{"url":"$watch"}}"""
            page.evaluate("() => { window.__resolveResult = null; }")
            page.evaluate(
                """payload => {
                    const bridge = window.resolver || window.extractor;
                    if (!bridge || typeof bridge.postMessageToJSBridge !== 'function') {
                      throw new Error('stream resolver not installed');
                    }
                    bridge.postMessageToJSBridge(payload);
                }""",
                envelope,
            )
            val deadline = System.currentTimeMillis() + 25_000
            var resultJson: String? = null
            while (System.currentTimeMillis() < deadline) {
                pump(page, 50)
                val value = page.evaluate("() => window.__resolveResult")
                if (value != null && value.toString().isNotBlank() && value.toString() != "null") {
                    resultJson = value.toString()
                    break
                }
                Thread.sleep(40)
            }
            val raw = resultJson ?: error("解析超时")
            val mapped = mapResult(raw, videoId)
            if (mapped.formats.any { it.isMuxed }) cache[videoId] = mapped
            return mapped
        }
    }

    fun selectPlaybackUrl(playback: ResolvedPlayback, localFile: File?): Pair<String, Boolean> {
        if (localFile != null && localFile.isFile) return localFile.toURI().toString() to true
        for (itag in AppConfig.preferredVideoItags) {
            val hit = playback.formats.firstOrNull { it.itag == itag && it.isMuxed }
            if (hit != null) return hit.url to false
        }
        playback.formats.filter { it.isMuxed }.maxByOrNull { it.height }?.let { return it.url to false }
        playback.hlsManifestURL?.let { return it to false }
        error("没有可播放的合流地址")
    }

    fun preferredDownloadFormat(playback: ResolvedPlayback): StreamFormat? {
        return playback.formats.firstOrNull { it.itag == 18 && it.isMuxed }
            ?: playback.formats.filter { it.isMuxed }.minByOrNull { it.height }
    }

    private fun ensurePage() {
        if (page != null) return
        val dir = bundleStore.ensureBundle()
        val bridge = File(dir, "bridge-desktop.html")
        val resource = javaClass.classLoader.getResourceAsStream("bridge-desktop.html")
            ?: error("缺少 bridge-desktop.html")
        resource.use { input -> bridge.outputStream().use { input.copyTo(it) } }
        if (!File(dir, "resolution.js").isFile) error("缺少 resolution.js")
        val pw = Playwright.create(
            Playwright.CreateOptions().setEnv(mapOf("PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD" to "1")),
        )
        val launched = pw.chromium().launch(
            BrowserType.LaunchOptions()
                .setHeadless(true)
                .setExecutablePath(systemBrowser().toPath()),
        )
        val created = launched.newContext().newPage()
        created.navigate(bridge.toURI().toString())
        val deadline = System.currentTimeMillis() + 20_000
        while (System.currentTimeMillis() < deadline) {
            pump(created, 50)
            val ready = created.evaluate("() => window.__resolverReady === true")
            val err = created.evaluate("() => window.__resolverError || ''")?.toString().orEmpty()
            if (err.isNotBlank() && err != "null") error(err)
            if (ready == true) break
            Thread.sleep(40)
        }
        val ready = created.evaluate("() => window.__resolverReady === true")
        if (ready != true) error("解析组件没有就绪")
        created.evaluate(
            "cfg => { window.__resolverConfig = JSON.parse(cfg); }",
            bundleStore.remoteConfigJson(),
        )
        playwright = pw
        browser = launched
        page = created
    }

    private fun systemBrowser(): File {
        val candidates = mutableListOf<File>()
        if (AppConfig.isWindows) {
            val roots = listOfNotNull(
                System.getenv("ProgramFiles(x86)"),
                System.getenv("ProgramFiles"),
                System.getenv("LOCALAPPDATA"),
            )
            for (root in roots) {
                candidates += File(root, "Microsoft\\Edge\\Application\\msedge.exe")
            }
            for (root in roots) {
                candidates += File(root, "Google\\Chrome\\Application\\chrome.exe")
            }
        } else {
            val home = System.getProperty("user.home")
            candidates += File("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
            candidates += File(home, "Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
            candidates += File("/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge")
            candidates += File("/Applications/Chromium.app/Contents/MacOS/Chromium")
        }
        return candidates.firstOrNull { it.isFile }
            ?: error("需要本机已安装 Microsoft Edge 或 Google Chrome，程序不会下载 Chromium")
    }

    private fun pump(page: Page, waitMs: Long) {
        val raw = page.evaluate(
            """() => {
                const q = window.__pendingHttp || [];
                window.__pendingHttp = [];
                return JSON.stringify(q);
            }""",
        )?.toString().orEmpty()
        if (raw.isBlank() || raw == "[]" || raw == "null") {
            if (waitMs > 0) Thread.sleep(waitMs.coerceAtMost(20))
            return
        }
        val items = json.parseToJsonElement(raw).jsonArray
        for (itemEl in items) {
            val item = itemEl.jsonObject
            val callbackId = item.str("callbackId").orEmpty()
            val result = performHttp(
                url = item.str("url").orEmpty(),
                method = item.str("httpMethod") ?: "GET",
                headersJson = item.str("headers") ?: "{}",
                body = item.str("body").orEmpty(),
            )
            deposit(page, callbackId, result.body)
            page.evaluate(
                """([id, success, code, msg]) => {
                    window.AndroidBridge_invokeCallback(id, success, null, code, msg);
                }""",
                listOf(callbackId, result.success, result.code, result.error),
            )
        }
    }

    private fun deposit(page: Page, callbackId: String, body: String) {
        page.evaluate("id => { window.__requestResults[id] = ''; }", callbackId)
        val chunk = 80_000
        var start = 0
        while (start < body.length) {
            val end = minOf(body.length, start + chunk)
            page.evaluate(
                "([id, chunk]) => { window.__requestResults[id] += chunk; }",
                listOf(callbackId, body.substring(start, end)),
            )
            start = end
        }
    }

    private fun injectVisitor(page: Page) {
        val html = performHttp(AppConfig.referer, "GET", "{}", "").body
        val match = Regex("""VISITOR_DATA":"([^"]+)"""").find(html) ?: return
        page.evaluate("value => { window.__visitorData = value; }", match.groupValues[1])
    }

    private data class HttpResult(val success: Boolean, val body: String, val code: Int, val error: String)

    private fun performHttp(url: String, method: String, headersJson: String, body: String): HttpResult {
        return try {
            val builder = Request.Builder().url(url)
            val headers = runCatching { json.parseToJsonElement(headersJson) }.getOrNull()
            if (headers is JsonObject) {
                headers.forEach { (key, value) ->
                    val text = (value as? JsonPrimitive)?.contentOrNull ?: return@forEach
                    // OkHttp only inflates gzip when it owns Accept-Encoding.
                    if (key.isBlank() || key.equals("Accept-Encoding", ignoreCase = true)) return@forEach
                    builder.header(key, text)
                }
            }
            if (builder.build().header("User-Agent") == null) {
                builder.header("User-Agent", AppConfig.userAgent)
            }
            val upper = method.uppercase()
            if (upper == "GET" || upper == "HEAD") {
                builder.method(upper, null)
            } else {
                builder.method(upper, body.toRequestBody("application/json".toMediaType()))
            }
            http.newCall(builder.build()).execute().use { response ->
                var text = response.body?.string().orEmpty()
                text = stripJsonPrefix(text)
                HttpResult(response.isSuccessful, text, response.code, if (response.isSuccessful) "" else "HTTP ${response.code}")
            }
        } catch (e: Exception) {
            HttpResult(false, "", -1, e.message ?: "request failed")
        }
    }

    private fun stripJsonPrefix(text: String): String {
        val trimmed = text.trim()
        if (trimmed.startsWith(")]}'")) {
            val idx = trimmed.indexOf('\n')
            return if (idx >= 0) trimmed.substring(idx + 1) else trimmed.drop(4)
        }
        return text
    }

    private fun mapResult(raw: String, fallbackVideoId: String): ResolvedPlayback {
        val envelope = json.parseToJsonElement(raw).jsonObject
        val data = envelope["data"] as? JsonObject ?: error("解析结果缺少 data")
        val payload = data["data"] as? JsonObject
            ?: error(data.str("errorMsg") ?: data.str("errorMSG") ?: "解析结果缺少 payload")
        val music = payload["music"] as? JsonObject
            ?: error(payload.str("errMsg") ?: payload.str("errorMsg") ?: data.str("errorMsg") ?: "无法解析播放地址")
        val formats = mutableListOf<StreamFormat>()
        var hls: String? = null
        val rawFormats = music["formats"] as? JsonArray ?: JsonArray(emptyList())
        for (itemEl in rawFormats) {
            val item = itemEl as? JsonObject ?: continue
            val url = item.str("url") ?: continue
            if (url.contains(".m3u8")) {
                if (hls == null) hls = url
                continue
            }
            formats += StreamFormat(
                itag = item.int("itag") ?: 0,
                url = url,
                mimeType = item.str("type") ?: item.str("mimeType").orEmpty(),
                width = item.int("width") ?: 0,
                height = item.int("height") ?: 0,
                acodec = item.str("acodec").orEmpty(),
                vcodec = item.str("vcodec").orEmpty(),
            )
        }
        if (hls == null) hls = music.str("hlsManifestUrl") ?: payload.str("hlsManifestUrl")
        if (formats.isEmpty() && hls == null) error("没有可用的播放格式")
        val videoId = music.str("videoId") ?: fallbackVideoId
        return ResolvedPlayback(
            videoId = videoId,
            title = music.str("title") ?: videoId,
            channelName = music.str("uploader") ?: music.str("channel").orEmpty(),
            durationSeconds = music.int("duration") ?: 0,
            formats = formats,
            hlsManifestURL = hls,
            thumbnailURL = "https://i.ytimg.com/vi/$videoId/hqdefault.jpg",
        )
    }

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() && it != "null" }

    private fun JsonObject.int(key: String): Int? {
        val p = this[key] as? JsonPrimitive ?: return null
        return p.intOrNull ?: p.contentOrNull?.toIntOrNull()
    }
}
