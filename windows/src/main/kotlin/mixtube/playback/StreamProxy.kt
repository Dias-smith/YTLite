package mixtube.playback

import com.sun.net.httpserver.HttpServer
import mixtube.AppConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.InetSocketAddress
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

class StreamProxy {
    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()
    private val sources = ConcurrentHashMap<String, String>()
    private val server: HttpServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0).also { httpServer ->
        httpServer.createContext("/stream") { exchange ->
            val id = exchange.requestURI.query.orEmpty()
                .split("&")
                .mapNotNull {
                    val parts = it.split("=", limit = 2)
                    if (parts.size == 2) parts[0] to parts[1] else null
                }
                .toMap()["id"]
            val remote = id?.let { sources[it] }
            if (remote == null) {
                exchange.sendResponseHeaders(404, -1)
                exchange.close()
                return@createContext
            }
            val builder = Request.Builder().url(remote)
            AppConfig.streamHeaders.forEach { (k, v) -> builder.header(k, v) }
            exchange.requestHeaders.getFirst("Range")?.let { builder.header("Range", it) }
            http.newCall(builder.build()).execute().use { response ->
                val body = response.body
                val length = body?.contentLength() ?: -1L
                val contentType = response.header("Content-Type") ?: "video/mp4"
                exchange.responseHeaders.add("Content-Type", contentType)
                exchange.responseHeaders.add("Accept-Ranges", "bytes")
                response.header("Content-Range")?.let { exchange.responseHeaders.add("Content-Range", it) }
                exchange.sendResponseHeaders(response.code, if (length >= 0) length else 0)
                exchange.responseBody.use { out ->
                    body?.byteStream()?.copyTo(out)
                }
            }
        }
        httpServer.start()
    }

    fun localUrl(remote: String): String {
        if (remote.startsWith("file:")) return remote
        val id = UUID.randomUUID().toString()
        sources[id] = remote
        val encoded = URLEncoder.encode(id, StandardCharsets.UTF_8)
        return "http://127.0.0.1:${server.address.port}/stream?id=$encoded"
    }
}
