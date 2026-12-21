package mixtube.playback

import mixtube.download.DownloadStore
import mixtube.library.LibraryStore
import mixtube.model.VideoItem
import mixtube.resolution.StreamResolver
import java.io.File

class PlaybackController(
    private val resolver: StreamResolver,
    private val downloads: DownloadStore,
    private val library: LibraryStore,
    private val player: DesktopPlayer = DesktopPlayer(),
    private val proxy: StreamProxy = StreamProxy(),
) {
    var queue: List<VideoItem> = emptyList()
        private set
    var index: Int = 0
        private set
    var current: VideoItem? = null
        private set
    var status: String = ""
        private set
    var audioMode: Boolean = true
        private set
    var speed: Double = loadSpeed()
        private set
    var resolving: Boolean = false
        private set

    private var consecutiveFailures = 0
    private var lastErrorKind: String? = null
    var onChange: (() -> Unit)? = null

    val position: Double get() = player.position
    val duration: Double get() = player.duration
    val isPlaying: Boolean get() = player.playing

    init {
        player.onEnded = { playNext(auto = true) }
        player.onError = { message -> handleFailure(message) }
    }

    fun play(items: List<VideoItem>, startAt: Int) {
        if (items.isEmpty()) return
        queue = items
        index = startAt.coerceIn(0, items.lastIndex)
        consecutiveFailures = 0
        lastErrorKind = null
        startCurrent()
    }

    fun togglePlay() {
        if (current == null) return
        if (player.playing) player.pause() else player.resume()
        notifyChange()
    }

    fun playNext(auto: Boolean = false) {
        if (index + 1 >= queue.size) {
            if (!auto) status = "已经是最后一首"
            notifyChange()
            return
        }
        index += 1
        startCurrent()
    }

    fun playPrevious() {
        if (index <= 0) return
        index -= 1
        startCurrent()
    }

    fun seek(seconds: Double) {
        player.seek(seconds)
    }

    fun setAudioMode(audio: Boolean) {
        audioMode = audio
        player.setVideoVisible(!audio)
        notifyChange()
    }

    fun setSpeed(value: Double) {
        speed = value
        player.setRate(value)
        File(mixtube.AppConfig.dataDir, "playback_speed").writeText(value.toString())
        notifyChange()
    }

    fun tick() {
        if (current != null) notifyChange()
    }

    private fun startCurrent() {
        val item = queue.getOrNull(index) ?: return
        current = item
        resolving = true
        status = "正在解析…"
        notifyChange()
        Thread({
            try {
                library.recordPlay(item)
                val local = downloads.localFile(item.videoId)
                val url: String
                val localPlay: Boolean
                if (local != null) {
                    url = local.toURI().toString()
                    localPlay = true
                } else {
                    val resolved = resolver.resolve(item.videoId)
                    val selected = resolver.selectPlaybackUrl(resolved, null)
                    url = selected.first
                    localPlay = selected.second
                }
                player.play(proxy.localUrl(url), video = !audioMode)
                player.setRate(speed)
                resolving = false
                status = if (localPlay) "本地播放" else "正在播放"
                consecutiveFailures = 0
                lastErrorKind = null
                notifyChange()
            } catch (e: Exception) {
                resolving = false
                handleFailure(e.message ?: "playback_failed")
            }
        }, "mixtube-play").apply { isDaemon = true }.start()
    }

    private fun handleFailure(kind: String) {
        status = kind
        if (lastErrorKind == kind) consecutiveFailures += 1 else {
            lastErrorKind = kind
            consecutiveFailures = 1
        }
        notifyChange()
        if (consecutiveFailures >= 3) {
            status = "连续失败，已停止自动跳过"
            notifyChange()
            return
        }
        if (index + 1 < queue.size) playNext(auto = true)
    }

    private fun notifyChange() {
        onChange?.invoke()
    }

    private fun loadSpeed(): Double {
        val file = File(mixtube.AppConfig.dataDir, "playback_speed")
        return file.takeIf { it.isFile }?.readText()?.toDoubleOrNull() ?: 1.0
    }
}
