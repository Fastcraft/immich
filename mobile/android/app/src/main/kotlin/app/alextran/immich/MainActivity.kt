package app.alextran.immich

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.ext.SdkExtensions
import android.provider.Settings
import android.view.WindowManager
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors
import app.alextran.immich.background.BackgroundEngineLock
import app.alextran.immich.background.BackgroundWorkerApiImpl
import app.alextran.immich.background.BackgroundWorkerFgHostApi
import app.alextran.immich.background.BackgroundWorkerLockApi
import app.alextran.immich.connectivity.ConnectivityApi
import app.alextran.immich.connectivity.ConnectivityApiImpl
import app.alextran.immich.core.HttpClientManager
import app.alextran.immich.core.ImmichPlugin
import app.alextran.immich.core.NetworkApiPlugin
import me.albemala.native_video_player.NativeVideoPlayerPlugin
import app.alextran.immich.images.LocalImageApi
import app.alextran.immich.images.LocalImagesImpl
import app.alextran.immich.images.RemoteImageApi
import app.alextran.immich.images.RemoteImagesImpl
import app.alextran.immich.permission.PermissionApi
import app.alextran.immich.permission.PermissionApiImpl
import app.alextran.immich.sync.NativeSyncApi
import app.alextran.immich.sync.NativeSyncApiImpl26
import app.alextran.immich.sync.NativeSyncApiImpl30
import app.alextran.immich.viewintent.ViewIntentPlugin
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
  private val captureExecutor = Executors.newSingleThreadExecutor()
  private var videoEditorHelper: VideoEditorHelper? = null

  override fun onDestroy() {
    videoEditorHelper?.dispose()
    videoEditorHelper = null
    captureExecutor.shutdown()
    super.onDestroy()
  }

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    registerPlugins(this, flutterEngine)

    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.alextran.immich/viewer_controls")
      .setMethodCallHandler { call, result ->
        when (call.method) {
          "getBrightness" -> {
            val lp = window.attributes
            val current = if (lp.screenBrightness >= 0f) {
              lp.screenBrightness.toDouble()
            } else {
              try {
                Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS) / 255.0
              } catch (_: Exception) {
                0.5
              }
            }
            result.success(current.coerceIn(0.01, 1.0))
          }
          "setBrightness" -> {
            val raw = (call.argument<Number>("value"))?.toFloat()
            if (raw != null) {
              val lp = window.attributes
              lp.screenBrightness = if (raw < 0f) {
                WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
              } else {
                raw.coerceIn(0.01f, 1.0f)
              }
              window.attributes = lp
            }
            result.success(null)
          }
          "getVolume" -> {
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
            val curVol = am.getStreamVolume(AudioManager.STREAM_MUSIC)
            result.success((curVol.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0))
          }
          "setVolume" -> {
            val raw = (call.argument<Number>("value"))?.toDouble()
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
            if (raw != null) {
              val target = (raw.coerceIn(0.0, 1.0) * maxVol).toInt().coerceIn(0, maxVol)
              am.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
            }
            val curVol = am.getStreamVolume(AudioManager.STREAM_MUSIC)
            result.success((curVol.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0))
          }
          "captureVideoFrame" -> {
            val source = call.argument<String>("source")
            val isNetwork = call.argument<Boolean>("isNetwork") ?: false
            val headers = (call.argument<Map<*, *>>("headers"))
              ?.entries
              ?.mapNotNull { (k, v) -> if (k is String && v is String) k to v else null }
              ?.toMap()
              ?: emptyMap()
            val positionMs = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
            val quality = (call.argument<Number>("quality"))?.toInt()?.coerceIn(1, 100) ?: 98
            val fallbackUrl = call.argument<String>("fallbackUrl")

            if (source.isNullOrEmpty()) {
              result.error("INVALID_ARGS", "Missing video source", null)
            } else {
              captureExecutor.execute {
                try {
                  val timeUs = (positionMs.coerceAtLeast(0L)) * 1000L
                  var bitmap = extractFrame(source, isNetwork, headers, timeUs)
                  var usedFallback = false
                  if (bitmap == null && !fallbackUrl.isNullOrEmpty()) {
                    bitmap = extractFrame(fallbackUrl, true, headers, timeUs)
                    usedFallback = true
                  }

                  val captured = bitmap
                  if (captured == null) {
                    runOnUiThread { result.error("CAPTURE_FAILED", "Failed to extract video frame", null) }
                    return@execute
                  }

                  var width = 0
                  var height = 0
                  val outDir = File(cacheDir, "frame_captures").apply { mkdirs() }
                  val outFile = File(outDir, "frame_${System.currentTimeMillis()}.jpg")
                  try {
                    width = captured.width
                    height = captured.height
                    FileOutputStream(outFile).use { fos ->
                      captured.compress(Bitmap.CompressFormat.JPEG, quality, fos)
                    }
                  } finally {
                    captured.recycle()
                  }

                  runOnUiThread {
                    result.success(
                      mapOf(
                        "path" to outFile.absolutePath,
                        "width" to width,
                        "height" to height,
                        "usedFallback" to usedFallback,
                      ),
                    )
                  }
                } catch (e: Exception) {
                  runOnUiThread { result.error("CAPTURE_ERROR", e.message ?: "Unknown error", null) }
                }
              }
            }
          }
          else -> result.notImplemented()
        }
      }

    val videoEditorChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.alextran.immich/video_editor")
    val editorHelper = VideoEditorHelper(applicationContext, videoEditorChannel)
    videoEditorHelper = editorHelper
    videoEditorChannel.setMethodCallHandler { call, result ->
      when (call.method) {
        "exportVideo" -> editorHelper.exportVideo(call, result)
        "cancelEdit" -> {
          editorHelper.cancel()
          result.success(null)
        }
        else -> result.notImplemented()
      }
    }

    flutterEngine.platformViewsController.registry.registerViewFactory(
      "app.alextran.immich/video_editor_preview",
      VideoEditorPreviewFactory(flutterEngine.dartExecutor.binaryMessenger),
    )

    // Clean up orphaned temp files older than 2 hours in case the app was killed mid-operation
    captureExecutor.execute {
      val cutoffMs = System.currentTimeMillis() - 7_200_000L
      listOf("video_editor", "frame_captures").forEach { dirName ->
        val dir = File(cacheDir, dirName)
        if (dir.isDirectory) {
          dir.listFiles()?.forEach { f ->
            try {
              if (f.isFile && f.lastModified() < cutoffMs) {
                f.delete()
              }
            } catch (_: Exception) {}
          }
        }
      }
    }
  }

  private fun extractFrame(src: String, isNet: Boolean, hdrs: Map<String, String>, timeUs: Long): Bitmap? {
    val retriever = MediaMetadataRetriever()
    return try {
      if (isNet) {
        retriever.setDataSource(src, hdrs)
      } else {
        retriever.setDataSource(src)
      }
      retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST)
        ?: retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        ?: retriever.getFrameAtTime(timeUs)
    } catch (_: Exception) {
      null
    } finally {
      try {
        retriever.release()
      } catch (_: Exception) {}
    }
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
  }

  companion object {
    fun registerPlugins(ctx: Context, flutterEngine: FlutterEngine) {
      HttpClientManager.initialize(ctx)
      NativeVideoPlayerPlugin.dataSourceFactory = HttpClientManager::createDataSourceFactory
      flutterEngine.plugins.add(NetworkApiPlugin())

      val messenger = flutterEngine.dartExecutor.binaryMessenger
      val backgroundEngineLockImpl = BackgroundEngineLock(ctx)
      BackgroundWorkerLockApi.setUp(messenger, backgroundEngineLockImpl)
      val nativeSyncApiImpl =
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || SdkExtensions.getExtensionVersion(Build.VERSION_CODES.R) < 1) {
          NativeSyncApiImpl26(ctx)
        } else {
          NativeSyncApiImpl30(ctx)
        }
      val permissionApiImpl = PermissionApiImpl(ctx)
      NativeSyncApi.setUp(messenger, nativeSyncApiImpl)
      PermissionApi.setUp(messenger, permissionApiImpl)
      LocalImageApi.setUp(messenger, LocalImagesImpl(ctx))
      RemoteImageApi.setUp(messenger, RemoteImagesImpl(ctx))

      BackgroundWorkerFgHostApi.setUp(messenger, BackgroundWorkerApiImpl(ctx))
      ConnectivityApi.setUp(messenger, ConnectivityApiImpl(ctx))

      flutterEngine.plugins.add(ViewIntentPlugin())
      flutterEngine.plugins.add(backgroundEngineLockImpl)
      flutterEngine.plugins.add(nativeSyncApiImpl)
      flutterEngine.plugins.add(permissionApiImpl)
    }

    fun cancelPlugins(flutterEngine: FlutterEngine) {
      val nativeApi =
        flutterEngine.plugins.get(NativeSyncApiImpl26::class.java) as ImmichPlugin?
          ?: flutterEngine.plugins.get(NativeSyncApiImpl30::class.java) as ImmichPlugin?
      nativeApi?.detachFromEngine()
      val permissionApi = flutterEngine.plugins.get(PermissionApiImpl::class.java) as ImmichPlugin?
      permissionApi?.detachFromEngine()
    }
  }
}
