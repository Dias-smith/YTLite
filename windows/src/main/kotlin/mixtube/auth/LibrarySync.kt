package mixtube.auth

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mixtube.AppSecrets
import mixtube.library.LibraryStore
import mixtube.model.Playlist
import mixtube.model.VideoItem
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

class LibrarySync(
    private val secrets: AppSecrets,
    private val auth: AuthService,
    private val store: LibraryStore,
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val http = OkHttpClient()

    fun sync(): String {
        val session = auth.session ?: return "尚未登录"
        if (!secrets.configured) return "未配置 Supabase"
        val playlists = get("playlists?user_id=eq.${session.userId}&select=*")
        val refs = get("playlist_track_cross_ref?select=*")
        val tracks = get("tracks?select=track_id,title,primary_artist_name,thumbnail_medium,duration_text")
        val history = get("user_track_last_played?user_id=eq.${session.userId}&select=track_id,last_played_at&order=last_played_at.desc")

        val trackItems = tracks.mapNotNull { row ->
            val id = row.str("track_id") ?: return@mapNotNull null
            VideoItem(
                videoId = id,
                title = row.str("title") ?: id,
                channelName = row.str("primary_artist_name").orEmpty(),
                thumbnailURL = row.str("thumbnail_medium"),
                durationText = row.str("duration_text"),
            )
        }
        val refsByPlaylist = refs.groupBy { it.str("playlist_id").orEmpty() }
        val remotePlaylists = playlists.mapNotNull { row ->
            val id = row.str("playlist_id") ?: return@mapNotNull null
            val trackIds = refsByPlaylist[id].orEmpty()
                .sortedBy { it["position"]?.jsonPrimitive?.contentOrNull?.toIntOrNull() ?: 0 }
                .mapNotNull { it.str("track_id") }
            Playlist(
                id = id,
                name = row.str("name") ?: "Playlist",
                systemType = row.str("system_type"),
                trackIds = trackIds,
            )
        }
        val liked = remotePlaylists.firstOrNull { it.systemType == "favorites" }?.trackIds.orEmpty()
        val historyIds = history.mapNotNull { it.str("track_id") }
        store.replaceFromRemote(trackItems, remotePlaylists, liked, historyIds)
        pushLocal(session.userId, session.accessToken)
        return "同步完成"
    }

    private fun pushLocal(userId: String, token: String) {
        for (item in store.likedItems() + store.historyItems()) {
            upsert(
                "tracks",
                """{"track_id":${q(item.videoId)},"title":${q(item.title)},"primary_artist_name":${q(item.channelName)},"thumbnail_medium":${q(item.thumbnailURL.orEmpty())},"duration_text":${q(item.durationText.orEmpty())}}""",
                token,
            )
        }
        for (playlist in store.playlists()) {
            if (playlist.systemType == "favorites") continue
            if (playlist.systemType != null) continue
            val id = playlist.id
            upsert(
                "playlists",
                """{"playlist_id":${q(id)},"user_id":${q(userId)},"name":${q(playlist.name)}}""",
                token,
            )
            playlist.trackIds.forEachIndexed { index, trackId ->
                upsert(
                    "playlist_track_cross_ref",
                    """{"playlist_id":${q(id)},"track_id":${q(trackId)},"position":$index}""",
                    token,
                )
            }
        }
        store.historyItems().forEach { item ->
            upsert(
                "user_track_last_played",
                """{"user_id":${q(userId)},"track_id":${q(item.videoId)}}""",
                token,
            )
        }
    }

    private fun get(path: String): List<JsonObject> {
        val session = auth.session ?: return emptyList()
        val request = Request.Builder()
            .url("${secrets.supabaseUrl}/rest/v1/$path")
            .header("apikey", secrets.supabaseAnonKey)
            .header("Authorization", "Bearer ${session.accessToken}")
            .build()
        http.newCall(request).execute().use { response ->
            val text = response.body?.string().orEmpty()
            if (!response.isSuccessful) error("同步拉取失败 HTTP ${response.code}")
            val element = json.parseToJsonElement(text)
            val array = element as? JsonArray ?: return emptyList()
            return array.mapNotNull { it as? JsonObject }
        }
    }

    private fun upsert(table: String, body: String, token: String) {
        val request = Request.Builder()
            .url("${secrets.supabaseUrl}/rest/v1/$table")
            .post(body.toRequestBody("application/json".toMediaType()))
            .header("apikey", secrets.supabaseAnonKey)
            .header("Authorization", "Bearer $token")
            .header("Prefer", "resolution=merge-duplicates")
            .build()
        http.newCall(request).execute().use { response ->
            if (!response.isSuccessful) {
                // Keep local library usable even if one remote row is rejected.
                response.body?.close()
            }
        }
    }

    private fun JsonObject.str(key: String) = this[key]?.jsonPrimitive?.contentOrNull
    private fun q(value: String) = "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"") + "\""
}
