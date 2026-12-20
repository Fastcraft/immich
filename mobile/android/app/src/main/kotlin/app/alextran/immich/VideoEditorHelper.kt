package app.alextran.immich

import android.app.Activity
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.ScaleAndRotateTransformation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import app.alextran.immich.core.HttpClientManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import okhttp3.Call
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.Executors

@OptIn(UnstableApi::class)
class VideoEditorHelper(
  private val activity: Activity,
  private val channel: MethodChannel,
) {
  private val downloadExecutor = Executors.newSingleThreadExecutor()
  private val mainHandler = Handler(Looper.getMainLooper())

  @Volatile
  private var activeCall: Call? = null
  private var activeTransformer: Transformer? = null
  private var pendingTransformResult: MethodChannel.Result? = null
  private var pendingInputFile: File? = null
  private var pendingIsDownloadedTemp = false
  private var pendingOutputFile: File? = null
  private var progressRunnable: Runnable? = null

  @Volatile
  private var isCancelled = false

  fun exportVideo(call: MethodCall, result: MethodChannel.Result) {
    val source = call.argument<String>("source")
    val isNetwork = call.argument<Boolean>("isNetwork") ?: false
    val headers = (call.argument<Map<*, *>>("headers"))
      ?.entries
      ?.mapNotNull { (k, v) -> if (k is String && v is String) k to v else null }
      ?.toMap()
      ?: emptyMap()
    val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
    val endMs = (call.argument<Number>("endMs"))?.toLong() ?: -1L
    val totalDurationMs = (call.argument<Number>("totalDurationMs"))?.toLong() ?: 0L
    val rotationDegrees = (call.argument<Number>("rotationDegrees"))?.toInt() ?: 0
    val flipHorizontal = call.argument<Boolean>("flipHorizontal") ?: false
    val flipVertical = call.argument<Boolean>("flipVertical") ?: false

    if (source.isNullOrEmpty()) {
      result.error("INVALID_ARGS", "Missing video source", null)
      return
    }

    isCancelled = false

    if (isNetwork) {
      downloadAndTransform(source, headers, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, result)
    } else {
      mainHandler.post {
        startTransform(File(source), isDownloadedTemp = false, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, result)
      }
    }
  }

  private fun sendProgress(phase: String, progress: Double) {
    mainHandler.post {
      try {
        channel.invokeMethod(
          "onProgress",
          mapOf(
            "phase" to phase,
            "progress" to progress.coerceIn(0.0, 1.0),
          ),
        )
      } catch (_: Exception) {}
    }
  }

  private fun downloadAndTransform(
    url: String,
    headers: Map<String, String>,
    startMs: Long,
    endMs: Long,
    totalDurationMs: Long,
    rotationDegrees: Int,
    flipHorizontal: Boolean,
    flipVertical: Boolean,
    result: MethodChannel.Result,
  ) {
    downloadExecutor.execute {
      val workDir = File(activity.cacheDir, "video_editor").apply { mkdirs() }
      val inputFile = File(workDir, "input_${System.currentTimeMillis()}.mp4")
      var replied = false

      try {
        val requestBuilder = Request.Builder().url(url)
        headers.forEach { (k, v) -> requestBuilder.addHeader(k, v) }
        val httpCall = HttpClientManager.getClient().newCall(requestBuilder.build())
        activeCall = httpCall

        httpCall.execute().use { response ->
          if (isCancelled) {
            inputFile.delete()
            replied = true
            mainHandler.post { result.error("CANCELLED", "Cancelled by user", null) }
            return@execute
          }

          if (!response.isSuccessful) {
            inputFile.delete()
            val code = response.code
            replied = true
            mainHandler.post { result.error("DOWNLOAD_FAILED", "HTTP $code", null) }
            return@execute
          }

          val body = response.body
          if (body == null) {
            inputFile.delete()
            replied = true
            mainHandler.post { result.error("DOWNLOAD_FAILED", "Empty response body", null) }
            return@execute
          }

          val totalBytes = body.contentLength()
          var bytesReadTotal = 0L
          var lastReportTime = 0L
          val buffer = ByteArray(64 * 1024)

          body.byteStream().use { input ->
            FileOutputStream(inputFile).use { output ->
              while (true) {
                if (isCancelled) {
                  throw IOException("Cancelled")
                }
                val read = input.read(buffer)
                if (read == -1) break
                output.write(buffer, 0, read)
                bytesReadTotal += read

                val now = System.currentTimeMillis()
                if (now - lastReportTime >= 150L) {
                  lastReportTime = now
                  val frac = if (totalBytes > 0L) bytesReadTotal.toDouble() / totalBytes.toDouble() else 0.0
                  sendProgress("downloading", frac)
                }
              }
            }
          }
          sendProgress("downloading", 1.0)
        }
      } catch (e: Exception) {
        inputFile.delete()
        if (!replied) {
          val errCode = if (isCancelled) "CANCELLED" else "DOWNLOAD_FAILED"
          val errMsg = if (isCancelled) "Cancelled by user" else (e.message ?: "Download failed")
          mainHandler.post { result.error(errCode, errMsg, null) }
        }
        return@execute
      } finally {
        activeCall = null
      }

      if (isCancelled) {
        inputFile.delete()
        mainHandler.post { result.error("CANCELLED", "Cancelled by user", null) }
        return@execute
      }

      mainHandler.post {
        startTransform(inputFile, isDownloadedTemp = true, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, result)
      }
    }
  }

  private fun startTransform(
    inputFile: File,
    isDownloadedTemp: Boolean,
    startMs: Long,
    endMs: Long,
    totalDurationMs: Long,
    rotationDegrees: Int,
    flipHorizontal: Boolean,
    flipVertical: Boolean,
    result: MethodChannel.Result,
  ) {
    if (isCancelled) {
      if (isDownloadedTemp) inputFile.delete()
      result.error("CANCELLED", "Cancelled by user", null)
      return
    }

    if (!inputFile.exists()) {
      result.error("INVALID_SOURCE", "Input video file does not exist", null)
      return
    }

    val outputDir = File(activity.cacheDir, "video_editor").apply { mkdirs() }
    val outputFile = File(outputDir, "edited_${System.currentTimeMillis()}.mp4")

    val mediaItemBuilder = MediaItem.Builder().setUri(Uri.fromFile(inputFile))
    val hasTrim = startMs > 0L || (endMs > 0L && (totalDurationMs <= 0L || endMs < totalDurationMs))
    if (hasTrim) {
      val clipBuilder = MediaItem.ClippingConfiguration.Builder()
        .setStartPositionMs(startMs.coerceAtLeast(0L))
      if (endMs > startMs) {
        clipBuilder.setEndPositionMs(endMs)
      }
      mediaItemBuilder.setClippingConfiguration(clipBuilder.build())
    }

    val editedBuilder = EditedMediaItem.Builder(mediaItemBuilder.build())
    val normalizedCw = ((rotationDegrees % 360) + 360) % 360
    val hasTransform = normalizedCw != 0 || flipHorizontal || flipVertical
    if (hasTransform) {
      // Media3 ScaleAndRotateTransformation applies scale first, then CCW rotation
      val ccwDegrees = ((360 - normalizedCw) % 360).toFloat()
      val videoEffects = listOf<Effect>(
        ScaleAndRotateTransformation.Builder()
          .setScale(if (flipHorizontal) -1f else 1f, if (flipVertical) -1f else 1f)
          .setRotationDegrees(ccwDegrees)
          .build(),
      )
      editedBuilder.setEffects(Effects(emptyList(), videoEffects))
    }

    val editedMediaItem = editedBuilder.build()
    var completed = false

    val stopPolling = {
      progressRunnable?.let { mainHandler.removeCallbacks(it) }
      progressRunnable = null
    }

    val clearPending = {
      activeTransformer = null
      pendingTransformResult = null
      pendingInputFile = null
      pendingIsDownloadedTemp = false
      pendingOutputFile = null
    }

    val transformerBuilder = Transformer.Builder(activity.applicationContext)
    if (hasTrim && !hasTransform) {
      transformerBuilder.experimentalSetTrimOptimizationEnabled(true)
    }
    val transformer = transformerBuilder
      .addListener(
        object : Transformer.Listener {
          override fun onCompleted(composition: Composition, exportResult: ExportResult) {
            if (completed) return
            completed = true
            stopPolling()
            clearPending()
            if (isDownloadedTemp) inputFile.delete()
            sendProgress("processing", 1.0)
            result.success(
              mapOf(
                "path" to outputFile.absolutePath,
                "size" to outputFile.length(),
              ),
            )
          }

          override fun onError(
            composition: Composition,
            exportResult: ExportResult,
            exportException: ExportException,
          ) {
            if (completed) return
            completed = true
            stopPolling()
            clearPending()
            if (isDownloadedTemp) inputFile.delete()
            outputFile.delete()
            val code = if (isCancelled) "CANCELLED" else "TRANSFORM_FAILED"
            result.error(code, exportException.message ?: "Video export failed", null)
          }
        },
      )
      .build()

    activeTransformer = transformer
    pendingTransformResult = result
    pendingInputFile = inputFile
    pendingIsDownloadedTemp = isDownloadedTemp
    pendingOutputFile = outputFile
    sendProgress("processing", 0.0)

    try {
      transformer.start(editedMediaItem, outputFile.absolutePath)
    } catch (e: Exception) {
      if (!completed) {
        completed = true
        stopPolling()
        clearPending()
        if (isDownloadedTemp) inputFile.delete()
        outputFile.delete()
        result.error("TRANSFORM_FAILED", e.message ?: "Failed to start export", null)
      }
      return
    }

    val progressHolder = ProgressHolder()
    val runnable = object : Runnable {
      override fun run() {
        val current = activeTransformer ?: return
        if (isCancelled) {
          stopPolling()
          return
        }
        try {
          val state = current.getProgress(progressHolder)
          if (state == Transformer.PROGRESS_STATE_AVAILABLE) {
            sendProgress("processing", progressHolder.progress / 100.0)
          }
        } catch (_: Exception) {}
        mainHandler.postDelayed(this, 250L)
      }
    }
    progressRunnable = runnable
    mainHandler.postDelayed(runnable, 250L)
  }

  fun cancel() {
    isCancelled = true
    try {
      activeCall?.cancel()
    } catch (_: Exception) {}
    mainHandler.post {
      progressRunnable?.let { mainHandler.removeCallbacks(it) }
      progressRunnable = null
      try {
        activeTransformer?.cancel()
      } catch (_: Exception) {}
      activeTransformer = null
      if (pendingIsDownloadedTemp) {
        pendingInputFile?.delete()
      }
      pendingOutputFile?.delete()
      val r = pendingTransformResult
      pendingTransformResult = null
      pendingInputFile = null
      pendingIsDownloadedTemp = false
      pendingOutputFile = null
      r?.error("CANCELLED", "Cancelled by user", null)
    }
  }

  fun dispose() {
    cancel()
    downloadExecutor.shutdown()
  }
}
