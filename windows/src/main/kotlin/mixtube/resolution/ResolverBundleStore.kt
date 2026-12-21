package mixtube.resolution

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mixtube.AppConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

class ResolverBundleStore(
    private val secretsUrl: String,
    private val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(40, TimeUnit.SECONDS)
        .build(),
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val dir = File(AppConfig.dataDir, "resolver").apply { mkdirs() }

    fun ensureBundle(): File {
        seedFromAppBundleIfNewer()
        if (isComplete()) {
            refreshRemoteIfNewer()
            return dir
        }
        installRemote()
        if (!isComplete()) error("解析组件不可用")
        return dir
    }

    fun remoteConfigJson(): String {
        val manifest = File(dir, "installed-manifest.json")
        if (!manifest.isFile) return defaultConfig()
        val root = json.parseToJsonElement(manifest.readText()).jsonObject
        val config = root["config"] as? JsonObject ?: return defaultConfig()
        return config.toString()
    }

    private fun isComplete(): Boolean {
        return File(dir, "resolution.js").isFile &&
            File(dir, "bridge-ios.html").isFile &&
            File(dir, "bridge.html").isFile
    }

    private fun seedFromAppBundleIfNewer() {
        val manifestBytes = readResource("resolver/bundled-manifest.json") ?: return
        val manifest = runCatching {
            json.parseToJsonElement(manifestBytes.decodeToString()).jsonObject
        }.getOrNull() ?: return
        if (!compatible(manifest)) return
        val bundledVersion = manifest["version"]?.jsonPrimitive?.intOrNull ?: return
        val installedVersion = installedVersion()
        if (isComplete() && installedVersion >= bundledVersion) return
        val required = listOf("resolution.js", "bridge.html", "bridge-ios.html")
        val files = manifest["files"]?.jsonObject ?: return
        val staging = File(dir, ".staging-bundled")
        staging.deleteRecursively()
        staging.mkdirs()
        try {
            for (name in required) {
                val entry = files[name]?.jsonObject ?: return
                val sha = entry["sha256"]?.jsonPrimitive?.contentOrNull ?: return
                val bytes = readResource("resolver/$name") ?: return
                if (!sha256(bytes).equals(sha, ignoreCase = true)) return
                File(staging, name).writeBytes(bytes)
            }
            File(staging, "installed-manifest.json").writeBytes(manifestBytes)
            for (name in required + "installed-manifest.json") {
                val dest = File(dir, name)
                dest.delete()
                File(staging, name).copyTo(dest, overwrite = true)
            }
        } finally {
            staging.deleteRecursively()
        }
    }

    private fun refreshRemoteIfNewer() {
        if (secretsUrl.isBlank()) return
        val candidates = runCatching { compatibleManifests() }.getOrNull() ?: return
        val installed = installedVersion()
        for (remote in candidates) {
            val remoteVersion = remote["version"]?.jsonPrimitive?.intOrNull ?: continue
            if (remoteVersion <= installed) continue
            if (runCatching { installManifest(remote) }.isSuccess) return
        }
    }

    private fun installedVersion(): Int {
        val manifest = File(dir, "installed-manifest.json")
        if (!manifest.isFile) return 0
        return runCatching {
            json.parseToJsonElement(manifest.readText()).jsonObject["version"]?.jsonPrimitive?.intOrNull
        }.getOrNull() ?: 0
    }

    private fun readResource(path: String): ByteArray? {
        val stream = javaClass.classLoader.getResourceAsStream(path) ?: return null
        return stream.use { it.readBytes() }
    }

    private fun installRemote() {
        if (secretsUrl.isBlank()) error("未配置 SUPABASE_URL，无法下载解析组件")
        var lastError: String? = null
        for (candidate in compatibleManifests()) {
            try {
                installManifest(candidate)
                copyLocalBridgeFallback()
                return
            } catch (e: Exception) {
                lastError = e.message
            }
        }
        error(lastError ?: "解析组件安装失败")
    }

    private fun compatibleManifests(): List<JsonObject> {
        val latest = fetchJson("manifest.json")
        val compatPath = "compat/api-${AppConfig.nativeApi}/manifest.json"
        return buildList {
            if (compatible(latest)) add(latest)
            val compat = runCatching { fetchJson(compatPath) }.getOrNull()
            if (compat != null && compatible(compat) && compat != latest) add(compat)
        }.ifEmpty { error("解析组件与当前客户端不兼容") }
    }

    private fun installManifest(manifest: JsonObject) {
        val required = listOf("resolution.js", "bridge.html", "bridge-ios.html")
        val staging = File(dir, ".staging")
        installFiles(manifest, required, staging)
        File(staging, "installed-manifest.json").writeText(manifest.toString())
        for (name in required + "installed-manifest.json") {
            val dest = File(dir, name)
            dest.delete()
            File(staging, name).copyTo(dest, overwrite = true)
        }
        staging.deleteRecursively()
    }

    private fun installFiles(manifest: JsonObject, required: List<String>, staging: File) {
        val files = manifest["files"]?.jsonObject ?: error("解析清单缺少 files")
        staging.deleteRecursively()
        staging.mkdirs()
        for (name in required) {
            val entry = files[name]?.jsonObject ?: error("解析清单缺少 $name")
            val path = entry["path"]?.jsonPrimitive?.contentOrNull ?: error("$name 缺少 path")
            val sha = entry["sha256"]?.jsonPrimitive?.contentOrNull ?: error("$name 缺少 sha256")
            val bytes = fetchBytes(path)
            val digest = sha256(bytes)
            if (!digest.equals(sha, ignoreCase = true)) error("$name 校验失败")
            File(staging, name).writeBytes(bytes)
        }
    }

    private fun copyLocalBridgeFallback() {
        val shared = File(AppConfig.repoRoot(), "shared/resolution")
        for (name in listOf("bridge.html", "bridge-ios.html")) {
            val dest = File(dir, name)
            val src = File(shared, name)
            if (!dest.isFile && src.isFile) src.copyTo(dest)
        }
    }

    private fun compatible(manifest: JsonObject): Boolean {
        val nativeApi = manifest["nativeApi"]?.jsonPrimitive?.intOrNull ?: 1
        val minNativeApi = manifest["minNativeApi"]?.jsonPrimitive?.intOrNull ?: nativeApi
        return AppConfig.nativeApi in minNativeApi..nativeApi
    }

    private fun fetchJson(path: String): JsonObject {
        return json.parseToJsonElement(fetchBytes(path).decodeToString()).jsonObject
    }

    private fun fetchBytes(path: String): ByteArray {
        val clean = path.trimStart('/')
        val url = "$secretsUrl/storage/v1/object/public/resolution/$clean?t=${System.currentTimeMillis() / 1000}"
        val request = Request.Builder().url(url).header("Cache-Control", "no-cache").build()
        http.newCall(request).execute().use { response ->
            val bytes = response.body?.bytes() ?: ByteArray(0)
            if (!response.isSuccessful || bytes.isEmpty()) {
                error("下载 $clean 失败 HTTP ${response.code}")
            }
            return bytes
        }
    }

    private fun sha256(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun defaultConfig(): String {
        return """{"androidClientVersion":"20.10.38","signatureTimestamp":20646,"preferItags":[18,22,37],"enableAndroidPlayerFallback":true,"enableWatchPageFallback":true}"""
    }
}
