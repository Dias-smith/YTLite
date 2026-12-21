package mixtube.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import mixtube.auth.AuthService
import mixtube.auth.LibrarySync
import mixtube.catalog.CatalogClient
import mixtube.download.DownloadStore
import mixtube.library.LibraryStore
import mixtube.model.AppSection
import mixtube.model.VideoItem
import mixtube.playback.PlaybackController

class DesktopModel(
    val catalog: CatalogClient,
    val library: LibraryStore,
    val playback: PlaybackController,
    val downloads: DownloadStore,
    val auth: AuthService,
    val sync: LibrarySync,
) {
    var section by mutableStateOf(AppSection.Home)
    var home by mutableStateOf<List<VideoItem>>(emptyList())
    var searchResults by mutableStateOf<List<VideoItem>>(emptyList())
    var query by mutableStateOf("")
    var message by mutableStateOf("")
    var dark by mutableStateOf(true)
    var language by mutableStateOf("zh")
    var region by mutableStateOf("US")
    var tick by mutableStateOf(0)
    var newPlaylistName by mutableStateOf("")

    fun hl(): String = if (language == "zh") "zh-CN" else "en"
}

@Composable
fun MixtubeApp(model: DesktopModel) {
    val scope = rememberCoroutineScope()
    LaunchedEffect(Unit) {
        model.playback.onChange = { model.tick++ }
        model.message = "正在加载首页…"
        runCatching {
            withContext(Dispatchers.IO) { model.catalog.browseHome(model.hl(), model.region) }
        }.onSuccess {
            model.home = it
            model.message = if (it.isEmpty()) "首页暂时没有内容" else ""
        }.onFailure {
            model.message = it.message ?: "首页加载失败"
        }
        while (true) {
            delay(400)
            model.tick++
            model.playback.tick()
        }
    }

    val colors = if (model.dark) darkColorScheme(
        background = Color(0xFF121212),
        surface = Color(0xFF1C1C1C),
        primary = Color(0xFFFF4D4D),
    ) else lightColorScheme(primary = Color(0xFFCC2B2B))

    val refresh = model.tick
    MaterialTheme(colorScheme = colors) {
        Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
            Row(Modifier.weight(1f).fillMaxWidth()) {
                Sidebar(model)
                Box(Modifier.weight(1f).fillMaxHeight().padding(16.dp)) {
                    when (model.section) {
                        AppSection.Home -> VideoList("首页", model.home, model)
                        AppSection.Search -> SearchPane(model)
                        AppSection.Library -> LibraryPane(model)
                        AppSection.Account -> AccountPane(model)
                        AppSection.Settings -> SettingsPane(model)
                    }
                }
            }
            MiniPlayer(model)
        }
    }
}

@Composable
private fun Sidebar(model: DesktopModel) {
    val items = listOf(
        AppSection.Home to "首页",
        AppSection.Search to "搜索",
        AppSection.Library to "媒体库",
        AppSection.Account to "账号",
        AppSection.Settings to "设置",
    )
    Column(
        Modifier.width(180.dp).fillMaxHeight().background(MaterialTheme.colorScheme.surface).padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text("Mixtube", fontWeight = FontWeight.Bold, fontSize = 22.sp, color = MaterialTheme.colorScheme.onSurface)
        Spacer(Modifier.height(8.dp))
        items.forEach { (section, label) ->
            val selected = model.section == section
            Text(
                label,
                modifier = Modifier
                    .fillMaxWidth()
                    .background(
                        if (selected) MaterialTheme.colorScheme.primary.copy(alpha = 0.18f) else Color.Transparent,
                        RoundedCornerShape(8.dp),
                    )
                    .clickable { model.section = section }
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface,
            )
        }
    }
}

@Composable
private fun SearchPane(model: DesktopModel) {
    val scope = rememberCoroutineScope()
    Column(Modifier.fillMaxSize()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(
                value = model.query,
                onValueChange = { model.query = it },
                modifier = Modifier.weight(1f),
                label = { Text("搜索歌曲或视频") },
            )
            Spacer(Modifier.width(8.dp))
            Button(onClick = {
                scope.launch {
                    model.message = "正在搜索…"
                    runCatching {
                        withContext(Dispatchers.IO) {
                            model.catalog.searchVideos(model.query, model.hl(), model.region)
                        }
                    }.onSuccess {
                        model.searchResults = it
                        model.message = if (it.isEmpty()) "没有结果" else ""
                    }.onFailure { model.message = it.message ?: "搜索失败" }
                }
            }) { Text("搜索") }
        }
        Spacer(Modifier.height(12.dp))
        VideoList("结果", model.searchResults, model)
    }
}

@Composable
private fun LibraryPane(model: DesktopModel) {
    var tab by remember { mutableStateOf("liked") }
    val items = when (tab) {
        "history" -> model.library.historyItems()
        "liked" -> model.library.likedItems()
        else -> model.library.playlistTracks(tab)
    }
    Column(Modifier.fillMaxSize()) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { tab = "liked" }) { Text("喜欢") }
            Button(onClick = { tab = "history" }) { Text("历史") }
            model.library.playlists().filter { it.systemType == null }.forEach { playlist ->
                Button(onClick = { tab = playlist.id }) { Text(playlist.name) }
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(
                value = model.newPlaylistName,
                onValueChange = { model.newPlaylistName = it },
                label = { Text("新歌单") },
            )
            Spacer(Modifier.width(8.dp))
            Button(onClick = {
                model.library.createPlaylist(model.newPlaylistName)
                model.newPlaylistName = ""
                model.tick++
            }) { Text("创建") }
        }
        Spacer(Modifier.height(12.dp))
        VideoList("媒体库", items, model)
    }
}

@Composable
private fun AccountPane(model: DesktopModel) {
    val scope = rememberCoroutineScope()
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(if (model.auth.isAuthenticated) "已登录 ${model.auth.session?.email.orEmpty()}" else "游客模式")
        Text("登录后会同步歌单、喜欢和播放记录。")
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = {
                scope.launch {
                    model.message = "请在浏览器完成 Google 登录…"
                    runCatching { withContext(Dispatchers.IO) { model.auth.signInWithGoogle() } }
                        .onSuccess {
                            model.message = withContext(Dispatchers.IO) { model.sync.sync() }
                        }
                        .onFailure { model.message = it.message ?: "登录失败" }
                }
            }) { Text("Google 登录") }
            Button(onClick = {
                scope.launch {
                    model.message = withContext(Dispatchers.IO) { model.sync.sync() }
                }
            }) { Text("立即同步") }
            Button(onClick = {
                model.auth.signOut()
                model.message = "已退出"
            }) { Text("退出") }
        }
        if (model.message.isNotBlank()) Text(model.message)
    }
}

@Composable
private fun SettingsPane(model: DesktopModel) {
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("语言")
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { model.language = "zh" }) { Text("中文") }
            Button(onClick = { model.language = "en" }) { Text("English") }
        }
        Text("内容地区")
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            listOf("US", "CN", "TW", "HK", "JP", "BR").forEach { code ->
                Button(onClick = { model.region = code }) { Text(code) }
            }
        }
        Text("外观")
        Button(onClick = { model.dark = !model.dark }) { Text(if (model.dark) "切换到浅色" else "切换到深色") }
        Text("播放速度 ${model.playback.speed}x")
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            listOf(0.5, 1.0, 1.25, 1.5, 2.0).forEach { speed ->
                Button(onClick = { model.playback.setSpeed(speed) }) { Text("${speed}x") }
            }
        }
    }
}

@Composable
private fun VideoList(title: String, items: List<VideoItem>, model: DesktopModel) {
    Column(Modifier.fillMaxSize()) {
        Text(title, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onBackground)
        if (model.message.isNotBlank()) {
            Text(model.message, color = MaterialTheme.colorScheme.primary, modifier = Modifier.padding(vertical = 6.dp))
        }
        LazyColumn(Modifier.fillMaxSize()) {
            items(items, key = { it.videoId }) { item ->
                val playing = model.playback.current?.videoId == item.videoId
                Row(
                    Modifier
                        .fillMaxWidth()
                        .background(if (playing) MaterialTheme.colorScheme.primary.copy(alpha = 0.12f) else Color.Transparent)
                        .clickable { model.playback.play(items, items.indexOf(item)) }
                        .padding(vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(item.title, color = MaterialTheme.colorScheme.onBackground, maxLines = 2)
                        Text(
                            listOfNotNull(item.channelName, item.durationText).joinToString(" · "),
                            color = MaterialTheme.colorScheme.onBackground.copy(alpha = 0.7f),
                            fontSize = 12.sp,
                        )
                    }
                    Text(
                        if (model.library.isLiked(item.videoId)) "已喜欢" else "喜欢",
                        modifier = Modifier.clickable {
                            model.library.remember(item)
                            model.library.toggleLike(item)
                            model.tick++
                        }.padding(8.dp),
                        color = MaterialTheme.colorScheme.primary,
                    )
                    Text(
                        downloadLabel(model, item.videoId),
                        modifier = Modifier.clickable {
                            model.library.remember(item)
                            model.downloads.download(item.videoId) { ok, err ->
                                model.message = if (ok) "已下载 ${item.title}" else (err ?: "下载失败")
                                model.tick++
                            }
                        }.padding(8.dp),
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
            }
        }
    }
}

private fun downloadLabel(model: DesktopModel, videoId: String): String {
    if (model.downloads.isDownloaded(videoId)) return "已下载"
    val progress = model.downloads.progress[videoId]
    return if (progress != null) "下载 ${(progress * 100).toInt()}%" else "下载"
}

@Composable
private fun MiniPlayer(model: DesktopModel) {
    val current = model.playback.current
    val duration = model.playback.duration.coerceAtLeast(1.0)
    Column(
        Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).padding(12.dp),
    ) {
        if (current == null) {
            Text("还没有播放", color = MaterialTheme.colorScheme.onSurface)
            return
        }
        Text(current.title, color = MaterialTheme.colorScheme.onSurface, maxLines = 1)
        Text(model.playback.status, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f), fontSize = 12.sp)
        Slider(
            value = (model.playback.position / duration).toFloat().coerceIn(0f, 1f),
            onValueChange = { model.playback.seek(it * duration) },
        )
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Button(onClick = { model.playback.playPrevious() }) { Text("上一首") }
            Button(onClick = { model.playback.togglePlay() }) { Text(if (model.playback.isPlaying) "暂停" else "播放") }
            Button(onClick = { model.playback.playNext() }) { Text("下一首") }
            Button(onClick = { model.playback.setAudioMode(true) }) { Text("Audio") }
            Button(onClick = { model.playback.setAudioMode(false) }) { Text("Video") }
            Text(
                "${formatTime(model.playback.position)} / ${formatTime(model.playback.duration)}",
                color = MaterialTheme.colorScheme.onSurface,
            )
        }
    }
}

private fun formatTime(seconds: Double): String {
    if (!seconds.isFinite() || seconds <= 0) return "0:00"
    val total = seconds.toInt()
    return "%d:%02d".format(total / 60, total % 60)
}
