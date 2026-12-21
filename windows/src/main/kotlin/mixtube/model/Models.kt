package mixtube.model

data class VideoItem(
    val videoId: String,
    val title: String,
    val channelName: String,
    val thumbnailURL: String? = null,
    val durationText: String? = null,
    val viewCountText: String? = null,
    val isLive: Boolean = false,
)

data class StreamFormat(
    val itag: Int,
    val url: String,
    val mimeType: String,
    val width: Int,
    val height: Int,
    val acodec: String,
    val vcodec: String,
) {
    val isMuxed: Boolean
        get() = acodec.isNotBlank() && acodec != "none" && vcodec.isNotBlank() && vcodec != "none"
}

data class ResolvedPlayback(
    val videoId: String,
    val title: String,
    val channelName: String,
    val durationSeconds: Int,
    val formats: List<StreamFormat>,
    val hlsManifestURL: String?,
    val thumbnailURL: String?,
)

data class Playlist(
    val id: String,
    val name: String,
    val systemType: String? = null,
    val trackIds: List<String> = emptyList(),
)

enum class AppSection {
    Home, Search, Library, Account, Settings
}
