package com.matehfields.organessonium.streaming

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.os.Handler
import android.os.Looper
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.IOException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** A video_player adapter with a native, random-access, RAM-only source. */
class VideoStreamPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ComponentCallbacks2 {
    private lateinit var binding: FlutterPlugin.FlutterPluginBinding
    private lateinit var channel: MethodChannel
    private val main = Handler(Looper.getMainLooper())
    private val players = mutableMapOf<Long, Playback>()
    private var nextId = 1_000_000_000L
    private var attached = false
    private var mixWithOthers = false
    override fun onAttachedToEngine(value: FlutterPlugin.FlutterPluginBinding) {
        binding = value
        attached = true
        channel = MethodChannel(value.binaryMessenger, "organessonium/video")
        channel.setMethodCallHandler(this)
        value.applicationContext.registerComponentCallbacks(this)
    }
    override fun onDetachedFromEngine(value: FlutterPlugin.FlutterPluginBinding) {
        attached = false
        players.values.toList().forEach { it.close() }
        players.clear()
        channel.setMethodCallHandler(null)
        value.applicationContext.unregisterComponentCallbacks(this)
    }
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            if (call.method == "init") {
                players.values.toList().forEach { it.close() }
                players.clear()
                result.success(null)
                return
            }
            if (call.method == "create") {
                val id = nextId++
                val sessionId = call.argument<String>("session") ?: error("Missing video session")
                val rawChunks = call.argument<List<Map<String, Any>>>("chunks") ?: error("Missing video chunks")
                val chunks = rawChunks.map { c -> VideoChunk(c["name"] as String, c["url"] as String,
                    (c["attachmentBytes"] as Number).toLong(), (c["plaintextBytes"] as Number).toLong(),
                    c["sha256"] as String?) }
                val surface = binding.textureRegistry.createSurfaceProducer()
                var session: NativeVideoStreamSession? = null
                try {
                    session = NativeVideoStreamSession(chunks, call.argument<ByteArray>("key"),
                        call.argument<ByteArray>("salt"), call.argument<Int>("role") ?: 1,
                        call.argument<Int>("prefetch") ?: 1,
                        { index -> refresh(sessionId, index) },
                        { event -> main.post { players[id]?.emit(event) } })
                    val playback = Playback(id, session, surface)
                    players[id] = playback
                    playback.prepare(call.argument<String>("mimeType") ?: "video/mp4")
                    result.success(mapOf("playerId" to id, "textureId" to surface.id()))
                } catch (error: Exception) {
                    players.remove(id)?.close() ?: run { session?.close(); surface.release() }
                    throw error
                }
                return
            }
            if (call.method == "mix") {
                mixWithOthers = call.argument<Boolean>("mix") ?: false
                players.values.forEach { it.applyAudioFocus() }
                result.success(null)
                return
            }
            val id = (call.argument<Number>("playerId") ?: error("Missing player")).toLong()
            val playback = players[id]
            if (call.method == "dispose") {
                players.remove(id)?.close()
                result.success(null)
                return
            }
            if (playback == null) throw IOException("Video session is closed")
            when (call.method) {
                "play" -> playback.player.play()
                "pause" -> { playback.session.setPlaying(false); playback.player.pause() }
                "seek" -> { playback.session.seek(); playback.player.seekTo((call.argument<Number>("position")!!).toLong()) }
                "position" -> { result.success(playback.player.currentPosition); return }
                "loop" -> playback.player.repeatMode = if (call.argument<Boolean>("loop") == true) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
                "volume" -> playback.player.volume = (call.argument<Number>("volume")!!).toFloat()
                "speed" -> playback.player.playbackParameters = PlaybackParameters((call.argument<Number>("speed")!!).toFloat())
                "background" -> if (call.argument<Boolean>("background") == true) {
                    playback.session.setPlaying(false); playback.player.pause()
                }
                "stats" -> { result.success(playback.session.stats()); return }
                else -> { result.notImplemented(); return }
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("video_stream", error.message ?: "Video streaming failed", null)
        }
    }
    private fun refresh(session: String, index: Int): String {
        val response = CompletableFuture<String>()
        main.post {
            if (!attached) { response.completeExceptionally(IOException("Video engine is closed")); return@post }
            channel.invokeMethod("refresh", mapOf("session" to session, "index" to index), object : MethodChannel.Result {
                override fun success(value: Any?) {
                    if (value is String && value.isNotEmpty()) response.complete(value)
                    else response.completeExceptionally(IOException("Video attachment unavailable"))
                }
                override fun error(code: String, message: String?, details: Any?) {
                    response.completeExceptionally(IOException(message ?: "Video attachment unavailable"))
                }
                override fun notImplemented() { response.completeExceptionally(IOException("Video URL resolver unavailable")) }
            })
        }
        return response.get(35, TimeUnit.SECONDS)
    }
    private inner class Playback(val id: Long, val session: NativeVideoStreamSession,
                                 val surface: TextureRegistry.SurfaceProducer) : Player.Listener,
        EventChannel.StreamHandler, AutoCloseable {
        val player: ExoPlayer = ExoPlayer.Builder(binding.applicationContext)
            .setLoadControl(DefaultLoadControl.Builder().setTargetBufferBytes(8 * 1024 * 1024)
                .setBufferDurationsMs(10_000, 20_000, 1000, 2000)
                .setPrioritizeTimeOverSizeThresholds(false).build()).build()
        private val events = EventChannel(binding.binaryMessenger, "organessonium/video/events/$id")
        private var sink: EventChannel.EventSink? = null
        private val pending = ArrayDeque<Map<String, Any>>()
        private var pendingError: String? = null
        private var initialized = false
        private var reportedDurationMs = 0L
        private var closed = false
        init {
            events.setStreamHandler(this)
            player.addListener(this)
            applyAudioFocus()
            player.setVideoSurface(surface.surface)
            surface.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() { if (!closed) player.setVideoSurface(surface.surface) }
                override fun onSurfaceCleanup() { if (!closed) player.clearVideoSurface() }
            })
        }
        fun applyAudioFocus() {
            player.setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), !mixWithOthers)
        }
        fun prepare(mime: String) {
            val errors = object : DefaultLoadErrorHandlingPolicy(0) {
                override fun getRetryDelayMsFor(info: androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.LoadErrorInfo): Long = C.TIME_UNSET
            }
            val source = ProgressiveMediaSource.Factory(OrganessoniumDataSource.Factory(session))
                .setLoadErrorHandlingPolicy(errors)
                .createMediaSource(MediaItem.Builder().setUri("organessonium://video/$id").setMimeType(mime).build())
            player.setMediaSource(source)
            player.prepare()
        }
        fun emit(event: Map<String, Any>) {
            if (closed) return
            if (sink != null) sink!!.success(event)
            else {
                // Only the last transient update is useful before Dart attaches.
                if (event["event"] in listOf("network", "openingProgress", "bufferingUpdate")) {
                    pending.removeAll { it["event"] == event["event"] }
                }
                pending.addLast(event)
            }
        }
        override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
            sink = eventSink
            while (pending.isNotEmpty()) eventSink.success(pending.removeFirst())
            pendingError?.let { eventSink.error("video_stream", it, null) }
        }
        override fun onCancel(arguments: Any?) { sink = null }
        override fun onVideoSizeChanged(size: VideoSize) {
            if (size.width > 0 && size.height > 0) surface.setSize(size.width, size.height)
        }
        override fun onPlaybackStateChanged(state: Int) {
            if (state == Player.STATE_READY && !initialized) {
                initialized = true
                val size = player.videoSize
                val rotation = if (surface.handlesCropAndRotation()) 0
                    else (player.videoFormat?.rotationDegrees ?: 0).takeIf { it in listOf(0, 90, 180, 270) } ?: 0
                reportedDurationMs = player.duration.coerceAtLeast(0)
                emit(mapOf("event" to "initialized", "duration" to reportedDurationMs,
                    "width" to size.width * size.pixelWidthHeightRatio.toDouble(), "height" to size.height.toDouble(),
                    "rotationCorrection" to rotation))
            }
            if (state == Player.STATE_BUFFERING) emit(mapOf("event" to "bufferingStart"))
            else emit(mapOf("event" to "bufferingEnd"))
            emit(mapOf("event" to "bufferingUpdate", "end" to player.bufferedPosition))
            if (state == Player.STATE_ENDED) { session.setPlaying(false); emit(mapOf("event" to "completed")) }
        }
        override fun onEvents(player: Player, events: Player.Events) {
            val durationMs = player.duration
            if (initialized && durationMs > 0 && durationMs != reportedDurationMs) {
                reportedDurationMs = durationMs
                emit(mapOf("event" to "durationChanged", "duration" to durationMs))
            }
        }
        override fun onIsPlayingChanged(playing: Boolean) {
            session.setPlaying(playing)
            emit(mapOf("event" to "isPlayingStateUpdate", "isPlaying" to playing))
        }
        override fun onPlayerError(error: PlaybackException) {
            session.setPlaying(false)
            val reason = generateSequence<Throwable>(error) { it.cause }
                .filterIsInstance<InvalidVideoChunk>().firstOrNull()?.message
            pendingError = reason ?: "Video playback failed (${error.errorCodeName})"
            android.util.Log.e("OrganessoniumVideo", "Playback error ${error.errorCodeName}")
            sink?.error("video_stream", pendingError, null)
        }
        override fun close() {
            if (closed) return
            closed = true
            session.close()
            player.removeListener(this)
            player.release()
            surface.release()
            sink?.endOfStream()
            sink = null
            pending.clear()
            events.setStreamHandler(null)
        }
    }
    override fun onTrimMemory(level: Int) {
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) players.values.forEach { it.session.trimMemory() }
    }
    override fun onLowMemory() { players.values.forEach { it.session.trimMemory() } }
    override fun onConfigurationChanged(configuration: Configuration) {}
}
