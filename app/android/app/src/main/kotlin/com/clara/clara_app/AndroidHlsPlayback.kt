package com.clara.clara_app

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.datasource.ResolvingDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.hls.playlist.DefaultHlsPlaylistParserFactory
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistParserFactory
import androidx.media3.exoplayer.upstream.BandwidthMeter
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import androidx.media3.exoplayer.upstream.ParsingLoadable
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry.SurfaceProducer
import java.io.File
import java.io.IOException

@OptIn(UnstableApi::class)
internal class AndroidHlsPlayback(
    private val context: Context,
    private val engine: FlutterEngine,
    private val isRegisteredPort: (Int) -> Boolean,
) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
    private val players = mutableMapOf<Long, HlsPlayer>()
    private var paused = false
    private val originalsCache = lazy {
        SimpleCache(
            File(context.cacheDir, "clara_original_videos_v1"),
            LeastRecentlyUsedCacheEvictor(512L * 1024 * 1024),
            StandaloneDatabaseProvider(context),
        )
    }

    private val originals by originalsCache

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "create" -> create(call.arguments as? String, null, result)
                "createOriginal" -> create(call.argument<String>("url"), call.argument<String>("cacheKey") ?: "", result)
                "originalCacheSize" -> runCatching { originals.cacheSpace }
                    .fold({ result.success(it) }, { result.error("cache", "无法读取原片缓存", null) })
                "clearOriginalCache" -> runCatching { originals.keys.forEach(originals::removeResource) }
                    .fold({ result.success(null) }, { result.error("cache", "无法清理原片缓存", null) })
                "dispose" -> {
                    val id = (call.arguments as? Number)?.toLong()
                    id?.let { players.remove(it)?.release() }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun create(url: String?, cacheKey: String?, result: MethodChannel.Result) {
        val uri = url?.let(Uri::parse)
        val path = uri?.pathSegments.orEmpty().takeLast(4)
        val original = cacheKey != null
        val validPath = if (original) {
            uri?.pathSegments?.let { it.size >= 2 && it[it.lastIndex - 1] == "media" } == true
        } else {
            path.size == 4 && path[0] == "media" && path[2] == "hls" && path[3] == "master.m3u8"
        }
        if (uri == null || uri.scheme != "http" ||
            uri.encodedAuthority != "127.0.0.1:${uri.port}" ||
            !isRegisteredPort(uri.port) || uri.encodedQuery.isNullOrEmpty() ||
            !validPath || uri.fragment != null
        ) {
            result.error("hls_url", "视频预览地址无效", null)
            return
        }
        val surface = engine.renderer.createSurfaceProducer()
        try {
            val instanceChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "$CHANNEL/${surface.id()}")
            players[surface.id()] = HlsPlayer(
                context, surface, instanceChannel, uri, cacheKey,
                if (cacheKey.isNullOrEmpty()) null else runCatching { originals }.getOrNull(),
            ).also {
                if (paused) it.pause()
            }
            result.success(surface.id())
        } catch (_: Exception) {
            surface.release()
            result.error("hls_player", "无法初始化视频播放器", null)
        }
    }

    fun pause() {
        paused = true
        players.values.forEach(HlsPlayer::pause)
    }

    fun resume() {
        paused = false
        players.values.forEach(HlsPlayer::resume)
    }

    fun release() {
        channel.setMethodCallHandler(null)
        players.values.forEach(HlsPlayer::release)
        players.clear()
        if (originalsCache.isInitialized()) originals.release()
    }

    private companion object {
        const val CHANNEL = "clara/hls-player"
    }
}

@OptIn(UnstableApi::class)
private class HlsPlayer(
    context: Context,
    private val surface: SurfaceProducer,
    private val channel: MethodChannel,
    private val uri: Uri,
    private val cacheKey: String?,
    private val cache: SimpleCache?,
) : SurfaceProducer.Callback, Player.Listener {
    private val handler = Handler(Looper.getMainLooper())
    private val bandwidthMeter = StartupBandwidthMeter(context)
    private val player = ExoPlayer.Builder(context)
        .setBandwidthMeter(bandwidthMeter)
        .setAudioAttributes(AudioAttributes.DEFAULT, true)
        .setHandleAudioBecomingNoisy(true)
        .build()
    private val updateProgress = Runnable { publishState() }
    private var started = false
    private var startedAtMs = 0L
    private var firstFrameMs: Long? = null
    private var resumed = true
    private var shouldResume = false
    private var released = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val options = call.arguments as? Map<*, *>
                    start(
                        (options?.get("position") as? Number)?.toLong() ?: 0L,
                        options?.get("play") != false,
                    )
                }
                "setPlaying" -> {
                    player.playWhenReady = call.arguments == true && resumed
                    shouldResume = call.arguments == true && !resumed
                }
                "toggle" -> {
                    if (player.playbackState == Player.STATE_ENDED) {
                        player.seekToDefaultPosition()
                        player.play()
                    } else if (player.playWhenReady) {
                        player.pause()
                    } else {
                        player.play()
                    }
                }
                "seek" -> (call.arguments as? Number)?.toLong()?.let { player.seekTo(it) }
                else -> {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
            }
            result.success(null)
        }
    }

    private fun start(position: Long, play: Boolean) {
        if (started) return
        started = true
        startedAtMs = SystemClock.elapsedRealtime()
        surface.setCallback(this)
        player.setVideoSurface(surface.surface)
        player.addListener(this)
        val path = uri.encodedPath!!.substringBeforeLast('/') + "/"
        val source = ResolvingDataSource.Factory(
            DefaultHttpDataSource.Factory().setConnectTimeoutMs(10_000).setReadTimeoutMs(15_000),
        ) { spec ->
            val target = spec.uri
            if (target.scheme != uri.scheme || target.encodedAuthority != uri.encodedAuthority ||
                target.encodedPath?.startsWith(path) != true || target.encodedQuery != uri.encodedQuery
            ) {
                throw IOException("HLS asset is outside the preview stream")
            }
            spec
        }
        val media = if (cacheKey != null) {
            val upstream = cache?.let {
                CacheDataSource.Factory().setCache(it).setUpstreamDataSourceFactory(source)
                    .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
            } ?: source
            val item = MediaItem.Builder().setUri(uri)
                .setCustomCacheKey(cacheKey.ifEmpty { null }).build()
            ProgressiveMediaSource.Factory(upstream).createMediaSource(item)
        } else {
            HlsMediaSource.Factory(source)
                .setPlaylistParserFactory(LowBitrateFirstPlaylistFactory)
                .createMediaSource(MediaItem.fromUri(uri))
        }
        player.setMediaSource(media, position)
        player.playWhenReady = resumed && play
        shouldResume = !resumed && play
        player.prepare()
    }

    override fun onEvents(player: Player, events: Player.Events) = publishState()

    override fun onRenderedFirstFrame() {
        if (firstFrameMs != null || released) return
        firstFrameMs = SystemClock.elapsedRealtime() - startedAtMs
        bandwidthMeter.firstFrameRendered()
        Log.d("ClaraHLS", "First video frame rendered in ${firstFrameMs}ms")
        publishState()
    }

    override fun onPlayerError(error: PlaybackException) {
        if (!released) channel.invokeMethod("error", null)
    }

    private fun publishState() {
        if (!started || released) return
        val size = player.videoSize
        val format = player.videoFormat
        val rotation = format?.rotationDegrees ?: 0
        // The surface can rotate the frame while VideoSize still describes the coded landscape dimensions.
        val displayAspectRatio = if ((rotation == 90 || rotation == 270) &&
            format != null && format.width > 0 && format.height > 0 &&
            format.pixelWidthHeightRatio > 0f
        ) {
            format.height.toDouble() / (format.width * format.pixelWidthHeightRatio)
        } else {
            null
        }
        channel.invokeMethod("state", mapOf(
            "firstFrameMs" to firstFrameMs,
            "width" to (size.width * size.pixelWidthHeightRatio).toDouble(),
            "height" to size.height,
            "rotation" to if (surface.handlesCropAndRotation()) 0 else rotation,
            "displayAspectRatio" to displayAspectRatio,
            "duration" to player.duration.coerceAtLeast(0L),
            "position" to player.currentPosition.coerceAtLeast(0L),
            "bufferedPosition" to player.bufferedPosition.coerceAtLeast(0L),
            "playing" to (player.playWhenReady && player.playbackState != Player.STATE_ENDED),
            "buffering" to (player.playbackState == Player.STATE_BUFFERING),
        ))
        handler.removeCallbacks(updateProgress)
        if (player.isPlaying || player.playbackState == Player.STATE_BUFFERING) handler.postDelayed(updateProgress, 250)
    }

    override fun onSurfaceAvailable() {
        if (!released) player.setVideoSurface(surface.surface)
    }

    override fun onSurfaceCleanup() {
        if (!released) player.clearVideoSurface()
    }

    fun pause() {
        resumed = false
        if (started) {
            shouldResume = player.playWhenReady && player.playbackState != Player.STATE_ENDED
            player.pause()
        }
    }

    fun resume() {
        resumed = true
        if (shouldResume) player.play()
        shouldResume = false
    }

    fun release() {
        released = true
        channel.setMethodCallHandler(null)
        handler.removeCallbacks(updateProgress)
        surface.setCallback(null)
        player.release()
        surface.release()
    }
}

@OptIn(UnstableApi::class)
private class StartupBandwidthMeter(
    private val measured: BandwidthMeter,
) : BandwidthMeter by measured {
    constructor(context: Context) : this(
        DefaultBandwidthMeter.Builder(context)
            .setInitialBitrateEstimate(STARTUP_BITRATE_BPS)
            .build(),
    )

    // Track selection runs on the playback thread, and first-frame events arrive on main.
    @Volatile
    private var startup = true

    override fun getBitrateEstimate(): Long = if (startup) STARTUP_BITRATE_BPS else measured.bitrateEstimate

    fun firstFrameRendered() {
        startup = false
    }

    private companion object {
        const val STARTUP_BITRATE_BPS = 500_000L
    }
}

@OptIn(UnstableApi::class)
private object LowBitrateFirstPlaylistFactory :
    HlsPlaylistParserFactory by DefaultHlsPlaylistParserFactory() {
    override fun createPlaylistParser(): ParsingLoadable.Parser<HlsPlaylist> {
        val parser = DefaultHlsPlaylistParserFactory().createPlaylistParser()
        return ParsingLoadable.Parser { uri, input ->
            val playlist = parser.parse(uri, input)
            if (playlist !is HlsMultivariantPlaylist || playlist.variants.size < 2) {
                return@Parser playlist
            }
            // Media3 loads the first variant playlist to establish the timeline.
            // The initial bandwidth estimate independently selects the opening chunks.
            val sorted = playlist.variants.sortedBy {
                val format = it.format
                if (format.roleFlags and C.ROLE_FLAG_TRICK_PLAY != 0 || format.bitrate <= 0) {
                    Int.MAX_VALUE
                } else {
                    format.bitrate
                }
            }
            if (sorted == playlist.variants) return@Parser playlist
            HlsMultivariantPlaylist(
                playlist.baseUri,
                playlist.tags,
                sorted,
                playlist.videos,
                playlist.audios,
                playlist.subtitles,
                playlist.closedCaptions,
                playlist.muxedAudioFormat,
                playlist.muxedCaptionFormats,
                playlist.hasIndependentSegments,
                playlist.variableDefinitions,
                playlist.sessionKeyDrmInitData,
            )
        }
    }
}
