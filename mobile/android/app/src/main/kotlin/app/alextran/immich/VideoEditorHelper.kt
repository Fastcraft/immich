package app.alextran.immich

import android.content.Context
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
import androidx.media3.transformer.EditedMediaItemSequence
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
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

private class SafeResult(private val delegate: MethodChannel.Result) {
  private val replied = AtomicBoolean(false)

  fun success(value: Any?) {
    if (replied.compareAndSet(false, true)) {
      delegate.success(value)
    }
  }

  fun error(code: String, message: String?, details: Any? = null) {
    if (replied.compareAndSet(false, true)) {
      delegate.error(code, message, details)
    }
  }
}

@OptIn(UnstableApi::class)
class VideoEditorHelper(
  private val appContext: Context,
  private val channel: MethodChannel,
) {
  private val downloadExecutor = Executors.newSingleThreadExecutor()
  private val mainHandler = Handler(Looper.getMainLooper())
  private val isExporting = AtomicBoolean(false)
  private val exportGeneration = AtomicLong(0L)

  @Volatile
  private var activeCall: Call? = null
  private var activeTransformer: Transformer? = null
  private var pendingTransformResult: SafeResult? = null
  private var pendingInputFile: File? = null
  private var pendingIsDownloadedTemp = false
  private var pendingOutputFile: File? = null
  private var progressRunnable: Runnable? = null

  @Volatile
  private var isCancelled = false

  fun exportVideo(call: MethodCall, result: MethodChannel.Result) {
    val safeResult = SafeResult(result)
    if (!isExporting.compareAndSet(false, true)) {
      safeResult.error("BUSY", "Another video export is already in progress", null)
      return
    }
    val gen = exportGeneration.incrementAndGet()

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
    val removeAudio = call.argument<Boolean>("removeAudio") ?: false

    if (source.isNullOrEmpty()) {
      isExporting.set(false)
      safeResult.error("INVALID_ARGS", "Missing video source", null)
      return
    }

    if (endMs > 0L && endMs <= startMs) {
      isExporting.set(false)
      safeResult.error("INVALID_RANGE", "End time must be greater than start time", null)
      return
    }

    isCancelled = false

    if (isNetwork) {
      downloadAndTransform(gen, source, headers, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, removeAudio, safeResult)
    } else {
      mainHandler.post {
        startTransform(gen, File(source), isDownloadedTemp = false, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, removeAudio, safeResult)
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
    gen: Long,
    url: String,
    headers: Map<String, String>,
    startMs: Long,
    endMs: Long,
    totalDurationMs: Long,
    rotationDegrees: Int,
    flipHorizontal: Boolean,
    flipVertical: Boolean,
    removeAudio: Boolean,
    result: SafeResult,
  ) {
    downloadExecutor.execute {
      val workDir = File(appContext.cacheDir, "video_editor").apply { mkdirs() }
      val inputFile = File(workDir, "input_${System.currentTimeMillis()}.mp4")
      var replied = false

      if (isCancelled || exportGeneration.get() != gen) {
        if (exportGeneration.get() == gen) isExporting.set(false)
        mainHandler.post { result.error("CANCELLED", "Cancelled by user", null) }
        return@execute
      }

      try {
        val requestBuilder = Request.Builder().url(url)
        headers.forEach { (k, v) -> requestBuilder.addHeader(k, v) }
        val httpCall = HttpClientManager.getClient().newCall(requestBuilder.build())
        activeCall = httpCall

        httpCall.execute().use { response ->
          if (isCancelled || exportGeneration.get() != gen) {
            inputFile.delete()
            replied = true
            if (exportGeneration.get() == gen) isExporting.set(false)
            mainHandler.post { result.error("CANCELLED", "Cancelled by user", null) }
            return@execute
          }

          if (!response.isSuccessful) {
            inputFile.delete()
            val code = response.code
            replied = true
            if (exportGeneration.get() == gen) isExporting.set(false)
            mainHandler.post { result.error("DOWNLOAD_FAILED", "HTTP $code", null) }
            return@execute
          }

          val body = response.body
          if (body == null) {
            inputFile.delete()
            replied = true
            if (exportGeneration.get() == gen) isExporting.set(false)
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
                if (isCancelled || exportGeneration.get() != gen) {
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
          if (exportGeneration.get() == gen) isExporting.set(false)
          val errCode = if (isCancelled || exportGeneration.get() != gen) "CANCELLED" else "DOWNLOAD_FAILED"
          val errMsg = if (errCode == "CANCELLED") "Cancelled by user" else (e.message ?: "Download failed")
          mainHandler.post { result.error(errCode, errMsg, null) }
        }
        return@execute
      } finally {
        if (exportGeneration.get() == gen) activeCall = null
      }

      if (isCancelled || exportGeneration.get() != gen) {
        inputFile.delete()
        if (exportGeneration.get() == gen) isExporting.set(false)
        mainHandler.post { result.error("CANCELLED", "Cancelled by user", null) }
        return@execute
      }

      mainHandler.post {
        startTransform(gen, inputFile, isDownloadedTemp = true, startMs, endMs, totalDurationMs, rotationDegrees, flipHorizontal, flipVertical, removeAudio, result)
      }
    }
  }

  private fun startTransform(
    gen: Long,
    inputFile: File,
    isDownloadedTemp: Boolean,
    startMs: Long,
    endMs: Long,
    totalDurationMs: Long,
    rotationDegrees: Int,
    flipHorizontal: Boolean,
    flipVertical: Boolean,
    removeAudio: Boolean,
    result: SafeResult,
  ) {
    if (isCancelled || exportGeneration.get() != gen) {
      if (isDownloadedTemp) inputFile.delete()
      isExporting.set(false)
      result.error("CANCELLED", "Cancelled by user", null)
      return
    }

    if (!inputFile.exists()) {
      isExporting.set(false)
      result.error("INVALID_SOURCE", "Input video file does not exist", null)
      return
    }

    val outputDir = File(appContext.cacheDir, "video_editor").apply { mkdirs() }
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
    if (removeAudio) {
      editedBuilder.setRemoveAudio(true)
    }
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
      isExporting.set(false)
    }

    val transformerBuilder = Transformer.Builder(appContext)
    if (hasTrim && !hasTransform && !removeAudio) {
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
      if (hasTransform) {
        val sequence = if (removeAudio) {
          EditedMediaItemSequence.withVideoFrom(listOf(editedMediaItem))
        } else {
          EditedMediaItemSequence.withAudioAndVideoFrom(listOf(editedMediaItem))
        }
        val composition = Composition.Builder(sequence)
          .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
          .build()
        transformer.start(composition, outputFile.absolutePath)
      } else {
        transformer.start(editedMediaItem, outputFile.absolutePath)
      }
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
    exportGeneration.incrementAndGet()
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
      isExporting.set(false)
      r?.error("CANCELLED", "Cancelled by user", null)
    }
  }

  fun dispose() {
    cancel()
    downloadExecutor.shutdown()
  }
}
