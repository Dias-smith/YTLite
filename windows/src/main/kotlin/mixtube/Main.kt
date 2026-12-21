package mixtube

import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.application
import androidx.compose.ui.window.rememberWindowState
import mixtube.auth.AuthService
import mixtube.auth.LibrarySync
import mixtube.catalog.CatalogClient
import mixtube.download.DownloadStore
import mixtube.library.LibraryStore
import mixtube.playback.PlaybackController
import mixtube.resolution.ResolverBundleStore
import mixtube.resolution.StreamResolver
import mixtube.ui.DesktopModel
import mixtube.ui.MixtubeApp

fun main(args: Array<String>) {
    val secrets = AppConfig.loadSecrets()
    val catalog = CatalogClient()
    val library = LibraryStore()
    val bundle = ResolverBundleStore(secrets.supabaseUrl)
    val resolver = StreamResolver(bundle)
    val downloads = DownloadStore(resolver)
    val playback = PlaybackController(resolver, downloads, library)
    val auth = AuthService(secrets)
    val sync = LibrarySync(secrets, auth, library)

    if (args.contains("--smoke")) {
        smoke(catalog, resolver, downloads, playback)
        kotlin.system.exitProcess(0)
    }

    val model = DesktopModel(catalog, library, playback, downloads, auth, sync)
    application {
        Window(
            onCloseRequest = ::exitApplication,
            title = "Mixtube",
            state = rememberWindowState(width = 1180.dp, height = 760.dp),
        ) {
            MixtubeApp(model)
        }
    }
}

private fun smoke(
    catalog: CatalogClient,
    resolver: StreamResolver,
    downloads: DownloadStore,
    playback: PlaybackController,
) {
    println("smoke.search")
    val results = catalog.searchVideos("me at the zoo", "en", "US")
    println("smoke.search.count=${results.size}")
    val first = results.firstOrNull { !it.isLive && !it.durationText.isNullOrBlank() }
        ?: results.firstOrNull()
        ?: error("search returned nothing")
    println("smoke.search.first=${first.videoId} ${first.title}")
    println("smoke.bundle")
    val resolved = resolver.resolve(first.videoId)
    val selected = resolver.selectPlaybackUrl(resolved, downloads.localFile(first.videoId))
    val itag = Regex("itag=(\\d+)").find(selected.first)?.groupValues?.getOrNull(1)
    println("smoke.resolve.formats=${resolved.formats.size} muxed=${resolved.formats.count { it.isMuxed }} itag=$itag local=${selected.second}")
    playback.play(listOf(first), 0)
    val deadline = System.currentTimeMillis() + 20_000
    while (System.currentTimeMillis() < deadline && playback.position <= 0.4) {
        Thread.sleep(400)
    }
    println("smoke.play.status=${playback.status} playing=${playback.isPlaying} pos=${playback.position}")
    playback.setAudioMode(false)
    Thread.sleep(1000)
    println("smoke.mode.audio=${playback.audioMode} pos=${playback.position}")
    if (playback.status.contains("失败") || playback.position <= 0.0) {
        error("playback did not start")
    }
    val home = catalog.browseHome("zh-CN", "US")
    println("smoke.home.count=${home.size}")
    downloads.download(first.videoId) { _, _ -> }
    val downloadDeadline = System.currentTimeMillis() + 60_000
    while (System.currentTimeMillis() < downloadDeadline && !downloads.isDownloaded(first.videoId)) {
        Thread.sleep(400)
    }
    val saved = downloads.localFile(first.videoId)
    println("smoke.download.bytes=${saved?.length() ?: 0}")
    if (home.isEmpty() || saved == null) error("home or download failed")
    libraryCheck(first)
    println("smoke.ok")
}

private fun libraryCheck(first: mixtube.model.VideoItem) {
    val library = mixtube.library.LibraryStore()
    library.toggleLike(first)
    if (!library.isLiked(first.videoId)) error("like failed")
    val playlist = library.createPlaylist("MVP")
    library.addToPlaylist(playlist.id, first)
    if (library.playlistTracks(playlist.id).none { it.videoId == first.videoId }) error("playlist failed")
    println("smoke.library.ok")
}
