package mixtube.download

import mixtube.AppConfig
import mixtube.model.ResolvedPlayback
import mixtube.resolution.StreamResolver
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

class DownloadStore(
    private val resolver: StreamResolver,
) {
    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .build()
    private val mediaDir = File(AppConfig.dataDir, "Media").apply { mkdirs() }
    val progress = ConcurrentHashMap<String, Float>()
    private val running = ConcurrentHashMap.newKeySet<String>()

    fun localFile(videoId: String): File? {
        val file = File(mediaDir, "$videoId.mp4")
        return file.takeIf { it.isFile && it.length() > 0 }
    }

    fun isDownloaded(videoId: String): Boolean = localFile(videoId) != null

    fun download(videoId: String, onDone: (Boolean, String?) -> Unit) {
        if (!running.add(videoId)) return
        Thread({
            try {
                progress[videoId] = 0.01f
                val playback = resolver.resolve(videoId)
                val format = resolver.preferredDownloadFormat(playback)
                    ?: error("没有可下载的合流格式")
                val target = File(mediaDir, "$videoId.mp4")
                val partial = File(mediaDir, "$videoId.mp4.part")
                fetch(format.url, partial, videoId)
                if (target.exists()) target.delete()
                if (!partial.renameTo(target)) {
                    partial.copyTo(target, overwrite = true)
                    partial.delete()
                }
                progress[videoId] = 1f
                onDone(true, null)
            } catch (e: Exception) {
                progress.remove(videoId)
                onDone(false, e.message)
            } finally {
                running.remove(videoId)
            }
        }, "mixtube-download-$videoId").apply { isDaemon = true }.start()
    }

    private fun fetch(url: String, dest: File, videoId: String) {
        val request = Request.Builder().url(url).apply {
            AppConfig.streamHeaders.forEach { (k, v) -> header(k, v) }
        }.build()
        http.newCall(request).execute().use { response ->
            if (!response.isSuccessful) error("下载失败 HTTP ${response.code}")
            val body = response.body ?: error("下载内容为空")
            val total = body.contentLength().takeIf { it > 0 } ?: -1L
            dest.outputStream().use { out ->
                body.byteStream().use { input ->
                    val buf = ByteArray(64 * 1024)
                    var readTotal = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        readTotal += n
                        if (total > 0) progress[videoId] = (readTotal.toFloat() / total.toFloat()).coerceIn(0.01f, 0.99f)
                    }
                }
            }
        }
    }
}
