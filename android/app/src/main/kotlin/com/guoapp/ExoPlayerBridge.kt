package com.guoapp

import android.app.ActivityManager
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.HardwareBuffer
import android.media.ImageReader
import android.media.audiofx.LoudnessEnhancer
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.SparseArray
import android.view.Surface
import androidx.annotation.OptIn
import androidx.annotation.RequiresApi
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DecoderCounters
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private const val DEFAULT_PROGRESS_INTERVAL_MS = 500L
private const val MIN_PROGRESS_INTERVAL_MS = 100L
private const val MAX_PROGRESS_INTERVAL_MS = 5_000L

private const val EPISODE_CACHE_BYTES = 512L * 1024 * 1024

/**
 * 播放器磁盘缓存。只服务播放本身，不进入下载列表，用户看不到任务和进度。
 * 所有播放器实例共用同一份缓存，按最近最少使用淘汰。
 */
@OptIn(UnstableApi::class)
internal object EpisodeCache {
    private var cache: SimpleCache? = null

    @Synchronized
    fun get(context: Context): SimpleCache {
        cache?.let { return it }
        val directory = File(context.applicationContext.cacheDir, "episode-cache")
        val created = SimpleCache(directory, LeastRecentlyUsedCacheEvictor(EPISODE_CACHE_BYTES))
        cache = created
        return created
    }
}

@OptIn(UnstableApi::class)
class ExoPlayerBridge(
    context: Context,
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
) {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, "duanju/exoplayer")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val instances = SparseArray<ExoPlayerInstance>()
    private var nextId = 1
    private var surfaceProducerHandlesCrop: Boolean? = null

    private fun shouldUseImageReaderSurface(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val cached = surfaceProducerHandlesCrop
        if (cached != null) return !cached
        val probe = textures.createSurfaceProducer()
        val handles = probe.handlesCropAndRotation()
        probe.release()
        surfaceProducerHandlesCrop = handles
        return !handles
    }

    init {
        channel.setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, rawResult: MethodChannel.Result) {
        // 通道 handler 任何异常都不能带崩进程：捕获后回错误
        // 给 Dart 走恢复链，严重 Error 落盘留证。回复守卫防
        // 已回复后抛错再回一次（重复回复本身会抛）。
        val replied = java.util.concurrent.atomic.AtomicBoolean(false)
        val result = object : MethodChannel.Result {
            override fun success(value: Any?) {
                if (replied.compareAndSet(false, true)) rawResult.success(value)
            }

            override fun error(code: String, message: String?, details: Any?) {
                if (replied.compareAndSet(false, true)) {
                    rawResult.error(code, message, details)
                }
            }

            override fun notImplemented() {
                if (replied.compareAndSet(false, true)) rawResult.notImplemented()
            }
        }
        try {
            onMethodCallGuarded(call, result)
        } catch (e: Throwable) {
            if (e is OutOfMemoryError || e is StackOverflowError) {
                CrashEvidence.record(appContext, "exo-bridge", e)
            }
            result.error("exo_bridge_error", e.message ?: "播放器通道异常", null)
        }
    }

    private fun onMethodCallGuarded(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "create" -> {
                val id = nextId++
                val software = call.argument<Boolean>("software") == true
                val lowMemory = call.argument<Boolean>("lowMemory") == true || isLowMemoryDevice()
                val useSurfaceView = false
                val instance = ExoPlayerInstance(
                    id = id,
                    context = appContext,
                    textures = textures,
                    handler = mainHandler,
                    software = software,
                    lowMemory = lowMemory,
                    useSurfaceView = useSurfaceView,
                    useImageReader = software && shouldUseImageReaderSurface(),
                    emit = ::emitEvent,
                )
                instances.put(id, instance)
                result.success(
                    mapOf(
                        "id" to id,
                        "textureId" to instance.textureId,
                        "useSurfaceView" to instance.useSurfaceView,
                    ),
                )
            }
            "open" -> withInstance(call, result) { instance ->
                val url = call.argument<String>("url").orEmpty()
                if (url.isEmpty()) {
                    result.error("invalid_url", "缺少播放地址", null)
                    return@withInstance
                }
                val headers = readHeaders(call.argument<Map<*, *>>("headers"))
                val startMs = (call.argument<Number>("startMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                val play = call.argument<Boolean>("play") != false
                val tag = call.argument<String>("tag")
                val cacheKey = call.argument<String>("cacheKey")
                val preCache = call.argument<Boolean>("preCache") != false
                val subtitles = readSubtitles(call.argument<List<*>>("subtitles"))
                instance.open(url, headers, startMs, play, tag, cacheKey, preCache, subtitles)
                result.success(null)
            }
            "setNext" -> withInstance(call, result) { instance ->
                val url = call.argument<String>("url").orEmpty()
                if (url.isEmpty()) {
                    instance.clearNext()
                } else {
                    val headers = readHeaders(call.argument<Map<*, *>>("headers"))
                    val tag = call.argument<String>("tag")
                    val startMs = (call.argument<Number>("startMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                    val cacheKey = call.argument<String>("cacheKey")
                    val preCache = call.argument<Boolean>("preCache") != false
                    val subtitles = readSubtitles(call.argument<List<*>>("subtitles"))
                    instance.setNext(url, headers, tag, startMs, cacheKey, preCache, subtitles)
                }
                result.success(null)
            }
            "clearNext" -> withInstance(call, result) { instance ->
                instance.clearNext()
                result.success(null)
            }
            "advanceNext" -> withInstance(call, result) { instance ->
                val play = call.argument<Boolean>("play") != false
                result.success(instance.advanceNext(play))
            }
            "play" -> withInstance(call, result) { instance ->
                instance.play()
                result.success(null)
            }
            "pause" -> withInstance(call, result) { instance ->
                instance.pause()
                result.success(null)
            }
            "stop" -> withInstance(call, result) { instance ->
                instance.stop()
                result.success(null)
            }
            "seek" -> withInstance(call, result) { instance ->
                val positionMs = (call.argument<Number>("positionMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                instance.seek(positionMs)
                result.success(null)
            }
            "setRate" -> withInstance(call, result) { instance ->
                val rate = (call.argument<Number>("rate")?.toFloat() ?: 1f).coerceIn(0.25f, 8f)
                instance.setRate(rate)
                result.success(null)
            }
            "setVolume" -> withInstance(call, result) { instance ->
                val volume = (call.argument<Number>("volume")?.toFloat() ?: 100f).coerceIn(0f, 200f)
                instance.setVolume(volume)
                result.success(null)
            }
            "setProgressInterval" -> withInstance(call, result) { instance ->
                val intervalMs = call.argument<Number>("intervalMs")?.toLong()
                    ?: DEFAULT_PROGRESS_INTERVAL_MS
                instance.setProgressInterval(intervalMs)
                result.success(null)
            }
            "networkSpeed" -> withInstance(call, result) { instance ->
                result.success(instance.networkSpeed())
            }
            "diagnostics" -> withInstance(call, result) { instance ->
                result.success(instance.diagnostics())
            }
            "dispose" -> {
                val id = call.argument<Int>("id")
                if (id != null) {
                    instances.get(id)?.dispose()
                    instances.remove(id)
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun withInstance(
        call: MethodCall,
        result: MethodChannel.Result,
        action: (ExoPlayerInstance) -> Unit,
    ) {
        val id = call.argument<Int>("id")
        val instance = if (id != null) instances.get(id) else null
        if (instance == null) {
            result.error("missing_player", "播放器实例不存在", null)
            return
        }
        action(instance)
    }

    private fun emitEvent(id: Int, event: MutableMap<String, Any?>) {
        event["id"] = id
        if (Looper.myLooper() == Looper.getMainLooper()) {
            channel.invokeMethod("event", event)
        } else {
            mainHandler.post { channel.invokeMethod("event", event) }
        }
    }

    private fun isLowMemoryDevice(): Boolean {
        val activity = appContext.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        return activity?.isLowRamDevice ?: false
    }

    private fun readHeaders(raw: Map<*, *>?): Map<String, String> {
        if (raw == null || raw.isEmpty()) return emptyMap()
        val headers = LinkedHashMap<String, String>(raw.size)
        for ((key, value) in raw) {
            if (key != null && value != null) {
                headers[key.toString()] = value.toString()
            }
        }
        return headers
    }

    private fun readSubtitles(raw: List<*>?): List<ExternalSubtitle> {
        if (raw.isNullOrEmpty()) return emptyList()
        return raw.mapNotNull { row ->
            val map = row as? Map<*, *> ?: return@mapNotNull null
            val url = map["url"]?.toString().orEmpty()
            if (url.isEmpty()) return@mapNotNull null
            ExternalSubtitle(
                url = url,
                title = map["title"]?.toString().orEmpty(),
                language = map["language"]?.toString().orEmpty(),
                codec = map["codec"]?.toString().orEmpty(),
                isDefault = map["isDefault"] == true,
            )
        }
    }

    internal fun attachSurface(playerId: Int, surface: Surface) {
        instances.get(playerId)?.attachSurface(surface)
    }

    internal fun detachSurface(playerId: Int, surface: Surface) {
        instances.get(playerId)?.detachSurface(surface)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        for (i in 0 until instances.size()) {
            instances.valueAt(i).dispose()
        }
        instances.clear()
    }
}

internal data class ExternalSubtitle(
    val url: String,
    val title: String,
    val language: String,
    val codec: String,
    val isDefault: Boolean,
)

@OptIn(UnstableApi::class)
private class ExoPlayerInstance(
    private val id: Int,
    private val context: Context,
    textures: TextureRegistry,
    private val handler: Handler,
    private val software: Boolean,
    private val lowMemory: Boolean,
    val useSurfaceView: Boolean,
    useImageReader: Boolean,
    private val emit: (Int, MutableMap<String, Any?>) -> Unit,
) : Player.Listener {

    private val surfaceHost: VideoSurfaceHost? =
        if (useSurfaceView) {
            null
        } else if (useImageReader && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ImageReaderSurfaceHost(
                textures = textures,
                handler = handler,
                onCropChanged = ::emitVideoCrop,
                onFrameDelivered = ::handleSurfaceFrameDelivered,
            )
        } else {
            ProducerSurfaceHost(
                textures = textures,
                onAvailable = ::handleSurfaceAvailable,
                onCleanup = ::handleSurfaceCleanup,
            )
        }
    val textureId: Long? = surfaceHost?.textureId

    private val bytesTransferred = AtomicLong(0L)
    private var lastBytes = 0L
    private var lastSpeedAt = SystemClock.elapsedRealtime()
    private var lastSpeedBps = 0L

    private val transferListener = object : TransferListener {
        override fun onTransferInitializing(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {}
        override fun onTransferStart(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {}
        override fun onBytesTransferred(
            source: DataSource,
            dataSpec: DataSpec,
            isNetwork: Boolean,
            bytesTransferred: Int,
        ) {
            if (isNetwork && bytesTransferred > 0) {
                this@ExoPlayerInstance.bytesTransferred.addAndGet(bytesTransferred.toLong())
            }
        }
        override fun onTransferEnd(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {}
    }

    private val httpFactory = DefaultHttpDataSource.Factory()
        .setAllowCrossProtocolRedirects(true)
        .setConnectTimeoutMs(15_000)
        .setReadTimeoutMs(20_000)
        .setTransferListener(transferListener)

    private val dataSourceFactory = DefaultDataSource.Factory(context, httpFactory)
        .setTransferListener(transferListener)

    /** 播放读取统一经过磁盘缓存：看过的分片留在本地，重看或回跳不再走网络。 */
    private val cacheDataSourceFactory = CacheDataSource.Factory()
        .setCache(EpisodeCache.get(context))
        .setUpstreamDataSourceFactory(dataSourceFactory)
        .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

    private val player: ExoPlayer
    private var activeSurface: Surface? = null
    private var needsSurface = true
    private var disposed = false
    private var progressIntervalMs = DEFAULT_PROGRESS_INTERVAL_MS
    private var lastPositionMs = -1L
    private var lastBufferedMs = -1L
    private var lastDurationMs = -1L
    private var lastVideoWidth = 0
    private var lastVideoHeight = 0
    private var lastVideoRotation = 0
    private var currentTag: String? = null
    private var nextTag: String? = null
    private var nextStartMs = 0L
    private var currentUrl: String? = null
    private var currentCacheKey: String? = null
    private var currentHeaders: Map<String, String> = emptyMap()
    private var nextUrl: String? = null
    private var nextCacheKey: String? = null
    private var nextHeaders: Map<String, String> = emptyMap()
    private var hasPlayableVideoTrack = false
    private var unsupportedVideoReported = false
    private var videoFrameObserved = false
    private var renderedCountersRef: DecoderCounters? = null
    private var renderedFramesBaseline = 0
    private var firstFrameWatchdogArmed = false

    private val firstFrameWatchdog = Runnable {
        firstFrameWatchdogArmed = false
        if (disposed ||
            videoFrameObserved ||
            !hasPlayableVideoTrack ||
            needsSurface ||
            !player.isPlaying ||
            player.playbackState != Player.STATE_READY
        ) {
            return@Runnable
        }
        if (hasNewRenderedFrame()) {
            videoFrameObserved = true
            return@Runnable
        }
        emit(id, mutableMapOf("type" to "error", "message" to "NO_VIDEO_FRAME_RENDERED"))
    }

    private val progressPoller = object : Runnable {
        override fun run() {
            if (disposed) return
            emitProgress(force = false)
            if (shouldPollProgress()) {
                handler.postDelayed(this, progressIntervalMs)
            }
        }
    }

    init {
        val renderersFactory = DefaultRenderersFactory(context)
            .setEnableDecoderFallback(true)
            .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_OFF)
            .forceEnableMediaCodecAsynchronousQueueing()
        if (software) {
            renderersFactory.setMediaCodecSelector(SoftwarePreferredCodecSelector)
        }
        // 起播/再缓冲门槛压低（305 借鉴 Mnyyds/guoapp）：
        // bufferForPlayback 500→200ms、再缓冲 2500→800ms，
        // 首帧与卡顿恢复更快出画。代价是弱网下缓冲垫更薄、
        // 再缓冲次数可能变多，靠持续缓冲 10 秒看门狗提前
        // 换线兜底；弱网真机对比待验（见 305 汇报）。
        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                if (lowMemory) 15_000 else 30_000,
                if (lowMemory) 45_000 else 90_000,
                200,
                800,
            )
            .setTargetBufferBytes(if (lowMemory) 24 * 1024 * 1024 else 64 * 1024 * 1024)
            .setPrioritizeTimeOverSizeThresholds(true)
            .setBackBuffer(if (lowMemory) 5_000 else 10_000, true)
            .build()

        player = ExoPlayer.Builder(context, renderersFactory)
            .setLoadControl(loadControl)
            .setMediaSourceFactory(DefaultMediaSourceFactory(cacheDataSourceFactory))
            .setVideoChangeFrameRateStrategy(C.VIDEO_CHANGE_FRAME_RATE_STRATEGY_ONLY_IF_SEAMLESS)
            .build()

        val initialSurface = surfaceHost?.surface
        if (initialSurface != null) {
            activeSurface = initialSurface
            player.setVideoSurface(initialSurface)
            needsSurface = false
        } else {
            needsSurface = true
        }
        player.addListener(this)
    }

    // preCache 参数保留通道兼容但不再启动 PreCacheHelper：
    // 它与播放共用同一 SimpleCache+cacheKey 双路拉同一集，
    // 真机多次出现播放数秒闪退回桌面（先是回环代理源、后是
    // Python 爬虫直链源）。提前量由 Go 流代理预取（下一集
    // 首段）+ ExoPlayer 自身缓冲承担，不再叠第二路拉流。
    fun open(
        url: String,
        headers: Map<String, String>,
        startMs: Long,
        play: Boolean,
        tag: String?,
        cacheKey: String? = null,
        @Suppress("UNUSED_PARAMETER") preCache: Boolean = true,
        subtitles: List<ExternalSubtitle> = emptyList(),
    ) {
        if (disposed) return
        currentHeaders = headers
        nextHeaders = emptyMap()
        applyHeaders(headers)
        resetVideoTrackState()
        surfaceHost?.resetCrop()
        lastPositionMs = -1L
        lastBufferedMs = -1L
        lastDurationMs = -1L
        lastVideoWidth = 0
        lastVideoHeight = 0
        lastVideoRotation = 0
        currentTag = tag
        currentUrl = url
        currentCacheKey = cacheKey
        nextUrl = null
        nextCacheKey = null
        nextTag = null
        nextStartMs = 0L
        val item = buildMediaItem(url, tag, cacheKey, subtitles)
        player.setMediaItem(item, startMs)
        player.playWhenReady = play
        player.prepare()
        emit(
            id,
            hashMapOf(
                "type" to "state",
                "playing" to play,
                "completed" to false,
                "buffering" to true,
                "positionMs" to startMs,
                "bufferedMs" to startMs,
                "durationMs" to 0L,
            ),
        )
        updateProgressPolling()
    }

    fun setNext(
        url: String,
        headers: Map<String, String>,
        tag: String?,
        startMs: Long = 0L,
        cacheKey: String? = null,
        @Suppress("UNUSED_PARAMETER") preCache: Boolean = true,
        subtitles: List<ExternalSubtitle> = emptyList(),
    ) {
        if (disposed || player.mediaItemCount == 0) return
        // 下一集预加载分片要用它的头；与当前集共用一个
        // httpFactory 是 Media3 的限制（无 per-item 头），
        // 同剧下一集头通常一致。clearNext 时恢复当前集的头。
        nextHeaders = headers
        applyHeaders(headers)
        nextUrl = url
        nextCacheKey = cacheKey
        nextTag = tag
        nextStartMs = startMs.coerceAtLeast(0L)
        val currentIndex = player.currentMediaItemIndex
        val nextIndex = currentIndex + 1
        while (player.mediaItemCount > nextIndex) {
            player.removeMediaItem(player.mediaItemCount - 1)
        }
        player.addMediaItem(buildMediaItem(url, tag, cacheKey, subtitles))
    }

    fun clearNext() {
        nextUrl = null
        nextCacheKey = null
        nextTag = null
        nextStartMs = 0L
        nextHeaders = emptyMap()
        // setNext 已把下一集的头写进共用 httpFactory，
        // 丢弃队列后当前集后续分片不能继续带下一集的头。
        if (!disposed) applyHeaders(currentHeaders)
        if (disposed || player.mediaItemCount <= 1) return
        val currentIndex = player.currentMediaItemIndex
        val nextIndex = currentIndex + 1
        while (player.mediaItemCount > nextIndex) {
            player.removeMediaItem(player.mediaItemCount - 1)
        }
    }

    fun advanceNext(play: Boolean): Boolean {
        if (disposed || !player.hasNextMediaItem()) return false
        val nextIndex = player.nextMediaItemIndex
        val startMs = nextStartMs
        nextStartMs = 0L
        nextTag = null
        if (startMs > 0L) {
            player.seekTo(nextIndex, startMs)
        } else {
            player.seekToNextMediaItem()
        }
        player.playWhenReady = play
        if (player.playbackState == Player.STATE_IDLE) {
            player.prepare()
        }
        emitProgress(force = true)
        updateProgressPolling()
        return true
    }

    fun play() {
        if (disposed) return
        val wasPlaying = player.isPlaying
        if (player.playbackState == Player.STATE_ENDED) {
            player.seekTo(0L)
        }
        player.playWhenReady = true
        player.play()
        if (wasPlaying == player.isPlaying) {
            emitProgress(force = true)
            updateProgressPolling()
        }
    }

    fun pause() {
        if (disposed) return
        val wasPlaying = player.isPlaying
        player.pause()
        if (wasPlaying == player.isPlaying) {
            emitProgress(force = true)
            updateProgressPolling()
        }
    }

    fun stop() {
        if (disposed) return
        handler.removeCallbacks(progressPoller)
        resetVideoTrackState()
        player.stop()
        player.clearMediaItems()
        currentTag = null
        currentUrl = null
        currentCacheKey = null
        currentHeaders = emptyMap()
        nextUrl = null
        nextCacheKey = null
        nextTag = null
        nextStartMs = 0L
        nextHeaders = emptyMap()
        applyHeaders(emptyMap())
        lastPositionMs = -1L
        lastBufferedMs = -1L
        lastDurationMs = -1L
        emit(
            id,
            hashMapOf(
                "type" to "state",
                "playing" to false,
                "completed" to false,
                "buffering" to false,
                "positionMs" to 0L,
                "bufferedMs" to 0L,
                "durationMs" to 0L,
            ),
        )
    }

    fun seek(positionMs: Long) {
        if (disposed) return
        player.seekTo(positionMs)
        emitProgress(force = true)
        updateProgressPolling()
    }

    fun setRate(rate: Float) {
        if (disposed || !rate.isFinite() || rate <= 0f) return
        player.playbackParameters = PlaybackParameters(rate)
        emit(id, hashMapOf("type" to "rate", "rate" to rate.toDouble()))
    }

    private var loudnessEnhancer: LoudnessEnhancer? = null
    private var loudnessEnhancerFailed = false

    // 会话创建时就按记忆音量 setVolume，此时 audioSessionId
    // 还是 UNSET，增益建不起来；记住待补增益，READY 后补上，
    // 否则 >100% 音量首播静默只有 100%、Dart 侧却显示 150%。
    private var pendingGainMb = 0

    fun setVolume(volume: Float) {
        if (disposed) return
        // ExoPlayer.volume 只能 0–1；超过 100% 的部分用 LoudnessEnhancer
        // 在音频会话上加增益（200% 约 +6dB = 602mB）。个别设备不支持
        // 音效时静默降级为 100%，不影响正常播放。
        player.volume = (min(volume, 100f) / 100f).coerceIn(0f, 1f)
        val gainMb = if (volume > 100f) {
            (2000.0 * log10((volume / 100f).toDouble())).roundToInt()
        } else {
            0
        }
        applyLoudnessGain(gainMb)
        emit(id, hashMapOf("type" to "volume", "volume" to volume.toDouble()))
    }

    private fun applyLoudnessGain(gainMb: Int) {
        pendingGainMb = gainMb
        if (gainMb <= 0) {
            try {
                loudnessEnhancer?.enabled = false
            } catch (_: Exception) {
            }
            return
        }
        if (loudnessEnhancerFailed) return
        try {
            val enhancer = loudnessEnhancer ?: run {
                val sessionId = player.audioSessionId
                if (sessionId == C.AUDIO_SESSION_ID_UNSET) return
                LoudnessEnhancer(sessionId).also { loudnessEnhancer = it }
            }
            enhancer.setTargetGain(gainMb)
            enhancer.enabled = true
        } catch (_: Exception) {
            loudnessEnhancerFailed = true
            try {
                loudnessEnhancer?.release()
            } catch (_: Exception) {
            }
            loudnessEnhancer = null
        }
    }

    fun setProgressInterval(intervalMs: Long) {
        if (disposed) return
        progressIntervalMs = intervalMs.coerceIn(MIN_PROGRESS_INTERVAL_MS, MAX_PROGRESS_INTERVAL_MS)
        updateProgressPolling()
    }

    fun attachSurface(surface: Surface) {
        if (disposed || !useSurfaceView || !surface.isValid) return
        if (activeSurface === surface) return
        activeSurface = surface
        needsSurface = false
        player.setVideoSurface(surface)
        updateFirstFrameWatchdog()
    }

    fun detachSurface(surface: Surface) {
        if (disposed || !useSurfaceView) return
        if (activeSurface !== surface) return
        cancelFirstFrameWatchdog()
        activeSurface = null
        needsSurface = true
        player.clearVideoSurface(surface)
    }

    fun networkSpeed(): Long {
        val now = SystemClock.elapsedRealtime()
        val total = bytesTransferred.get()
        val elapsed = now - lastSpeedAt
        if (elapsed >= 250L) {
            val delta = (total - lastBytes).coerceAtLeast(0L)
            lastSpeedBps = delta * 1000L / elapsed
            lastBytes = total
            lastSpeedAt = now
        }
        return lastSpeedBps
    }

    fun diagnostics(): Map<String, Any?> {
        val video = player.videoFormat
        val audio = player.audioFormat
        val decoder = player.videoDecoderCounters
        return mapOf(
            "backend" to "exoplayer",
            "software" to software,
            "lowMemory" to lowMemory,
            "videoCodec" to (video?.sampleMimeType ?: "none"),
            "audioCodec" to (audio?.sampleMimeType ?: "none"),
            "fps" to (video?.frameRate?.takeIf { it > 0f }?.toDouble() ?: 0.0),
            "width" to lastVideoWidth,
            "height" to lastVideoHeight,
            "droppedFrames" to (decoder?.droppedBufferCount ?: 0),
            "renderedFrames" to (decoder?.renderedOutputBufferCount ?: 0),
        )
    }

    private fun applyHeaders(headers: Map<String, String>) {
        // 无条件重置：空头也要清掉上一集/上一站的 UA 与
        // Referer/Cookie，否则换源后新集继续带旧头，
        // 轻则 403、重则把凭据发给别的站。
        val filtered = LinkedHashMap<String, String>()
        var userAgent: String? = null
        for ((key, value) in headers) {
            if (value.isEmpty()) continue
            if (key.equals("User-Agent", ignoreCase = true)) {
                userAgent = value
            } else {
                filtered[key] = value
            }
        }
        httpFactory.setUserAgent(userAgent)
        httpFactory.setDefaultRequestProperties(filtered)
    }

    private fun buildMediaItem(
        url: String,
        tag: String?,
        cacheKey: String? = null,
        subtitles: List<ExternalSubtitle> = emptyList(),
    ): MediaItem {
        val uri = if (url.startsWith("/")) Uri.fromFile(File(url)) else Uri.parse(url)
        val builder = MediaItem.Builder().setUri(uri)
        if (!tag.isNullOrEmpty()) {
            builder.setMediaId(tag)
        }
        // 稳定 cache key（剧 id+集号+清晰度）：播放地址是带会话 token 的
        // 本地代理 URL，每次解析都不同，用 URL 作 key 整集缓存永远命中不了。
        if (!cacheKey.isNullOrEmpty()) {
            builder.setCustomCacheKey(cacheKey)
        }
        if (subtitles.isNotEmpty()) {
            builder.setSubtitleConfigurations(
                subtitles.mapIndexed { index, subtitle ->
                    MediaItem.SubtitleConfiguration.Builder(Uri.parse(subtitle.url))
                        .setMimeType(subtitleMimeType(subtitle.codec, subtitle.url))
                        .setLanguage(subtitle.language.ifEmpty { null })
                        .setLabel(subtitle.title.ifEmpty { null })
                        .setSelectionFlags(
                            if (index == 0 || subtitle.isDefault) {
                                C.SELECTION_FLAG_DEFAULT
                            } else {
                                0
                            },
                        )
                        .build()
                },
            )
        }
        return builder.build()
    }

    private fun shouldPollProgress(): Boolean {
        return !disposed && (player.isPlaying || player.playbackState == Player.STATE_BUFFERING)
    }

    private fun updateProgressPolling() {
        handler.removeCallbacks(progressPoller)
        if (shouldPollProgress()) {
            handler.postDelayed(progressPoller, progressIntervalMs)
        }
    }

    private fun hasNewRenderedFrame(): Boolean {
        if (surfaceHost?.tracksFrameDelivery == true) return false
        val counters = player.videoDecoderCounters ?: return false
        return if (counters === renderedCountersRef) {
            counters.renderedOutputBufferCount > renderedFramesBaseline
        } else {
            counters.renderedOutputBufferCount > 0
        }
    }

    private fun cancelFirstFrameWatchdog() {
        if (firstFrameWatchdogArmed) {
            handler.removeCallbacks(firstFrameWatchdog)
            firstFrameWatchdogArmed = false
        }
    }

    private fun resetVideoTrackState() {
        cancelFirstFrameWatchdog()
        hasPlayableVideoTrack = false
        unsupportedVideoReported = false
        videoFrameObserved = false
        val counters = player.videoDecoderCounters
        renderedCountersRef = counters
        renderedFramesBaseline = counters?.renderedOutputBufferCount ?: 0
    }

    private fun updateFirstFrameWatchdog() {
        if (disposed ||
            videoFrameObserved ||
            !hasPlayableVideoTrack ||
            needsSurface ||
            !player.isPlaying ||
            player.playbackState != Player.STATE_READY
        ) {
            cancelFirstFrameWatchdog()
            return
        }
        if (hasNewRenderedFrame()) {
            videoFrameObserved = true
            cancelFirstFrameWatchdog()
            return
        }
        if (!firstFrameWatchdogArmed) {
            firstFrameWatchdogArmed = true
            handler.postDelayed(firstFrameWatchdog, 4_000L)
        }
    }

    private fun isVideoTrackGroup(group: Tracks.Group): Boolean {
        if (group.type != C.TRACK_TYPE_VIDEO) return false
        for (i in 0 until group.length) {
            val mime = group.getTrackFormat(i).sampleMimeType
            if (mime == null || !mime.startsWith("image/")) return true
        }
        return false
    }

    private fun emitProgress(force: Boolean) {
        if (disposed) return
        if (!videoFrameObserved && hasPlayableVideoTrack && hasNewRenderedFrame()) {
            videoFrameObserved = true
            cancelFirstFrameWatchdog()
        }
        val positionMs = player.currentPosition.coerceAtLeast(0L)
        val bufferedMs = player.bufferedPosition.coerceAtLeast(positionMs)
        val rawDuration = player.duration
        val durationMs = if (rawDuration != C.TIME_UNSET && rawDuration >= 0L) rawDuration else 0L
        if (!force &&
            positionMs == lastPositionMs &&
            bufferedMs == lastBufferedMs &&
            durationMs == lastDurationMs
        ) {
            return
        }
        lastPositionMs = positionMs
        lastBufferedMs = bufferedMs
        lastDurationMs = durationMs
        emit(
            id,
            hashMapOf(
                "type" to "progress",
                "positionMs" to positionMs,
                "bufferedMs" to bufferedMs,
                "durationMs" to durationMs,
            ),
        )
    }

    private fun emitVideoCrop(left: Double, top: Double, right: Double, bottom: Double) {
        if (disposed) return
        emit(
            id,
            hashMapOf(
                "type" to "videoCrop",
                "left" to left,
                "top" to top,
                "right" to right,
                "bottom" to bottom,
            ),
        )
    }

    private fun emitVideoSize(size: VideoSize) {
        if (disposed) return
        val rawWidth = size.width
        val rawHeight = size.height
        if (rawWidth <= 0 || rawHeight <= 0) return
        var width = rawWidth
        val height = rawHeight
        val par = size.pixelWidthHeightRatio
        if (par > 0f && par != 1f) {
            width = max(1, (width * par).roundToInt())
        }
        val handlesCropAndRotation = surfaceHost?.handlesCropAndRotation ?: true
        val rotation = if (!handlesCropAndRotation) {
            val raw = player.videoFormat?.rotationDegrees ?: 0
            if (raw == 0 || raw == 90 || raw == 180 || raw == 270) raw else 0
        } else {
            0
        }
        surfaceHost?.setSize(rawWidth, rawHeight)
        if (width == lastVideoWidth && height == lastVideoHeight && rotation == lastVideoRotation) {
            return
        }
        lastVideoWidth = width
        lastVideoHeight = height
        lastVideoRotation = rotation
        emit(
            id,
            hashMapOf(
                "type" to "videoSize",
                "width" to width,
                "height" to height,
                "rotation" to rotation,
            ),
        )
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        if (disposed) return
        val buffering = playbackState == Player.STATE_BUFFERING
        val completed = playbackState == Player.STATE_ENDED
        emitProgress(force = true)
        emit(
            id,
            hashMapOf(
                "type" to "playbackState",
                "buffering" to buffering,
                "completed" to completed,
                "playing" to player.isPlaying,
            ),
        )
        updateProgressPolling()
        updateFirstFrameWatchdog()
        if (playbackState == Player.STATE_READY) {
            if (pendingGainMb > 0 && loudnessEnhancer == null) {
                applyLoudnessGain(pendingGainMb)
            }
            }
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        if (disposed) return
        emit(id, hashMapOf("type" to "playing", "playing" to isPlaying))
        emitProgress(force = true)
        updateProgressPolling()
        updateFirstFrameWatchdog()
    }

    override fun onRenderedFirstFrame() {
        if (disposed || surfaceHost?.tracksFrameDelivery == true) return
        videoFrameObserved = true
        cancelFirstFrameWatchdog()
    }

    private fun handleSurfaceFrameDelivered() {
        if (disposed) return
        videoFrameObserved = true
        cancelFirstFrameWatchdog()
    }

    override fun onVideoSizeChanged(videoSize: VideoSize) {
        emitVideoSize(videoSize)
    }

    private fun subtitleMimeType(codec: String, url: String): String {
        val value = codec.lowercase().ifEmpty {
            url.substringBefore('?').substringAfterLast('.', "").lowercase()
        }
        return when (value) {
            "srt", "subrip" -> MimeTypes.APPLICATION_SUBRIP
            "ass", "ssa" -> MimeTypes.TEXT_SSA
            "vtt", "webvtt" -> MimeTypes.TEXT_VTT
            "ttml", "xml" -> MimeTypes.APPLICATION_TTML
            else -> MimeTypes.APPLICATION_SUBRIP
        }
    }

    override fun onCues(cueGroup: CueGroup) {
        if (disposed) return
        val lines = cueGroup.cues.mapNotNull { cue ->
            cue.text?.toString()?.trim()?.takeIf { it.isNotEmpty() }
        }
        emit(id, hashMapOf("type" to "subtitle", "lines" to lines))
    }

    override fun onTracksChanged(tracks: Tracks) {
        if (disposed) return
        var hasAnyVideo = false
        var hasPlayableVideo = false
        var hasAudio = false
        val unsupportedVideoCodecs = LinkedHashSet<String>()
        for (group in tracks.groups) {
            when (group.type) {
                C.TRACK_TYPE_VIDEO -> {
                    if (!isVideoTrackGroup(group)) continue
                    hasAnyVideo = true
                    if (group.isSelected || group.isSupported(true)) {
                        hasPlayableVideo = true
                    } else {
                        for (i in 0 until group.length) {
                            group.getTrackFormat(i).sampleMimeType
                                ?.takeIf { it.isNotEmpty() }
                                ?.let { unsupportedVideoCodecs.add(it) }
                        }
                    }
                }
                C.TRACK_TYPE_AUDIO -> {
                    if (group.isSelected || group.isSupported(true)) {
                        hasAudio = true
                    }
                }
            }
        }
        hasPlayableVideoTrack = hasPlayableVideo
        if (hasAnyVideo && !hasPlayableVideo) {
            cancelFirstFrameWatchdog()
            if (!unsupportedVideoReported) {
                unsupportedVideoReported = true
                val detail = if (unsupportedVideoCodecs.isEmpty()) {
                    "UNSUPPORTED_VIDEO_TRACK"
                } else {
                    "UNSUPPORTED_VIDEO_TRACK: ${unsupportedVideoCodecs.joinToString(",")}"
                }
                emit(id, hashMapOf("type" to "error", "message" to detail))
            }
            return
        }
        emit(
            id,
            hashMapOf(
                "type" to "tracks",
                "hasVideo" to hasPlayableVideo,
                "hasAudio" to hasAudio,
            ),
        )
        emitVideoSize(player.videoSize)
        updateFirstFrameWatchdog()
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        if (disposed || mediaItem == null) return
        val nextItemTag = mediaItem.mediaId
        if ((nextItemTag != currentTag || nextUrl != null) &&
            (reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO ||
                reason == Player.MEDIA_ITEM_TRANSITION_REASON_SEEK)
        ) {
            var autoSeekMs = 0L
            if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO) {
                if (nextTag == nextItemTag && nextStartMs > 0L) {
                    autoSeekMs = nextStartMs
                }
                nextTag = null
                nextStartMs = 0L
            } else if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_SEEK &&
                nextTag == nextItemTag
            ) {
                nextTag = null
                nextStartMs = 0L
            }
                currentTag = nextItemTag
            currentUrl = nextUrl ?: mediaItem.localConfiguration?.uri?.toString()
            currentCacheKey = nextCacheKey ?: mediaItem.localConfiguration?.customCacheKey
            currentHeaders = nextHeaders
            nextUrl = null
            nextCacheKey = null
            nextHeaders = emptyMap()
            resetVideoTrackState()
            surfaceHost?.resetCrop()
            val currentIndex = player.currentMediaItemIndex
            if (currentIndex > 0) {
                player.removeMediaItems(0, currentIndex)
            }
            if (autoSeekMs > 0L) {
                val duration = player.duration
                if (duration == C.TIME_UNSET || autoSeekMs < duration - 5_000L) {
                    player.seekTo(autoSeekMs)
                }
            }
            lastPositionMs = -1L
            lastBufferedMs = -1L
            lastDurationMs = -1L
            emit(
                id,
                hashMapOf(
                    "type" to "transition",
                    "tag" to nextItemTag,
                    "auto" to (reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO),
                ),
            )
            emitProgress(force = true)
            updateProgressPolling()
        }
    }

    override fun onPlayerError(error: PlaybackException) {
        if (disposed) return
        if (error.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW) {
            player.seekToDefaultPosition()
            player.prepare()
            return
        }
        val detail = buildString {
            append(error.errorCodeName)
            error.message?.takeIf { it.isNotEmpty() }?.let {
                append(": ")
                append(it)
            }
            error.cause?.message?.takeIf { it.isNotEmpty() }?.let {
                append(" (")
                append(it)
                append(')')
            }
        }
        emit(id, hashMapOf("type" to "error", "message" to detail))
    }

    private fun handleSurfaceAvailable() {
        if (disposed || !needsSurface) return
        val surface = surfaceHost?.surface ?: return
        activeSurface = surface
        player.setVideoSurface(surface)
        needsSurface = false
        updateFirstFrameWatchdog()
    }

    private fun handleSurfaceCleanup() {
        if (disposed) return
        cancelFirstFrameWatchdog()
        val surface = activeSurface
        activeSurface = null
        if (surface != null) {
            player.clearVideoSurface(surface)
        } else {
            player.clearVideoSurface()
        }
        needsSurface = true
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        handler.removeCallbacks(progressPoller)
        cancelFirstFrameWatchdog()
        player.removeListener(this)
        try {
            loudnessEnhancer?.release()
        } catch (_: Exception) {
        }
        loudnessEnhancer = null
        activeSurface = null
        player.clearVideoSurface()
        player.release()
        surfaceHost?.release()
    }
}

private interface VideoSurfaceHost {
    val textureId: Long
    val surface: Surface?
    val handlesCropAndRotation: Boolean
    val tracksFrameDelivery: Boolean
    fun setSize(width: Int, height: Int)
    fun resetCrop()
    fun release()
}

private class ProducerSurfaceHost(
    textures: TextureRegistry,
    private val onAvailable: () -> Unit,
    private val onCleanup: () -> Unit,
) : VideoSurfaceHost, TextureRegistry.SurfaceProducer.Callback {
    private val producer: TextureRegistry.SurfaceProducer = textures.createSurfaceProducer()

    init {
        producer.setCallback(this)
    }

    override val textureId: Long = producer.id()
    override val surface: Surface?
        get() = producer.surface
    override val handlesCropAndRotation: Boolean = producer.handlesCropAndRotation()
    override val tracksFrameDelivery: Boolean = false

    override fun setSize(width: Int, height: Int) {
        producer.setSize(width, height)
    }

    override fun resetCrop() {}

    override fun onSurfaceAvailable() = onAvailable()

    override fun onSurfaceCleanup() = onCleanup()

    override fun release() {
        producer.setCallback(null)
        producer.release()
    }
}

@RequiresApi(Build.VERSION_CODES.Q)
private class ImageReaderSurfaceHost(
    textures: TextureRegistry,
    handler: Handler,
    private val onCropChanged: (Double, Double, Double, Double) -> Unit,
    private val onFrameDelivered: () -> Unit,
) : VideoSurfaceHost {
    private val entry: TextureRegistry.ImageTextureEntry = textures.createImageTexture()
    private val reader: ImageReader = createImageReader()
    private val pushedImages = ArrayDeque<android.media.Image>()
    private var released = false
    private var cropDirty = true
    private var expectedWidth = 0
    private var expectedHeight = 0
    private var lastImageWidth = 0
    private var lastImageHeight = 0
    private var lastCropRect: Rect? = null
    private var lastLeft = 0.0
    private var lastTop = 0.0
    private var lastRight = 1.0
    private var lastBottom = 1.0

    init {
        reader.setOnImageAvailableListener({ currentReader ->
            val image = try {
                currentReader.acquireLatestImage()
            } catch (_: IllegalStateException) {
                null
            } ?: return@setOnImageAvailableListener
            if (released) {
                image.close()
                return@setOnImageAvailableListener
            }
            val crop = image.cropRect
            if (cropDirty ||
                image.width != lastImageWidth ||
                image.height != lastImageHeight ||
                crop != lastCropRect
            ) {
                cropDirty = false
                lastImageWidth = image.width
                lastImageHeight = image.height
                lastCropRect = Rect(crop)
                val buffer = image.hardwareBuffer
                val bufferWidth = buffer?.width ?: image.width
                val bufferHeight = buffer?.height ?: image.height
                buffer?.close()
                updateCrop(bufferWidth, bufferHeight, crop)
            }
            entry.pushImage(image)
            onFrameDelivered()
            pushedImages.addLast(image)
            while (pushedImages.size > MAX_IN_FLIGHT_IMAGES) {
                runCatching { pushedImages.removeFirst().close() }
            }
        }, handler)
    }

    override val textureId: Long = entry.id()
    override val surface: Surface
        get() = reader.surface
    override val handlesCropAndRotation: Boolean = false
    override val tracksFrameDelivery: Boolean = true

    override fun setSize(width: Int, height: Int) {
        if (expectedWidth == width && expectedHeight == height) return
        expectedWidth = width
        expectedHeight = height
        cropDirty = true
    }

    override fun resetCrop() {
        expectedWidth = 0
        expectedHeight = 0
        lastImageWidth = 0
        lastImageHeight = 0
        lastCropRect = null
        cropDirty = true
    }

    private fun updateCrop(bufferWidth: Int, bufferHeight: Int, crop: Rect) {
        if (bufferWidth <= 0 || bufferHeight <= 0) return
        var leftPx = crop.left.coerceIn(0, bufferWidth - 1)
        var topPx = crop.top.coerceIn(0, bufferHeight - 1)
        var rightPx = crop.right.coerceIn(leftPx + 1, bufferWidth)
        var bottomPx = crop.bottom.coerceIn(topPx + 1, bufferHeight)
        if (leftPx == 0 && rightPx == bufferWidth && expectedWidth in 1 until bufferWidth) {
            rightPx = expectedWidth
        }
        if (topPx == 0 && bottomPx == bufferHeight && expectedHeight in 1 until bufferHeight) {
            bottomPx = expectedHeight
        }
        val left = if (leftPx > 0) ((leftPx + 1.0) / bufferWidth).coerceIn(0.0, 0.99) else 0.0
        val top = if (topPx > 0) ((topPx + 1.0) / bufferHeight).coerceIn(0.0, 0.99) else 0.0
        val right = if (rightPx < bufferWidth) ((rightPx - 1.0) / bufferWidth).coerceIn(left + 0.01, 1.0) else 1.0
        val bottom = if (bottomPx < bufferHeight) ((bottomPx - 1.0) / bufferHeight).coerceIn(top + 0.01, 1.0) else 1.0
        if (left == lastLeft && top == lastTop && right == lastRight && bottom == lastBottom) {
            return
        }
        lastLeft = left
        lastTop = top
        lastRight = right
        lastBottom = bottom
        onCropChanged(left, top, right, bottom)
    }

    override fun release() {
        if (released) return
        released = true
        reader.setOnImageAvailableListener(null, null)
        entry.release()
        while (pushedImages.isNotEmpty()) {
            runCatching { pushedImages.removeFirst().close() }
        }
        reader.close()
    }

    private fun createImageReader(): ImageReader {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ImageReader.Builder(1, 1)
                .setMaxImages(MAX_READER_IMAGES)
                .setImageFormat(ImageFormat.PRIVATE)
                .setUsage(HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE)
                .build()
        } else {
            ImageReader.newInstance(
                1,
                1,
                ImageFormat.PRIVATE,
                MAX_READER_IMAGES,
                HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE,
            )
        }
    }

    private companion object {
        const val MAX_IN_FLIGHT_IMAGES = 4
        const val MAX_READER_IMAGES = 8
    }
}

@OptIn(UnstableApi::class)
private object SoftwarePreferredCodecSelector : MediaCodecSelector {
    override fun getDecoderInfos(
        mimeType: String,
        requiresSecureDecoder: Boolean,
        requiresTunnelingDecoder: Boolean,
    ): MutableList<MediaCodecInfo> {
        val all = MediaCodecSelector.DEFAULT.getDecoderInfos(
            mimeType,
            requiresSecureDecoder,
            requiresTunnelingDecoder,
        )
        val software = all.filter { info ->
            val name = info.name.lowercase()
            name.startsWith("c2.android.") || name.startsWith("omx.google.") || info.softwareOnly
        }
        return if (software.isNotEmpty()) software.toMutableList() else all.toMutableList()
    }
}
