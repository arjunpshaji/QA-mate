package com.example.qa_mate

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.DisplayMetrics
import android.view.WindowManager
import androidx.annotation.NonNull
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer

class MainActivity : FlutterActivity(), MethodChannel.MethodCallHandler {

    private val CHANNEL = "com.example.qa_mate/screen_recorder"
    private val SCREEN_RECORD_REQUEST_CODE = 4242

    private var methodChannel: MethodChannel? = null
    private var pendingResult: MethodChannel.Result? = null
    private var pendingOutputPath: String? = null
    private var pendingResolution: String = "1080p"
    private var pendingFrameRate: Int = 30
    private var pendingBitrateMbps: Int = 8
    private var pendingEnableMic: Boolean = true
    private var isRecording = false
    private var originalShowTouches: Int = 0
    private var showTouchesModifiedByUs: Boolean = false

    override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
        methodChannel = channel

        ScreenCaptureService.externalStopListener = { savedPath ->
            restoreShowTouchesIfModified()
            isRecording = false
            pendingOutputPath = null
            methodChannel?.invokeMethod(
                "onRecordingStopped",
                mapOf("outputPath" to savedPath)
            )
        }
    }

    private fun restoreShowTouchesIfModified() {
        if (showTouchesModifiedByUs) {
            try {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.System.canWrite(this)) {
                    Settings.System.putInt(contentResolver, "show_touches", originalShowTouches)
                }
            } catch (_: Exception) {}
            showTouchesModifiedByUs = false
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> {
                result.success(true)
            }
            "startRecording" -> {
                val outputPath = call.argument<String>("outputPath")
                val showTouches = call.argument<Boolean>("showTouches") ?: false
                val resolution = call.argument<String>("resolution") ?: "1080p"
                val frameRate = call.argument<Int>("frameRate") ?: 30
                val bitrateMbps = call.argument<Int>("bitrateMbps") ?: 8
                val enableMic = call.argument<Boolean>("enableMicrophone") ?: true

                if (outputPath.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "outputPath is required", null)
                    return
                }

                if (isRecording) {
                    result.error("ALREADY_RECORDING", "A recording is already active", null)
                    return
                }

                if (showTouches) {
                    try {
                        originalShowTouches = Settings.System.getInt(contentResolver, "show_touches", 0)
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.System.canWrite(this)) {
                            val success = Settings.System.putInt(contentResolver, "show_touches", 1)
                            if (success && originalShowTouches == 0) {
                                showTouchesModifiedByUs = true
                            }
                        }
                    } catch (_: Exception) {}
                }

                pendingResult = result
                pendingOutputPath = outputPath
                pendingResolution = resolution
                pendingFrameRate = frameRate.coerceIn(15, 60)
                pendingBitrateMbps = bitrateMbps.coerceIn(2, 24)
                pendingEnableMic = enableMic

                val projectionManager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                val intent = projectionManager.createScreenCaptureIntent()
                startActivityForResult(intent, SCREEN_RECORD_REQUEST_CODE)
            }
            "stopRecording" -> {
                restoreShowTouchesIfModified()

                if (!isRecording) {
                    result.success(pendingOutputPath)
                    return
                }

                val savedPath = pendingOutputPath
                val service = ScreenCaptureService.instance
                val finalPath = service?.stopRecordingAndCleanup() ?: savedPath

                isRecording = false
                pendingOutputPath = null
                result.success(finalPath)
            }
            "pauseRecording" -> {
                val service = ScreenCaptureService.instance
                val ok = service?.pauseRecording() ?: false
                result.success(ok)
            }
            "resumeRecording" -> {
                val service = ScreenCaptureService.instance
                val ok = service?.resumeRecording() ?: false
                result.success(ok)
            }
            "trimVideo" -> {
                val inputPath = call.argument<String>("inputPath")
                val outputPath = call.argument<String>("outputPath")
                val startMs = (call.argument<Number>("startMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                val endMs = call.argument<Number>("endMs")?.toLong() ?: -1L
                if (inputPath.isNullOrBlank() || outputPath.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "inputPath and outputPath are required", null)
                    return
                }

                Thread {
                    try {
                        val trimmed = trimMp4Lossless(inputPath, outputPath, startMs, endMs)
                        runOnUiThread { result.success(trimmed) }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("TRIM_ERROR", e.message, null) }
                    }
                }.start()
            }
            "bringAppToForeground" -> {
                try {
                    val intent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP
                    }
                    if (intent != null) {
                        applicationContext.startActivity(intent)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                } catch (e: Exception) {
                    result.error("ERROR", e.message, null)
                }
            }
            "openSettings" -> {
                val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.fromParts("package", packageName, null)
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                startActivity(intent)
                result.success(true)
            }
            "generateThumbnail" -> {
                val videoPath = call.argument<String>("videoPath")
                val outputPath = call.argument<String>("outputPath")
                if (videoPath.isNullOrBlank() || outputPath.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "videoPath and outputPath are required", null)
                    return
                }

                Thread {
                    try {
                        val retriever = MediaMetadataRetriever()
                        retriever.setDataSource(videoPath)
                        val bitmap = retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        retriever.release()

                        if (bitmap != null) {
                            val file = File(outputPath)
                            file.parentFile?.mkdirs()
                            java.io.FileOutputStream(file).use { out ->
                                bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, out)
                            }
                            runOnUiThread { result.success(outputPath) }
                        } else {
                            runOnUiThread { result.error("EXTRACTION_FAILED", "Could not extract video frame", null) }
                        }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("THUMBNAIL_ERROR", e.message, null) }
                    }
                }.start()
            }
            "canWriteSettings" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    result.success(Settings.System.canWrite(this))
                } else {
                    result.success(true)
                }
            }
            "getShowTouches" -> {
                try {
                    val showTouches = Settings.System.getInt(contentResolver, "show_touches", 0) == 1
                    result.success(showTouches)
                } catch (e: Exception) {
                    result.success(false)
                }
            }
            "setShowTouches" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.System.canWrite(this)) {
                    result.error("PERMISSION_REQUIRED", "WRITE_SETTINGS permission is required to change show_touches", null)
                    return
                }
                try {
                    val success = Settings.System.putInt(contentResolver, "show_touches", if (enabled) 1 else 0)
                    result.success(success)
                } catch (e: SecurityException) {
                    result.error("SECURITY_EXCEPTION", e.message, null)
                } catch (e: Exception) {
                    result.error("ERROR", e.message, null)
                }
            }
            "openWriteSettings" -> {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        val intent = Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(intent)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                } catch (e: Exception) {
                    result.error("ERROR", e.message, null)
                }
            }
            "openDeveloperSettings" -> {
                try {
                    val intent = Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS).apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK
                    }
                    startActivity(intent)
                    result.success(true)
                } catch (e: Exception) {
                    try {
                        val fallback = Intent(Settings.ACTION_SETTINGS).apply {
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(fallback)
                        result.success(true)
                    } catch (e2: Exception) {
                        result.error("ERROR", e2.message, null)
                    }
                }
            }
            else -> {
                result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)

        if (requestCode == SCREEN_RECORD_REQUEST_CODE) {
            val result = pendingResult
            pendingResult = null

            if (resultCode == Activity.RESULT_OK && data != null) {
                val outputPath = if (!pendingOutputPath.isNullOrBlank()) pendingOutputPath!!
                                 else "${cacheDir.absolutePath}/rec_${System.currentTimeMillis()}.mp4"
                pendingOutputPath = outputPath

                val windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
                val metrics = DisplayMetrics()
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay.getRealMetrics(metrics)

                val (width, height) = computeScaledDimensions(
                    metrics.widthPixels,
                    metrics.heightPixels,
                    pendingResolution
                )
                val density = metrics.densityDpi

                ScreenCaptureService.startResultListener = { started, errorMsg ->
                    if (started) {
                        isRecording = true
                        result?.success(true)
                    } else {
                        restoreShowTouchesIfModified()
                        isRecording = false
                        pendingOutputPath = null
                        result?.error(
                            "CAPTURE_START_FAILED",
                            errorMsg ?: "Native screen capture failed to start.",
                            null
                        )
                    }
                }

                val serviceIntent = Intent(this, ScreenCaptureService::class.java).apply {
                    action = ScreenCaptureService.ACTION_START
                    putExtra(ScreenCaptureService.EXTRA_RESULT_CODE, resultCode)
                    putExtra(ScreenCaptureService.EXTRA_RESULT_DATA, data)
                    putExtra(ScreenCaptureService.EXTRA_OUTPUT_PATH, outputPath)
                    putExtra(ScreenCaptureService.EXTRA_WIDTH, width)
                    putExtra(ScreenCaptureService.EXTRA_HEIGHT, height)
                    putExtra(ScreenCaptureService.EXTRA_DENSITY, density)
                    putExtra(ScreenCaptureService.EXTRA_FPS, pendingFrameRate)
                    putExtra(ScreenCaptureService.EXTRA_BITRATE, pendingBitrateMbps * 1024 * 1024)
                    putExtra(ScreenCaptureService.EXTRA_ENABLE_MIC, pendingEnableMic)
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(serviceIntent)
                } else {
                    startService(serviceIntent)
                }
            } else {
                restoreShowTouchesIfModified()
                pendingOutputPath = null
                result?.error(
                    "PERMISSION_DENIED",
                    "User canceled or denied screen recording permission.",
                    null
                )
            }
        }
    }

    /**
     * Scales raw display dimensions down to the selected preset while preserving aspect ratio
     * and aligning both width and height to multiples of 16 for hardware H.264 encoder stability.
     */
    private fun computeScaledDimensions(rawWidth: Int, rawHeight: Int, preset: String): Pair<Int, Int> {
        val targetLongEdge = when (preset) {
            "720p" -> 1280
            "1440p" -> 2560
            else -> 1920
        }
        val longEdge = maxOf(rawWidth, rawHeight).coerceAtLeast(1)
        val scale = if (longEdge > targetLongEdge) targetLongEdge.toDouble() / longEdge.toDouble() else 1.0
        val w = (((rawWidth * scale).toInt() / 16) * 16).coerceAtLeast(16)
        val h = (((rawHeight * scale).toInt() / 16) * 16).coerceAtLeast(16)
        return Pair(w, h)
    }

    /**
     * Losslessly trims an MP4 file using Android's MediaExtractor + MediaMuxer (zero re-encoding).
     */
    private fun trimMp4Lossless(
        inputPath: String,
        outputPath: String,
        startMs: Long,
        endMs: Long
    ): String {
        val outFile = File(outputPath)
        outFile.parentFile?.mkdirs()

        val extractor = MediaExtractor()
        extractor.setDataSource(inputPath)

        val trackCount = extractor.trackCount
        val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

        try {
            val retriever = MediaMetadataRetriever()
            retriever.setDataSource(inputPath)
            val rotationStr = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
            retriever.release()
            rotationStr?.toIntOrNull()?.let { muxer.setOrientationHint(it) }
        } catch (_: Exception) {}

        val indexMap = HashMap<Int, Int>(trackCount)
        var maxBufferSize = 256 * 1024

        for (i in 0 until trackCount) {
            val format = extractor.getTrackFormat(i)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith("video/") || mime.startsWith("audio/")) {
                extractor.selectTrack(i)
                val dstIndex = muxer.addTrack(format)
                indexMap[i] = dstIndex
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                    val bufSize = format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                    if (bufSize > maxBufferSize) maxBufferSize = bufSize
                }
            }
        }

        val startUs = startMs * 1000L
        val endUs = if (endMs > 0) endMs * 1000L else Long.MAX_VALUE

        extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        muxer.start()

        val buffer = ByteBuffer.allocate(maxBufferSize)
        val bufferInfo = MediaCodec.BufferInfo()

        try {
            while (true) {
                bufferInfo.offset = 0
                bufferInfo.size = extractor.readSampleData(buffer, 0)
                if (bufferInfo.size < 0) {
                    break
                }
                val sampleTime = extractor.sampleTime
                if (sampleTime > endUs) {
                    break
                }
                if (sampleTime >= startUs) {
                    bufferInfo.presentationTimeUs = sampleTime - startUs
                    @Suppress("DEPRECATION")
                    bufferInfo.flags = extractor.sampleFlags
                    val trackIndex = extractor.sampleTrackIndex
                    val muxerTrack = indexMap[trackIndex]
                    if (muxerTrack != null) {
                        muxer.writeSampleData(muxerTrack, buffer, bufferInfo)
                    }
                }
                extractor.advance()
            }
        } finally {
            muxer.stop()
            muxer.release()
            extractor.release()
        }

        return outputPath
    }
}
