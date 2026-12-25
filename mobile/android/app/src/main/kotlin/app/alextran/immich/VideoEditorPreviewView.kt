package app.alextran.immich

import android.content.Context
import android.graphics.Color
import android.graphics.Matrix
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.TextureView
import android.view.View
import android.widget.FrameLayout
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.SeekParameters
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import app.alextran.immich.core.HttpClientManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import kotlin.math.min

class VideoEditorPreviewFactory(
  private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
  override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
    @Suppress("UNCHECKED_CAST")
    val params = args as? Map<String, Any?> ?: emptyMap()
    return VideoEditorPreviewView(context, viewId, params, messenger)
  }
}

@OptIn(UnstableApi::class)
class VideoEditorPreviewView(
  context: Context,
  viewId: Int,
  params: Map<String, Any?>,
  messenger: BinaryMessenger,
) : PlatformView, MethodChannel.MethodCallHandler {
  private val container: FrameLayout = FrameLayout(context).apply {
    setBackgroundColor(Color.BLACK)
  }
  private val textureView: TextureView = TextureView(context)
  private val channel: MethodChannel = MethodChannel(messenger, "app.alextran.immich/video_editor_preview_$viewId")
  private val mainHandler = Handler(Looper.getMainLooper())
  private val player: ExoPlayer

  private var videoWidth = 0f
  private var videoHeight = 0f
  private var rotationDegrees = 0
  private var flipHorizontal = false
  private var flipVertical = false
  private var trimStartMs = 0L
  private var trimEndMs = -1L
  private var readyReported = false
  private var isPrepared = false
  private var isDisposed = false
  private val pendingSource: String
  private val pendingIsNetwork: Boolean

  private val positionRunnable = object : Runnable {
    override fun run() {
      if (isDisposed) return
      val pos = player.currentPosition.coerceAtLeast(0L)
      if (player.isPlaying && trimEndMs > trimStartMs && pos >= trimEndMs) {
        player.setSeekParameters(SeekParameters.EXACT)
        player.seekTo(trimStartMs)
      } else {
        try {
          channel.invokeMethod("onPosition", mapOf("positionMs" to pos))
        } catch (_: Exception) {}
      }
      if (player.isPlaying) {
        mainHandler.postDelayed(this, 100L)
      }
    }
  }

  init {
    container.addView(
      textureView,
      FrameLayout.LayoutParams(
        FrameLayout.LayoutParams.MATCH_PARENT,
        FrameLayout.LayoutParams.MATCH_PARENT,
      ),
    )
    container.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
      applyLayoutAndTransform()
    }

    val source = params["source"] as? String ?: ""
    val isNetwork = params["isNetwork"] as? Boolean ?: false
    @Suppress("UNCHECKED_CAST")
    val headers = (params["headers"] as? Map<*, *>)
      ?.entries
      ?.mapNotNull { (k, v) -> if (k is String && v is String) k to v else null }
      ?.toMap()
      ?: emptyMap()

    player = if (isNetwork) {
      val dataSourceFactory = HttpClientManager.createDataSourceFactory(headers)
      ExoPlayer.Builder(context)
        .setMediaSourceFactory(DefaultMediaSourceFactory(dataSourceFactory))
        .build()
    } else {
      ExoPlayer.Builder(context).build()
    }

    pendingSource = source
    pendingIsNetwork = isNetwork

    player.setVideoTextureView(textureView)
    player.addListener(
      object : Player.Listener {
        override fun onVideoSizeChanged(videoSize: VideoSize) {
          if (videoSize.width > 0 && videoSize.height > 0) {
            videoWidth = (videoSize.width * videoSize.pixelWidthHeightRatio).coerceAtLeast(1f)
            videoHeight = videoSize.height.toFloat().coerceAtLeast(1f)
            applyLayoutAndTransform()
          }
        }

        override fun onPlaybackStateChanged(playbackState: Int) {
          if (isDisposed) return
          if (playbackState == Player.STATE_READY && !readyReported) {
            readyReported = true
            val dur = player.duration.let { if (it > 0L) it else 0L }
            if (trimEndMs <= 0L && dur > 0L) {
              trimEndMs = dur
            }
            applyLayoutAndTransform()
            channel.invokeMethod(
              "onReady",
              mapOf(
                "durationMs" to dur,
                "width" to videoWidth.toInt(),
                "height" to videoHeight.toInt(),
              ),
            )
          } else if (playbackState == Player.STATE_ENDED) {
            player.pause()
            player.setSeekParameters(SeekParameters.EXACT)
            player.seekTo(trimStartMs)
            channel.invokeMethod("onPlayingChanged", mapOf("isPlaying" to false))
            channel.invokeMethod("onPosition", mapOf("positionMs" to trimStartMs))
          }
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
          if (isDisposed) return
          mainHandler.removeCallbacks(positionRunnable)
          channel.invokeMethod("onPlayingChanged", mapOf("isPlaying" to isPlaying))
          if (isPlaying) {
            mainHandler.post(positionRunnable)
          }
        }

        override fun onPlayerError(error: PlaybackException) {
          if (isDisposed) return
          channel.invokeMethod("onError", mapOf("message" to (error.message ?: "Playback error")))
        }
      },
    )

    channel.setMethodCallHandler(this)
  }

  private fun prepareIfNeeded() {
    if (isPrepared || isDisposed) {
      return
    }
    isPrepared = true
    if (pendingSource.isNotEmpty()) {
      val mediaItem = if (pendingIsNetwork) {
        MediaItem.fromUri(pendingSource)
      } else {
        MediaItem.fromUri(Uri.fromFile(File(pendingSource)))
      }
      player.setMediaItem(mediaItem)
      player.prepare()
    } else {
      channel.invokeMethod("onError", mapOf("message" to "Missing video source"))
    }
  }

  private fun applyLayoutAndTransform() {
    val containerW = container.width.toFloat()
    val containerH = container.height.toFloat()
    if (containerW <= 0f || containerH <= 0f || videoWidth <= 0f || videoHeight <= 0f) {
      return
    }

    val normalizedRot = ((rotationDegrees % 360) + 360) % 360
    val scale = if (normalizedRot % 180 == 0) {
      min(containerW / videoWidth, containerH / videoHeight)
    } else {
      min(containerW / videoHeight, containerH / videoWidth)
    }

    val tw = (videoWidth * scale).coerceAtLeast(1f)
    val th = (videoHeight * scale).coerceAtLeast(1f)
    val cx = containerW / 2f
    val cy = containerH / 2f

    val matrix = Matrix()
    val sx = (tw / containerW) * (if (flipHorizontal) -1f else 1f)
    val sy = (th / containerH) * (if (flipVertical) -1f else 1f)
    matrix.postScale(sx, sy, cx, cy)
    if (normalizedRot != 0) {
      matrix.postRotate(normalizedRot.toFloat(), cx, cy)
    }

    textureView.setTransform(matrix)
    textureView.invalidate()
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    if (isDisposed) {
      result.success(null)
      return
    }
    when (call.method) {
      "prepare" -> {
        prepareIfNeeded()
        result.success(null)
      }
      "play" -> {
        player.setSeekParameters(SeekParameters.EXACT)
        player.play()
        result.success(null)
      }
      "pause" -> {
        player.pause()
        result.success(null)
      }
      "seekTo" -> {
        val posMs = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
        val exact = call.argument<Boolean>("exact") ?: true
        player.setSeekParameters(if (exact) SeekParameters.EXACT else SeekParameters.CLOSEST_SYNC)
        player.seekTo(posMs.coerceAtLeast(0L))
        result.success(null)
      }
      "setTransform" -> {
        rotationDegrees = (call.argument<Number>("rotationDegrees"))?.toInt() ?: 0
        flipHorizontal = call.argument<Boolean>("flipHorizontal") ?: false
        flipVertical = call.argument<Boolean>("flipVertical") ?: false
        applyLayoutAndTransform()
        result.success(null)
      }
      "setTrimRange" -> {
        trimStartMs = (call.argument<Number>("startMs"))?.toLong()?.coerceAtLeast(0L) ?: 0L
        trimEndMs = (call.argument<Number>("endMs"))?.toLong() ?: -1L
        result.success(null)
      }
      "setMuted" -> {
        val muted = call.argument<Boolean>("muted") ?: false
        player.volume = if (muted) 0f else 1f
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  override fun getView(): View = container

  override fun dispose() {
    isDisposed = true
    mainHandler.removeCallbacks(positionRunnable)
    channel.setMethodCallHandler(null)
    player.release()
  }
}
