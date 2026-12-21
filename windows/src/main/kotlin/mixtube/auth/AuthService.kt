package mixtube.auth

import com.sun.net.httpserver.HttpServer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mixtube.AppConfig
import mixtube.AppSecrets
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.awt.Desktop
import java.net.InetSocketAddress
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

data class AuthSession(
    val accessToken: String,
    val refreshToken: String,
    val userId: String,
    val email: String,
)

class AuthService(
    private val secrets: AppSecrets,
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val http = OkHttpClient()
    var session: AuthSession? = loadSession()
        private set

    val isAuthenticated: Boolean get() = session != null

    fun signInWithGoogle(): AuthSession {
        if (!secrets.configured) error("未配置 Supabase")
        val verifier = randomVerifier()
        val challenge = sha256Base64Url(verifier)
        val latch = CountDownLatch(1)
        var code: String? = null
        var error: String? = null
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", AppConfig.authCallbackPort), 0)
        server.createContext("/auth-callback") { exchange ->
            val query = exchange.requestURI.query.orEmpty()
            val params = query.split("&").mapNotNull {
                val parts = it.split("=", limit = 2)
                if (parts.size == 2) parts[0] to java.net.URLDecoder.decode(parts[1], StandardCharsets.UTF_8) else null
            }.toMap()
            code = params["code"]
            error = params["error_description"] ?: params["error"]
            val html = "<html><body>可以回到 Mixtube 了。</body></html>".toByteArray()
            exchange.sendResponseHeaders(200, html.size.toLong())
            exchange.responseBody.use { it.write(html) }
            latch.countDown()
        }
        server.start()
        try {
            val redirect = URLEncoder.encode(AppConfig.authRedirect, StandardCharsets.UTF_8)
            val url = "${secrets.supabaseUrl}/auth/v1/authorize?provider=google" +
                "&redirect_to=$redirect&code_challenge=$challenge&code_challenge_method=s256" +
                "&scopes=${URLEncoder.encode("openid email profile", StandardCharsets.UTF_8)}"
            if (Desktop.isDesktopSupported()) {
                Desktop.getDesktop().browse(URI(url))
            } else {
                error("无法打开浏览器登录")
            }
            if (!latch.await(3, TimeUnit.MINUTES)) error("登录超时")
            if (!error.isNullOrBlank()) error(error!!)
            val authCode = code ?: error("登录没有返回授权码。请在 Supabase Redirect URLs 加入 ${AppConfig.authRedirect}")
            val session = exchangeCode(authCode, verifier)
            this.session = session
            saveSession(session)
            return session
        } finally {
            server.stop(0)
        }
    }

    fun signOut() {
        session = null
        java.io.File(AppConfig.dataDir, "session.json").delete()
    }

    private fun exchangeCode(code: String, verifier: String): AuthSession {
        val body = """{"auth_code":"$code","code_verifier":"$verifier"}"""
        val request = Request.Builder()
            .url("${secrets.supabaseUrl}/auth/v1/token?grant_type=pkce")
            .post(body.toRequestBody("application/json".toMediaType()))
            .header("apikey", secrets.supabaseAnonKey)
            .header("Authorization", "Bearer ${secrets.supabaseAnonKey}")
            .build()
        http.newCall(request).execute().use { response ->
            val text = response.body?.string().orEmpty()
            if (!response.isSuccessful) error("登录交换失败 HTTP ${response.code}: $text")
            val obj = json.parseToJsonElement(text).jsonObject
            val user = obj["user"]?.jsonObject
            return AuthSession(
                accessToken = obj["access_token"]?.jsonPrimitive?.contentOrNull ?: error("缺少 access_token"),
                refreshToken = obj["refresh_token"]?.jsonPrimitive?.contentOrNull.orEmpty(),
                userId = user?.get("id")?.jsonPrimitive?.contentOrNull ?: error("缺少 user id"),
                email = user?.get("email")?.jsonPrimitive?.contentOrNull.orEmpty(),
            )
        }
    }

    private fun saveSession(session: AuthSession) {
        val file = java.io.File(AppConfig.dataDir, "session.json")
        file.writeText(
            """{"accessToken":"${session.accessToken}","refreshToken":"${session.refreshToken}","userId":"${session.userId}","email":"${session.email}"}""",
        )
    }

    private fun loadSession(): AuthSession? {
        val file = java.io.File(AppConfig.dataDir, "session.json")
        if (!file.isFile) return null
        return runCatching {
            val obj = json.parseToJsonElement(file.readText()).jsonObject
            AuthSession(
                accessToken = obj["accessToken"]!!.jsonPrimitive.content,
                refreshToken = obj["refreshToken"]?.jsonPrimitive?.contentOrNull.orEmpty(),
                userId = obj["userId"]!!.jsonPrimitive.content,
                email = obj["email"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            )
        }.getOrNull()
    }

    private fun randomVerifier(): String {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }

    private fun sha256Base64Url(value: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        return Base64.getUrlEncoder().withoutPadding().encodeToString(digest)
    }
}
