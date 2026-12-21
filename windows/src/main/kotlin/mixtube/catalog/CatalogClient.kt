package mixtube.catalog

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import mixtube.AppConfig
import mixtube.model.VideoItem
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.util.concurrent.TimeUnit

class CatalogClient(
    private val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .build(),
) {
    private val json = Json { ignoreUnknownKeys = true }

    fun searchVideos(query: String, hl: String, gl: String): List<VideoItem> {
        val body = buildJsonObject {
            put("context", clientContext(hl, gl))
            put("query", query)
            put("params", "EgIQAQ%3D%3D")
        }
        val payload = post(
            url = "${AppConfig.hostWWW}/youtubei/v1/search?key=${AppConfig.apiKey}",
            body = body.toString(),
        )
        return parseVideos(payload)
    }

    fun browseHome(hl: String, gl: String): List<VideoItem> {
        val body = buildJsonObject {
            put("context", clientContext(hl, gl))
            put("browseId", "FEwhat_to_watch")
        }
        val payload = post(
            url = "${AppConfig.hostWWW}/youtubei/v1/browse?key=${AppConfig.apiKey}",
            body = body.toString(),
        )
        val videos = parseVideos(payload)
        if (videos.isNotEmpty()) return videos
        return searchVideos(homeQuery("music", hl, gl), hl, gl)
    }

    fun homeQuery(chipId: String, hl: String, gl: String): String {
        val lang = hl.lowercase()
        val region = gl.uppercase()
        if (lang.startsWith("zh")) {
            return when (chipId) {
                "live" -> if (region == "TW") "台灣 直播" else if (region == "HK") "香港 直播" else "直播"
                "news" -> if (region == "TW") "台灣新聞" else if (region == "HK") "香港新聞" else "新闻"
                "gaming" -> if (region == "TW") "台灣 遊戲" else if (region == "HK") "香港遊戲" else "游戏"
                "podcasts" -> if (region == "CN") "播客" else "podcast"
                else -> "音乐"
            }
        }
        return when (chipId) {
            "live" -> "live"
            "news" -> "news"
            "gaming" -> "gaming"
            "podcasts" -> "podcast"
            else -> "music"
        }
    }

    private fun clientContext(hl: String, gl: String) = buildJsonObject {
        put(
            "client",
            buildJsonObject {
                put("clientName", AppConfig.webClientName)
                put("clientVersion", AppConfig.webClientVersion)
                put("hl", hl)
                put("gl", gl)
            },
        )
    }

    private fun post(url: String, body: String): JsonElement {
        val request = Request.Builder()
            .url(url)
            .post(body.toRequestBody("application/json".toMediaType()))
            .header("User-Agent", AppConfig.userAgent)
            .header("Content-Type", "application/json")
            .header("X-YouTube-Client-Name", AppConfig.webClientNameHeader)
            .header("X-YouTube-Client-Version", AppConfig.webClientVersion)
            .header("Origin", AppConfig.hostWWW)
            .header("Referer", AppConfig.referer)
            .build()
        http.newCall(request).execute().use { response ->
            val text = response.body?.string().orEmpty()
            if (!response.isSuccessful) {
                error("catalog HTTP ${response.code}")
            }
            return json.parseToJsonElement(text)
        }
    }

    fun parseVideos(root: JsonElement): List<VideoItem> {
        val out = LinkedHashMap<String, VideoItem>()
        walk(root) { obj ->
            val item = extractVideo(obj) ?: return@walk
            out.putIfAbsent(item.videoId, item)
        }
        return out.values.toList()
    }

    private fun extractVideo(node: JsonObject): VideoItem? {
        val renderer = node.obj("videoRenderer")
            ?: node.obj("gridVideoRenderer")
            ?: node.obj("compactVideoRenderer")
            ?: node.obj("playlistVideoRenderer")
            ?: return null
        val videoId = renderer.str("videoId") ?: return null
        val title = textOf(renderer["title"]) ?: videoId
        val channel = textOf(renderer["ownerText"])
            ?: textOf(renderer["shortBylineText"])
            ?: textOf(renderer["longBylineText"])
            ?: ""
        val thumb = pickThumb(renderer.obj("thumbnail"))
            ?: "https://i.ytimg.com/vi/$videoId/hqdefault.jpg"
        return VideoItem(
            videoId = videoId,
            title = title,
            channelName = channel,
            thumbnailURL = thumb,
            durationText = textOf(renderer["lengthText"]),
            viewCountText = textOf(renderer["shortViewCountText"]) ?: textOf(renderer["viewCountText"]),
            isLive = textOf(renderer["lengthText"]).isNullOrBlank() &&
                renderer.toString().contains("LIVE"),
        )
    }

    private fun walk(element: JsonElement, visit: (JsonObject) -> Unit) {
        when (element) {
            is JsonObject -> {
                visit(element)
                element.values.forEach { walk(it, visit) }
            }
            is JsonArray -> element.forEach { walk(it, visit) }
            else -> Unit
        }
    }

    private fun textOf(element: JsonElement?): String? {
        if (element == null) return null
        if (element is JsonPrimitive) return element.contentOrNull
        val obj = element as? JsonObject ?: return null
        obj.str("simpleText")?.let { return it }
        val runs = obj["runs"] as? JsonArray ?: return null
        return runs.mapNotNull { (it as? JsonObject)?.str("text") }.joinToString("").ifBlank { null }
    }

    private fun pickThumb(thumbnail: JsonObject?): String? {
        val thumbs = thumbnail?.get("thumbnails") as? JsonArray ?: return null
        return thumbs.mapNotNull { (it as? JsonObject)?.str("url") }.lastOrNull()
    }

    private fun JsonObject.obj(key: String): JsonObject? = this[key] as? JsonObject
    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
}
