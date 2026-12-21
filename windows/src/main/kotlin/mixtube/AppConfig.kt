package mixtube

import java.io.File
import java.util.Properties

data class AppSecrets(
    val supabaseUrl: String,
    val supabaseAnonKey: String,
) {
    val configured: Boolean
        get() = supabaseUrl.isNotBlank() && supabaseAnonKey.isNotBlank()
}

object AppConfig {
    const val nativeApi = 1
    const val appVersion = "1.0.0"
    const val apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    const val hostWWW = "https://www.youtube.com"
    const val referer = "https://www.youtube.com/"
    const val userAgent =
        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
    const val webClientName = "WEB"
    const val webClientVersion = "2.20260701.01.00"
    const val webClientNameHeader = "1"
    const val authCallbackPort = 17865
    const val authRedirect = "http://127.0.0.1:17865/auth-callback"
    val preferredVideoItags = listOf(18, 22, 37)

    val streamHeaders: Map<String, String> = mapOf(
        "User-Agent" to userAgent,
        "Referer" to referer,
        "Origin" to hostWWW,
    )

    val dataDir: File by lazy {
        val home = System.getProperty("user.home")
        val dir = if (isWindows) {
            val local = System.getenv("LOCALAPPDATA") ?: "$home\\AppData\\Local"
            File(local, "Mixtube")
        } else {
            File(home, "Library/Application Support/MixtubeDesktop")
        }
        dir.mkdirs()
        dir
    }

    val isWindows: Boolean
        get() = System.getProperty("os.name").orEmpty().lowercase().contains("win")

    val isMac: Boolean
        get() = System.getProperty("os.name").orEmpty().lowercase().contains("mac")

    fun loadSecrets(): AppSecrets {
        val props = Properties()
        val candidates = listOf(
            File(dataDir, "secrets.properties"),
            File("secrets.properties.local"),
            File("windows/secrets.properties.local"),
            repoFile("ios/Config/Secrets.xcconfig.local"),
            repoFile("local.properties"),
        )
        for (file in candidates) {
            if (!file.isFile) continue
            file.inputStream().use { props.load(it) }
            val url = first(props, "SUPABASE_URL", "supabaseUrl")
            val key = first(props, "SUPABASE_ANON_KEY", "supabaseAnonKey")
            if (url.isNotBlank() && key.isNotBlank()) {
                return AppSecrets(decodeXcconfig(url).trim().trimEnd('/'), decodeXcconfig(key).trim())
            }
        }
        val envUrl = System.getenv("SUPABASE_URL").orEmpty()
        val envKey = System.getenv("SUPABASE_ANON_KEY").orEmpty()
        return AppSecrets(decodeXcconfig(envUrl).trim().trimEnd('/'), decodeXcconfig(envKey).trim())
    }

    private fun decodeXcconfig(value: String): String = value.replace("\$()", "")

    fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir")).absoluteFile
        repeat(6) {
            if (File(dir, "shared/resolution/bridge-ios.html").isFile) return dir
            dir = dir.parentFile ?: return File(System.getProperty("user.dir"))
        }
        return File(System.getProperty("user.dir"))
    }

    private fun repoFile(relative: String): File = File(repoRoot(), relative)

    private fun first(props: Properties, vararg keys: String): String {
        for (key in keys) {
            val value = props.getProperty(key)?.trim().orEmpty()
            if (value.isNotEmpty()) return value
        }
        return ""
    }
}
