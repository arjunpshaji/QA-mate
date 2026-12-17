package com.example.qa_mate

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.content.ContextCompat
import java.io.File

class ScreenCaptureService : Service() {

    private val binder = LocalBinder()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaProjection: MediaProjection? = null
    private var projectionCallback: MediaProjection.Callback? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var mediaRecorder: MediaRecorder? = null
    private var currentOutputPath: String? = null
    private var isRecording = false
    private var isStopping = false

    inner class LocalBinder : Binder() {
        fun getService(): ScreenCaptureService = this@ScreenCaptureService
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onCreate() {
        super.onCreate()
        instance = this
        createNotificationChannel()
    }

    fun pauseRecording(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isRecording) {
            try {
                mediaRecorder?.pause()
                updateNotification("Screen Recording Paused", "QA Mate capture is currently paused")
                return true
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
        return false
    }

    fun resumeRecording(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isRecording) {
            try {
                mediaRecorder?.resume()
                updateNotification("Screen Recording Active", "QA Mate is currently capturing your screen")
                return true
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
        return false
    }

    private fun updateNotification(title: String, content: String) {
        try {
            val notificationIntent = Intent(this, MainActivity::class.java)
            val pendingIntent = PendingIntent.getActivity(
                this,
                0,
                notificationIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val notificationBuilder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notification = notificationBuilder
                .setContentTitle(title)
                .setContentText(content)
                .setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentIntent(pendingIntent)
                .setOngoing(true)
                .build()
            val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Exception) {}
    }

    fun stopRecordingAndCleanup(): String? {
        isStopping = true
        val path = stopRecordingInternal()
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {}
        stopSelf()
        return path
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action == ACTION_START) {
            val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0)
            @Suppress("DEPRECATION")
            val resultData = intent.getParcelableExtra<Intent>(EXTRA_RESULT_DATA)
            val outputPath = intent.getStringExtra(EXTRA_OUTPUT_PATH)
            val width = intent.getIntExtra(EXTRA_WIDTH, 720)
            val height = intent.getIntExtra(EXTRA_HEIGHT, 1280)
            val density = intent.getIntExtra(EXTRA_DENSITY, 1)
            val fps = intent.getIntExtra(EXTRA_FPS, 30)
            val bitrateBps = intent.getIntExtra(EXTRA_BITRATE, 6 * 1024 * 1024)
            val enableMic = intent.getBooleanExtra(EXTRA_ENABLE_MIC, true)

            val micGranted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.RECORD_AUDIO
            ) == PackageManager.PERMISSION_GRANTED
            val useMic = enableMic && micGranted

            startForegroundNotification(useMic)

            if (resultData != null && outputPath != null) {
                startRecording(
                    resultCode = resultCode,
                    resultData = resultData,
                    outputPath = outputPath,
                    width = width,
                    height = height,
                    density = density,
                    fps = fps,
                    bitrateBps = bitrateBps,
                    useMic = useMic,
                )
            } else {
                notifyStartFailed("Missing MediaProjection result or output path")
            }
        } else if (action == ACTION_STOP) {
            stopRecordingAndCleanup()
        }

        return START_NOT_STICKY
    }

    private fun startForegroundNotification(includeMicrophoneType: Boolean) {
        val notificationIntent = Intent(this, MainActivity::class.java)
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            notificationIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val notificationBuilder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val notification = notificationBuilder
            .setContentTitle("Screen Recording Active")
            .setContentText("QA Mate is currently capturing your screen")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && includeMicrophoneType) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun startRecording(
        resultCode: Int,
        resultData: Intent,
        outputPath: String,
        width: Int,
        height: Int,
        density: Int,
        fps: Int,
        bitrateBps: Int,
        useMic: Boolean
    ) {
        try {
            isStopping = false
            currentOutputPath = outputPath
            val file = File(outputPath)
            file.parentFile?.mkdirs()

            val projectionManager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            mediaProjection = projectionManager.getMediaProjection(resultCode, resultData)

            // Register callback on all API 21+ versions to detect external projection revocation.
            val cb = object : MediaProjection.Callback() {
                override fun onStop() {
                    if (!isStopping && isRecording) {
                        isStopping = true
                        val savedPath = stopRecordingInternal()
                        try {
                            stopForeground(STOP_FOREGROUND_REMOVE)
                        } catch (_: Exception) {}
                        stopSelf()
                        mainHandler.post {
                            externalStopListener?.invoke(savedPath)
                        }
                    }
                }
            }
            projectionCallback = cb
            mediaProjection?.registerCallback(cb, mainHandler)

            // Prepare recorder (with audio fallback to video-only if audio init fails)
            try {
                initRecorder(outputPath, width, height, fps, bitrateBps, useMic)
            } catch (micErr: Exception) {
                if (useMic) {
                    micErr.printStackTrace()
                    mediaRecorder?.release()
                    mediaRecorder = null
                    initRecorder(outputPath, width, height, fps, bitrateBps, false)
                } else {
                    throw micErr
                }
            }

            virtualDisplay = mediaProjection?.createVirtualDisplay(
                "ScreenCaptureService",
                width,
                height,
                density,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                mediaRecorder?.surface,
                null,
                null
            )

            mediaRecorder?.start()
            isRecording = true
            mainHandler.post {
                startResultListener?.invoke(true, null)
                startResultListener = null
            }
        } catch (e: Exception) {
            e.printStackTrace()
            notifyStartFailed(e.message ?: "Failed to initialize native screen recorder")
        }
    }

    private fun notifyStartFailed(reason: String) {
        stopRecordingInternal()
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {}
        stopSelf()
        mainHandler.post {
            startResultListener?.invoke(false, reason)
            startResultListener = null
        }
    }

    private fun initRecorder(
        outputPath: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrateBps: Int,
        useMic: Boolean
    ) {
        mediaRecorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            MediaRecorder(this)
        } else {
            @Suppress("DEPRECATION")
            MediaRecorder()
        }

        mediaRecorder?.apply {
            if (useMic) {
                setAudioSource(MediaRecorder.AudioSource.MIC)
            }
            setVideoSource(MediaRecorder.VideoSource.SURFACE)
            setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            setVideoEncoder(MediaRecorder.VideoEncoder.H264)
            if (useMic) {
                setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                setAudioEncodingBitRate(128_000)
                setAudioSamplingRate(44_100)
            }
            setVideoSize(width, height)
            setVideoFrameRate(fps)
            setVideoEncodingBitRate(bitrateBps)
            setOutputFile(outputPath)
            prepare()
        }
    }

    private fun stopRecordingInternal(): String? {
        val path = currentOutputPath
        try {
            if (isRecording) {
                mediaRecorder?.stop()
                mediaRecorder?.reset()
            }
        } catch (e: Exception) {
            e.printStackTrace()
        } finally {
            try {
                mediaRecorder?.release()
            } catch (_: Exception) {}
            mediaRecorder = null

            try {
                virtualDisplay?.release()
            } catch (_: Exception) {}
            virtualDisplay = null

            try {
                projectionCallback?.let { mediaProjection?.unregisterCallback(it) }
                mediaProjection?.stop()
            } catch (_: Exception) {}
            projectionCallback = null
            mediaProjection = null

            isRecording = false
        }
        return path
    }

    override fun onDestroy() {
        if (instance == this) {
            instance = null
        }
        stopRecordingInternal()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Screen Recording Service",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Notification displayed while recording the screen"
            }
            val notificationManager = getSystemService(NotificationManager::class.java)
            notificationManager?.createNotificationChannel(channel)
        }
    }

    companion object {
        var instance: ScreenCaptureService? = null
            private set

        var startResultListener: ((Boolean, String?) -> Unit)? = null
        var externalStopListener: ((String?) -> Unit)? = null

        const val CHANNEL_ID = "qa_mate_screen_recording_channel"
        const val NOTIFICATION_ID = 1001

        const val ACTION_START = "com.example.qa_mate.ACTION_START"
        const val ACTION_STOP = "com.example.qa_mate.ACTION_STOP"

        const val EXTRA_RESULT_CODE = "extra_result_code"
        const val EXTRA_RESULT_DATA = "extra_result_data"
        const val EXTRA_OUTPUT_PATH = "extra_output_path"
        const val EXTRA_WIDTH = "extra_width"
        const val EXTRA_HEIGHT = "extra_height"
        const val EXTRA_DENSITY = "extra_density"
        const val EXTRA_FPS = "extra_fps"
        const val EXTRA_BITRATE = "extra_bitrate"
        const val EXTRA_ENABLE_MIC = "extra_enable_mic"
    }
}
