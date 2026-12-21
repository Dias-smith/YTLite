package mixtube.library

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import mixtube.AppConfig
import mixtube.model.Playlist
import mixtube.model.VideoItem
import java.io.File
import java.util.UUID

@Serializable
private data class StoredTrack(
    val videoId: String,
    val title: String,
    val channelName: String,
    val thumbnailURL: String? = null,
    val durationText: String? = null,
)

@Serializable
private data class StoredPlaylist(
    val id: String,
    val name: String,
    val systemType: String? = null,
    val trackIds: List<String> = emptyList(),
)

@Serializable
private data class LibrarySnapshot(
    val tracks: List<StoredTrack> = emptyList(),
    val playlists: List<StoredPlaylist> = emptyList(),
    val history: List<String> = emptyList(),
    val liked: List<String> = emptyList(),
)

class LibraryStore {
    private val json = Json { prettyPrint = true; ignoreUnknownKeys = true }
    private val file = File(AppConfig.dataDir, "library.json")
    private var tracks = linkedMapOf<String, VideoItem>()
    private var playlists = mutableListOf<Playlist>()
    private var history = mutableListOf<String>()
    private var liked = linkedSetOf<String>()

    init {
        load()
        ensureSystemPlaylists()
    }

    @Synchronized
    fun remember(item: VideoItem) {
        tracks[item.videoId] = item
        save()
    }

    @Synchronized
    fun track(id: String): VideoItem? = tracks[id]

    @Synchronized
    fun playlists(): List<Playlist> = playlists.toList()

    @Synchronized
    fun historyItems(): List<VideoItem> = history.mapNotNull { tracks[it] }

    @Synchronized
    fun likedItems(): List<VideoItem> = liked.mapNotNull { tracks[it] }

    @Synchronized
    fun playlistTracks(id: String): List<VideoItem> {
        val playlist = playlists.firstOrNull { it.id == id } ?: return emptyList()
        return playlist.trackIds.mapNotNull { tracks[it] }
    }

    @Synchronized
    fun isLiked(videoId: String): Boolean = videoId in liked

    @Synchronized
    fun toggleLike(item: VideoItem) {
        rememberUnlocked(item)
        if (!liked.add(item.videoId)) liked.remove(item.videoId)
        syncFavoritesPlaylist()
        save()
    }

    @Synchronized
    fun recordPlay(item: VideoItem) {
        rememberUnlocked(item)
        history.remove(item.videoId)
        history.add(0, item.videoId)
        while (history.size > 500) history.removeAt(history.lastIndex)
        save()
    }

    @Synchronized
    fun createPlaylist(name: String): Playlist {
        val playlist = Playlist(id = UUID.randomUUID().toString(), name = name.trim().ifBlank { "Playlist" })
        playlists += playlist
        save()
        return playlist
    }

    @Synchronized
    fun addToPlaylist(playlistId: String, item: VideoItem) {
        rememberUnlocked(item)
        playlists = playlists.map { playlist ->
            if (playlist.id != playlistId || item.videoId in playlist.trackIds) playlist
            else playlist.copy(trackIds = playlist.trackIds + item.videoId)
        }.toMutableList()
        save()
    }

    @Synchronized
    fun replaceFromRemote(
        remoteTracks: List<VideoItem>,
        remotePlaylists: List<Playlist>,
        remoteLiked: List<String>,
        remoteHistory: List<String>,
    ) {
        remoteTracks.forEach { tracks[it.videoId] = it }
        if (remotePlaylists.isNotEmpty()) {
            val custom = playlists.filter { it.systemType == null && remotePlaylists.none { remote -> remote.id == it.id } }
            playlists = (remotePlaylists + custom).toMutableList()
        }
        remoteLiked.forEach { liked.add(it) }
        remoteHistory.forEach { id ->
            if (id !in history) history.add(id)
        }
        while (history.size > 500) history.removeAt(history.lastIndex)
        ensureSystemPlaylists()
        syncFavoritesPlaylist()
        save()
    }

    private fun rememberUnlocked(item: VideoItem) {
        tracks[item.videoId] = item
    }

    private fun ensureSystemPlaylists() {
        if (playlists.none { it.systemType == "favorites" }) {
            playlists.add(0, Playlist(id = "favorites", name = "Liked", systemType = "favorites"))
        }
    }

    private fun syncFavoritesPlaylist() {
        playlists = playlists.map {
            if (it.systemType == "favorites") it.copy(trackIds = liked.toList()) else it
        }.toMutableList()
    }

    private fun load() {
        if (!file.isFile) return
        val snap = runCatching { json.decodeFromString<LibrarySnapshot>(file.readText()) }.getOrNull() ?: return
        tracks = snap.tracks.associate {
            it.videoId to VideoItem(it.videoId, it.title, it.channelName, it.thumbnailURL, it.durationText)
        }.toMap(linkedMapOf())
        playlists = snap.playlists.map { Playlist(it.id, it.name, it.systemType, it.trackIds) }.toMutableList()
        history = snap.history.toMutableList()
        liked = snap.liked.toCollection(linkedSetOf())
    }

    private fun save() {
        val snap = LibrarySnapshot(
            tracks = tracks.values.map {
                StoredTrack(it.videoId, it.title, it.channelName, it.thumbnailURL, it.durationText)
            },
            playlists = playlists.map { StoredPlaylist(it.id, it.name, it.systemType, it.trackIds) },
            history = history.toList(),
            liked = liked.toList(),
        )
        file.writeText(json.encodeToString(snap))
    }
}
