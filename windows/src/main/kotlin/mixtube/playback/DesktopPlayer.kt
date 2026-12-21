package mixtube.playback

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mixtube.AppConfig
import java.io.BufferedWriter
import java.io.File
import java.io.OutputStreamWriter

class DesktopPlayer {
    private val json = Json { ignoreUnknownKeys = true }
    private var process: Process? = null
    private var writer: BufferedWriter? = null
    @Volatile var position: Double = 0.0
        private set
    @Volatile var duration: Double = 0.0
        private set
    @Volatile var playing: Boolean = false
        private set
    var onEnded: (() -> Unit)? = null
    var onError: ((String) -> Unit)? = null

    fun play(url: String, video: Boolean) {
        ensureHost()
        send("""{"cmd":"play","url":${jsonString(url)},"video":$video}""")
        playing = true
    }

    fun pause() {
        send("""{"cmd":"pause"}""")
        playing = false
    }

    fun resume() {
        send("""{"cmd":"resume"}""")
        playing = true
    }

    fun seek(seconds: Double) {
        send("""{"cmd":"seek","seconds":$seconds}""")
    }

    fun setRate(rate: Double) {
        send("""{"cmd":"rate","value":$rate}""")
    }

    fun setVideoVisible(visible: Boolean) {
        send("""{"cmd":"video","value":$visible}""")
    }

    fun stop() {
        send("""{"cmd":"stop"}""")
        playing = false
        position = 0.0
    }

    private fun ensureHost() {
        if (process?.isAlive == true) return
        val binary = playerBinary()
        val started = ProcessBuilder(binary.absolutePath)
            .redirectError(ProcessBuilder.Redirect.INHERIT)
            .start()
        process = started
        writer = BufferedWriter(OutputStreamWriter(started.outputStream))
        Thread({
            started.inputStream.bufferedReader().forEachLine { line ->
                handleEvent(line)
            }
        }, "mixtube-player").apply { isDaemon = true }.start()
    }

    private fun playerBinary(): File {
        if (!AppConfig.isMac) {
            error("当前开发机先用 macOS 播放器验证。Windows 播放器会在 Windows 环境接入。")
        }
        val out = File(AppConfig.repoRoot(), "windows/build/native/PlayerHost")
        if (out.isFile && out.canExecute()) return out
        out.parentFile.mkdirs()
        val source = File(AppConfig.repoRoot(), "windows/native/macos/PlayerHost.swift")
        val compile = ProcessBuilder(
            "/usr/bin/swiftc",
            "-O",
            "-o",
            out.absolutePath,
            source.absolutePath,
            "-framework",
            "AVFoundation",
            "-framework",
            "AppKit",
            "-framework",
            "AVKit",
        ).inheritIO().start()
        if (compile.waitFor() != 0 || !out.isFile) error("无法编译 macOS 播放器")
        out.setExecutable(true)
        return out
    }

    private fun send(line: String) {
        val writer = writer ?: return
        synchronized(writer) {
            writer.write(line)
            writer.newLine()
            writer.flush()
        }
    }

    private fun handleEvent(line: String) {
        val obj = runCatching { json.parseToJsonElement(line).jsonObject }.getOrNull() ?: return
        when (obj.str("event")) {
            "time" -> {
                position = obj.num("position")
                duration = obj.num("duration")
            }
            "playing" -> playing = true
            "paused" -> playing = false
            "ended" -> {
                playing = false
                onEnded?.invoke()
            }
            "error" -> onError?.invoke(obj.str("message") ?: "playback failed")
        }
    }

    private fun jsonString(value: String): String = JsonPrimitive.encode(value)

    private fun JsonObject.str(key: String) = this[key]?.jsonPrimitive?.contentOrNull
    private fun JsonObject.num(key: String) = this[key]?.jsonPrimitive?.doubleOrNull ?: 0.0
}

private object JsonPrimitive {
    fun encode(value: String): String {
        return buildString {
            append('"')
            value.forEach { ch ->
                when (ch) {
                    '\\' -> append("\\\\")
                    '"' -> append("\\\"")
                    '\n' -> append("\\n")
                    else -> append(ch)
                }
            }
            append('"')
        }
    }
}
