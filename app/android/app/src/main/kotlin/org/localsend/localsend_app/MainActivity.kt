package org.localsend.localsend_app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.Cursor
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.media.MediaScannerConnection
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone


private const val CHANNEL = "org.localsend.localsend_app/localsend"
private const val ACTION_DIRECT_SEND = "org.localsend.omar_mod.DIRECT_SEND"
private const val ACTION_INCOMING_ACCEPT = "org.localsend.omar_mod.INCOMING_ACCEPT"
private const val ACTION_INCOMING_DECLINE = "org.localsend.omar_mod.INCOMING_DECLINE"
private const val ACTION_DISMISS_UPDATE = "com.vesec.app.DISMISS_UPDATE"
private const val ACTION_TRANSFER_CANCEL = "com.vesec.app.TRANSFER_CANCEL"
private const val ACTION_TRANSFER_OPEN = "com.vesec.app.TRANSFER_OPEN"
private const val INCOMING_CHANNEL_ID = "localsend_mod_incoming_requests"
private const val INCOMING_NOTIFICATION_ID = 4201
private const val UPDATE_CHANNEL_ID = "vesec_updates"
private const val UPDATE_NOTIFICATION_ID = 4202
private const val TRANSFER_CHANNEL_ID = "vesec_transfer_progress"
private const val TRANSFER_NOTIFICATION_ID = 4203
private const val REQUEST_CODE_PICK_DIRECTORY = 1
private const val REQUEST_CODE_PICK_DIRECTORY_PATH = 2
private const val REQUEST_CODE_PICK_FILE = 3
private const val REQUEST_CODE_LOCAL_NETWORK = 4
private const val REQUEST_CODE_RECORD_AUDIO = 5
private const val REQUEST_CODE_MEDIA_PROJECTION = 6
private const val EXTRA_REQUEST_PROJECTION_ACTION = "request_projection_action"

// Not available as a constant in compileSdk 36.
private const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
private const val API_LEVEL_ANDROID_17 = 37

class MainActivity : FlutterActivity() {
    private var pendingResult: MethodChannel.Result? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingDirectSend: Map<String, String?>? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var wifiLockRefCount = 0
    private var modMethodChannel: MethodChannel? = null
    private var incomingActionReceiver: BroadcastReceiver? = null
    private var pendingUpdateVersion: String? = null
    private var pendingAudioPermissionResult: MethodChannel.Result? = null
    private var voiceRecorder: MediaRecorder? = null
    private var voiceOutputPath: String? = null
    private var audioPlayer: MediaPlayer? = null
    private var audioCompleted = false
    private var tinyAsrBridge: TinyAsrBridge? = null
    private var pcmMicStreamer: PcmMicStreamer? = null

    /// share_handler drops share intents arriving via onNewIntent while the Dart side
    /// is not subscribed to its media stream yet, which happens when this singleTask
    /// activity is relaunched into an existing task while the app is still starting.
    /// Hold such intents back until Dart reports readiness ("shareIntentReady"), then
    /// replay them through the regular plugin path.
    private val pendingShareIntents = mutableListOf<Intent>()
    private var shareIntentReady = false

    private fun captureDirectSendIntent(intent: Intent?) {
        if (intent?.action == ACTION_DIRECT_SEND) {
            pendingDirectSend = mapOf(
                "file_path" to intent.getStringExtra("file_path"),
                "text" to intent.getStringExtra("text"),
                "target_alias" to intent.getStringExtra("target_alias"),
                "target_ip" to intent.getStringExtra("target_ip"),
            )
        }
    }

    override fun onNewIntent(intent: Intent) {
        if (intent.action == ACTION_DIRECT_SEND) {
            captureDirectSendIntent(intent)
            return
        }
        val projectionAction = intent.getStringExtra(EXTRA_REQUEST_PROJECTION_ACTION)
        if (!projectionAction.isNullOrEmpty()) {
            launchMediaProjectionIntent(projectionAction)
            return
        }
        if (intent.getBooleanExtra(FloatingCaptureService.EXTRA_REQUEST_AUDIO_PERMISSION, false)) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED
            ) {
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_CODE_RECORD_AUDIO)
            }
            return
        }
        if (!shareIntentReady && (intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE)) {
            pendingShareIntents.add(intent)
            return
        }
        super.onNewIntent(intent)
    }

    private fun onShareIntentReady() {
        shareIntentReady = true
        val pending = pendingShareIntents.toList()
        pendingShareIntents.clear()
        for (intent in pending) {
            super.onNewIntent(intent)
        }
    }

    private fun launchMediaProjectionIntent(action: String) {
        try {
            pendingProjectionAction = action
            val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            startActivityForResult(mpm.createScreenCaptureIntent(), REQUEST_CODE_MEDIA_PROJECTION)
        } catch (_: Exception) {
            pendingProjectionAction = FloatingCaptureService.PENDING_NONE
        }
    }

    // Overriding the static methods we need from the Java class, as described
    // in the documentation of `FlutterActivity.NewEngineIntentBuilder`
    companion object {
        private var activeActivityRef: WeakReference<MainActivity>? = null
        private var pendingProjectionAction: String = FloatingCaptureService.PENDING_NONE

        fun withNewEngine(): NewEngineIntentBuilder {
            return NewEngineIntentBuilder(MainActivity::class.java)
        }

        fun createDefaultIntent(launchContext: Context): Intent {
            return withNewEngine().build(launchContext)
        }

        fun requestMediaProjection(context: Context, action: String) {
            pendingProjectionAction = action
            val activity = activeActivityRef?.get()
            if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
                activity.runOnUiThread {
                    activity.launchMediaProjectionIntent(action)
                }
                return
            }
            try {
                val launch = Intent(context, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    putExtra(EXTRA_REQUEST_PROJECTION_ACTION, action)
                }
                context.startActivity(launch)
            } catch (_: Exception) {
                pendingProjectionAction = FloatingCaptureService.PENDING_NONE
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        activeActivityRef = WeakReference(this)
        captureDirectSendIntent(intent)
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        )
        modMethodChannel = channel
        FloatingCaptureService.captureListener = { path, type ->
            runOnUiThread {
                modMethodChannel?.invokeMethod(
                    "onFloatingCaptureResult",
                    mapOf("path" to path, "type" to type),
                )
            }
        }
        intent?.getStringExtra(EXTRA_REQUEST_PROJECTION_ACTION)?.let { action ->
            if (action.isNotEmpty()) {
                intent.removeExtra(EXTRA_REQUEST_PROJECTION_ACTION)
                launchMediaProjectionIntent(action)
            }
        }
        registerIncomingActionReceiver()
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickDirectory" -> {
                    pendingResult = result
                    openDirectoryPicker(onlyPath = false)
                }

                "pickFiles" -> {
                    pendingResult = result
                    openFilePicker()
                }

                "pickDirectoryPath" -> {
                    pendingResult = result
                    openDirectoryPicker(onlyPath = true)
                }

                "createDirectory" -> handleCreateDirectory(call, result)

                "getFileDescriptor" -> handleGetFileDescriptor(call, result)

                "createFile" -> handleCreateFile(call, result)

                "openFileForWriting" -> handleOpenFileForWriting(call, result)

                "scanFile" -> handleScanFile(call, result)

                "openContentUri" -> {
                    openUri(context, call.argument<String>("uri")!!)
                    result.success(null)
                }

                "openGallery" -> {
                    openGallery()
                    result.success(null)
                }

                "shareIntentReady" -> {
                    onShareIntentReady()
                    result.success(null)
                }

                "isAnimationsEnabled" -> {
                    result.success(isAnimationsEnabled())
                }

                "getDownloadsDirectory" -> {
                    result.success(getDownloadsDirectory())
                }

                "isIgnoringBatteryOptimizations" -> {
                    val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                    result.success(pm.isIgnoringBatteryOptimizations(packageName))
                }

                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }

                "consumeDirectSendIntent" -> {
                    val data = pendingDirectSend
                    pendingDirectSend = null
                    result.success(data)
                }

                "acquireWifiLock" -> {
                    acquireWifiLock()
                    result.success(null)
                }

                "releaseWifiLock" -> {
                    releaseWifiLock()
                    result.success(null)
                }

                "getFreeDiskSpace" -> {
                    val path = call.argument<String>("path")
                    result.success(getFreeDiskSpace(path))
                }

                "getBatteryAndThermalStatus" -> {
                    result.success(getBatteryAndThermalStatus())
                }

                "showIncomingRequestNotification" -> {
                    val title = call.argument<String>("title") ?: "VeSec"
                    val body = call.argument<String>("body") ?: ""
                    val acceptLabel = call.argument<String>("acceptLabel") ?: "Accept"
                    val declineLabel = call.argument<String>("declineLabel") ?: "Decline"
                    showIncomingRequestNotification(title, body, acceptLabel, declineLabel)
                    result.success(null)
                }

                "cancelIncomingRequestNotification" -> {
                    cancelIncomingRequestNotification()
                    result.success(null)
                }

                "showUpdateNotification" -> {
                    val title = call.argument<String>("title") ?: "VeSec"
                    val body = call.argument<String>("body") ?: ""
                    val version = call.argument<String>("version") ?: ""
                    val updateLabel = call.argument<String>("updateLabel") ?: "Update Now"
                    val dismissLabel = call.argument<String>("dismissLabel") ?: "× Dismiss"
                    showUpdateNotification(title, body, version, updateLabel, dismissLabel)
                    result.success(null)
                }

                "cancelUpdateNotification" -> {
                    cancelUpdateNotification()
                    result.success(null)
                }

                "showTransferProgressNotification" -> {
                    val sessionId = call.argument<String>("sessionId") ?: ""
                    val title = call.argument<String>("title") ?: "VeSec"
                    val body = call.argument<String>("body") ?: ""
                    val progress = (call.argument<Int>("progress") ?: 0).coerceIn(0, 100)
                    val cancelLabel = call.argument<String>("cancelLabel") ?: "إلغاء"
                    showTransferProgressNotification(sessionId, title, body, progress, cancelLabel)
                    result.success(null)
                }

                "showTransferCompleteNotification" -> {
                    val title = call.argument<String>("title") ?: "VeSec"
                    val body = call.argument<String>("body") ?: ""
                    val openLabel = call.argument<String>("openLabel") ?: "فتح الملف"
                    val path = call.argument<String>("path") ?: ""
                    val isFolder = call.argument<Boolean>("isFolder") ?: false
                    showTransferCompleteNotification(title, body, openLabel, path, isFolder)
                    result.success(null)
                }

                "cancelTransferNotification" -> {
                    cancelTransferNotification()
                    result.success(null)
                }

                "canRequestPackageInstalls" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else {
                        true
                    }
                    result.success(allowed)
                }

                "openInstallPermissionSettings" -> {
                    openInstallPermissionSettings()
                    result.success(null)
                }

                "installApk" -> handleInstallApk(call, result)

                "startVoiceRecording" -> handleStartVoiceRecording(result)

                "stopVoiceRecording" -> handleStopVoiceRecording(result)

                "cancelVoiceRecording" -> {
                    cancelVoiceRecording()
                    result.success(null)
                }

                "playAudio" -> handlePlayAudio(call, result)

                "pauseAudio" -> {
                    try {
                        audioPlayer?.takeIf { it.isPlaying }?.pause()
                    } catch (_: Exception) {
                    }
                    result.success(null)
                }

                "resumeAudio" -> {
                    try {
                        audioCompleted = false
                        audioPlayer?.start()
                    } catch (_: Exception) {
                    }
                    result.success(null)
                }

                "seekAudio" -> {
                    val posMs = call.argument<Int>("positionMs") ?: 0
                    try {
                        audioCompleted = false
                        audioPlayer?.seekTo(posMs.coerceAtLeast(0))
                    } catch (_: Exception) {
                    }
                    result.success(null)
                }

                "stopAudio" -> {
                    stopAudioPlayer()
                    result.success(null)
                }

                "getAudioState" -> {
                    val player = audioPlayer
                    val state = if (player == null) {
                        mapOf("playing" to false, "completed" to audioCompleted, "positionMs" to 0, "durationMs" to 0)
                    } else {
                        try {
                            mapOf(
                                "playing" to player.isPlaying,
                                "completed" to audioCompleted,
                                "positionMs" to player.currentPosition,
                                "durationMs" to player.duration.coerceAtLeast(0),
                            )
                        } catch (_: Exception) {
                            mapOf("playing" to false, "completed" to true, "positionMs" to 0, "durationMs" to 0)
                        }
                    }
                    result.success(state)
                }

                "canDrawOverlays" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        Settings.canDrawOverlays(this)
                    } else {
                        true
                    }
                    result.success(allowed)
                }

                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        try {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName"),
                            )
                            startActivity(intent)
                        } catch (_: Exception) {
                        }
                    }
                    result.success(null)
                }

                "startFloatingCaptureBubble" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        Settings.canDrawOverlays(this)
                    } else {
                        true
                    }
                    if (!allowed) {
                        result.success(false)
                    } else {
                        try {
                            val serviceIntent = Intent(this, FloatingCaptureService::class.java).apply {
                                action = FloatingCaptureService.ACTION_START_BUBBLE
                            }
                            startService(serviceIntent)
                            result.success(true)
                        } catch (e: Exception) {
                            Log.e("MainActivity", "Failed to start FloatingCaptureService bubble", e)
                            result.success(false)
                        }
                    }
                }

                "stopFloatingCaptureBubble" -> {
                    try {
                        val serviceIntent = Intent(this, FloatingCaptureService::class.java).apply {
                            action = FloatingCaptureService.ACTION_STOP_SERVICE
                        }
                        startService(serviceIntent)
                    } catch (_: Exception) {
                    }
                    result.success(null)
                }

                "isAccessibilityScreenshotEnabled" -> {
                    result.success(
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && VeSecScreenshotAccessibilityService.isEnabled(),
                    )
                }

                "openAccessibilitySettings" -> {
                    try {
                        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(intent)
                    } catch (e: Exception) {
                        Log.e("MainActivity", "Failed to open accessibility settings", e)
                    }
                    result.success(null)
                }

                "requestLocalNetworkPermission" -> {
                    if (hasLocalNetworkPermission()) {
                        result.success(true)
                    } else {
                        pendingPermissionResult = result
                        requestPermissions(arrayOf(PERMISSION_ACCESS_LOCAL_NETWORK), REQUEST_CODE_LOCAL_NETWORK)
                    }
                }

                "tinyAsrTranscribe" -> {
                    val audioPath = call.argument<String>("audioPath").orEmpty()
                    val modelDir = call.argument<String>("modelDir").orEmpty()
                    val lang = call.argument<String>("lang").orEmpty().ifEmpty { "ar" }
                    val bridge = tinyAsrBridge ?: TinyAsrBridge(this) { progress, partial ->
                        modMethodChannel?.invokeMethod(
                            "onTinyAsrProgress",
                            mapOf("progress" to progress, "partial" to partial),
                        )
                    }.also { tinyAsrBridge = it }
                    bridge.transcribe(audioPath, modelDir, lang) { res ->
                        res.fold(
                            onSuccess = { text -> result.success(text) },
                            onFailure = { err -> result.error("TINYASR_ERROR", err.message ?: "Transcription failed", null) },
                        )
                    }
                }

                "tinyAsrCancel" -> {
                    tinyAsrBridge?.cancel()
                    result.success(null)
                }

                "startPcmMicStream" -> {
                    if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                        result.error("MIC_PERMISSION_DENIED", "RECORD_AUDIO permission not granted", null)
                        return@setMethodCallHandler
                    }
                    val streamer = pcmMicStreamer ?: PcmMicStreamer { chunk ->
                        modMethodChannel?.invokeMethod("onPcmChunk", chunk)
                    }.also { pcmMicStreamer = it }
                    result.success(streamer.start())
                }

                "stopPcmMicStream" -> {
                    pcmMicStreamer?.stop()
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun acquireWifiLock() {
        try {
            if (wifiLock == null) {
                val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wifiManager.createWifiLock(mode, "VeSec:TransferWifiLock").apply {
                    setReferenceCounted(false)
                }
            }
            wifiLockRefCount++
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseWifiLock() {
        try {
            if (wifiLockRefCount > 0) {
                wifiLockRefCount--
            }
            if (wifiLockRefCount == 0 && wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (_: Exception) {
        }
    }

    @Suppress("DEPRECATION")
    private fun getFreeDiskSpace(path: String?): Long? {
        return try {
            val target = if (!path.isNullOrBlank() && !path.startsWith("content://") && File(path).exists()) {
                path
            } else {
                Environment.getExternalStorageDirectory().absolutePath
            }
            StatFs(target).availableBytes
        } catch (_: Exception) {
            null
        }
    }

    private fun getBatteryAndThermalStatus(): Map<String, Any> {
        val batteryStatus = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = batteryStatus?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = batteryStatus?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val percent = if (level >= 0 && scale > 0) (level * 100 / scale) else 100
        val status = batteryStatus?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL
        val thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                pm.currentThermalStatus
            } catch (_: Exception) {
                0
            }
        } else {
            0
        }
        return mapOf(
            "level" to percent,
            "isCharging" to isCharging,
            "thermalStatus" to thermalStatus,
        )
    }

    @SuppressLint("UnspecifiedRegisterReceiverFlag")
    private fun registerIncomingActionReceiver() {
        if (incomingActionReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                when (intent?.action) {
                    ACTION_INCOMING_ACCEPT -> {
                        cancelIncomingRequestNotification()
                        modMethodChannel?.invokeMethod("onIncomingRequestAction", "accept")
                    }
                    ACTION_INCOMING_DECLINE -> {
                        cancelIncomingRequestNotification()
                        modMethodChannel?.invokeMethod("onIncomingRequestAction", "decline")
                    }
                    ACTION_DISMISS_UPDATE -> {
                        val version = intent.getStringExtra("version") ?: pendingUpdateVersion ?: ""
                        cancelUpdateNotification()
                        modMethodChannel?.invokeMethod(
                            "onUpdateNotificationAction",
                            mapOf("action" to "dismiss", "version" to version),
                        )
                    }
                    ACTION_TRANSFER_CANCEL -> {
                        val sessionId = intent.getStringExtra("sessionId") ?: ""
                        cancelTransferNotification()
                        modMethodChannel?.invokeMethod(
                            "onTransferNotificationAction",
                            mapOf("action" to "cancel", "sessionId" to sessionId),
                        )
                    }
                    ACTION_TRANSFER_OPEN -> {
                        val path = intent.getStringExtra("path") ?: ""
                        val isFolder = intent.getBooleanExtra("isFolder", false)
                        cancelTransferNotification()
                        modMethodChannel?.invokeMethod(
                            "onTransferNotificationAction",
                            mapOf("action" to "open", "path" to path, "isFolder" to isFolder),
                        )
                    }
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(ACTION_INCOMING_ACCEPT)
            addAction(ACTION_INCOMING_DECLINE)
            addAction(ACTION_DISMISS_UPDATE)
            addAction(ACTION_TRANSFER_CANCEL)
            addAction(ACTION_TRANSFER_OPEN)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        incomingActionReceiver = receiver
    }

    private fun showUpdateNotification(
        title: String,
        body: String,
        version: String,
        updateLabel: String,
        dismissLabel: String,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            pendingUpdateVersion = version
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    UPDATE_CHANNEL_ID,
                    "VeSec Updates",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    description = "Alerts when a new VeSec release is available"
                }
                nm.createNotificationChannel(channel)
            }

            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0

            val openIntent = Intent(this, MainActivity::class.java).apply {
                this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra("open_update", true)
            }
            val openPending = PendingIntent.getActivity(this, 10, openIntent, flags)

            val dismissIntent = Intent(ACTION_DISMISS_UPDATE).apply {
                setPackage(packageName)
                putExtra("version", version)
            }
            val dismissPending = PendingIntent.getBroadcast(this, 11, dismissIntent, flags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, UPDATE_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this).setPriority(Notification.PRIORITY_DEFAULT)
            }

            val notification = builder
                .setSmallIcon(applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .setContentIntent(openPending)
                .addAction(Notification.Action.Builder(null, updateLabel, openPending).build())
                .addAction(Notification.Action.Builder(null, dismissLabel, dismissPending).build())
                .build()

            nm.notify(UPDATE_NOTIFICATION_ID, notification)
        } catch (_: Exception) {
        }
    }

    private fun cancelUpdateNotification() {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(UPDATE_NOTIFICATION_ID)
        } catch (_: Exception) {
        }
    }

    private fun showIncomingRequestNotification(title: String, body: String, acceptLabel: String, declineLabel: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    INCOMING_CHANNEL_ID,
                    "VeSec Incoming Transfers",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "High-priority alerts for incoming VeSec file requests"
                    enableVibration(false)
                }
                nm.createNotificationChannel(channel)
            }

            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0

            val openIntent = Intent(this, MainActivity::class.java).apply {
                this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPending = PendingIntent.getActivity(this, 0, openIntent, flags)

            val acceptIntent = Intent(ACTION_INCOMING_ACCEPT).setPackage(packageName)
            val acceptPending = PendingIntent.getBroadcast(this, 1, acceptIntent, flags)

            val declineIntent = Intent(ACTION_INCOMING_DECLINE).setPackage(packageName)
            val declinePending = PendingIntent.getBroadcast(this, 2, declineIntent, flags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, INCOMING_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this).setPriority(Notification.PRIORITY_HIGH)
            }

            val notification = builder
                .setSmallIcon(applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .setContentIntent(openPending)
                .addAction(Notification.Action.Builder(null, acceptLabel, acceptPending).build())
                .addAction(Notification.Action.Builder(null, declineLabel, declinePending).build())
                .build()

            nm.notify(INCOMING_NOTIFICATION_ID, notification)
        } catch (_: Exception) {
        }
    }

    private fun cancelIncomingRequestNotification() {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(INCOMING_NOTIFICATION_ID)
        } catch (_: Exception) {
        }
    }

    private fun ensureTransferChannel(nm: NotificationManager) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                TRANSFER_CHANNEL_ID,
                "VeSec Transfers",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                setSound(null, null)
                enableVibration(false)
            }
            nm.createNotificationChannel(channel)
        }
    }

    private fun showTransferProgressNotification(
        sessionId: String,
        title: String,
        body: String,
        progress: Int,
        cancelLabel: String,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            ensureTransferChannel(nm)

            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }

            val openIntent = Intent(this, MainActivity::class.java).apply {
                this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPending = PendingIntent.getActivity(this, 30, openIntent, flags)

            val cancelIntent = Intent(ACTION_TRANSFER_CANCEL).setPackage(packageName).apply {
                putExtra("sessionId", sessionId)
            }
            val cancelPending = PendingIntent.getBroadcast(this, 31, cancelIntent, flags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, TRANSFER_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
            }

            val notification = builder
                .setSmallIcon(applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(body)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setProgress(100, progress, false)
                .setContentIntent(openPending)
                .addAction(Notification.Action.Builder(null, cancelLabel, cancelPending).build())
                .build()

            nm.notify(TRANSFER_NOTIFICATION_ID, notification)
        } catch (_: Exception) {
        }
    }

    private fun showTransferCompleteNotification(
        title: String,
        body: String,
        openLabel: String,
        path: String,
        isFolder: Boolean,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            ensureTransferChannel(nm)

            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }

            val openAppIntent = Intent(this, MainActivity::class.java).apply {
                this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openAppPending = PendingIntent.getActivity(this, 32, openAppIntent, flags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, TRANSFER_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
            }

            builder
                .setSmallIcon(applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(body)
                .setOngoing(false)
                .setAutoCancel(true)
                .setProgress(0, 0, false)
                .setContentIntent(openAppPending)

            if (path.isNotEmpty()) {
                val actionIntent = Intent(ACTION_TRANSFER_OPEN).setPackage(packageName).apply {
                    putExtra("path", path)
                    putExtra("isFolder", isFolder)
                }
                val actionPending = PendingIntent.getBroadcast(this, 33, actionIntent, flags)
                builder.addAction(Notification.Action.Builder(null, openLabel, actionPending).build())
            }

            nm.notify(TRANSFER_NOTIFICATION_ID, builder.build())
        } catch (_: Exception) {
        }
    }

    private fun cancelTransferNotification() {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(TRANSFER_NOTIFICATION_ID)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        try {
            if (activeActivityRef?.get() === this) {
                activeActivityRef = null
            }
            FloatingCaptureService.captureListener = null
            incomingActionReceiver?.let { unregisterReceiver(it) }
            incomingActionReceiver = null
            wifiLockRefCount = 0
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
            cancelVoiceRecording()
            stopAudioPlayer()
            tinyAsrBridge?.destroy()
            tinyAsrBridge = null
            pcmMicStreamer?.stop()
            pcmMicStreamer = null
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimizations() {
        try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        } catch (_: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            } catch (_: Exception) {
            }
        }
    }

    private fun openInstallPermissionSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                val intent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(intent)
            } catch (_: Exception) {
                try {
                    startActivity(
                        Intent(Settings.ACTION_SECURITY_SETTINGS).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        },
                    )
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun handleInstallApk(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "Missing APK path", null)
            return
        }

        val rawFile = File(path)
        if (!rawFile.exists() || !rawFile.isFile) {
            result.error("FILE_NOT_FOUND", "APK file not found at $path", null)
            return
        }

        try {
            val authority = "$packageName.fileprovider"
            var apkFile = rawFile.canonicalFile
            val uri = try {
                FileProvider.getUriForFile(this, authority, apkFile)
            } catch (_: IllegalArgumentException) {
                // Stage into app cacheDir (guaranteed covered by <cache-path path="." /> in file_paths.xml)
                // to handle symlink mismatches (/data/user/0 vs /data/data) or alternate temp directories.
                val staged = File(cacheDir, "vesec_update.apk")
                if (apkFile.absolutePath != staged.absolutePath) {
                    apkFile.copyTo(staged, overwrite = true)
                }
                apkFile = staged
                FileProvider.getUriForFile(this, authority, apkFile)
            }

            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                clipData = ClipData.newRawUri("", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            val detail = "${e.javaClass.simpleName}: ${e.message ?: "Failed to launch APK installer"}"
            result.error("INSTALL_FAILED", detail, null)
        }
    }

    /// Android 17+ gates local network access behind a runtime permission; older versions grant it implicitly.
    private fun hasLocalNetworkPermission(): Boolean {
        if (Build.VERSION.SDK_INT < API_LEVEL_ANDROID_17) {
            return true
        }
        return checkSelfPermission(PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
    }

    private fun handleStartVoiceRecording(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingAudioPermissionResult?.success(false)
            pendingAudioPermissionResult = result
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_CODE_RECORD_AUDIO)
            return
        }
        result.success(startVoiceRecordingInternal())
    }

    private fun startVoiceRecordingInternal(): Boolean {
        cancelVoiceRecording()
        return try {
            val outFile = File(cacheDir, "vesec_voice_${System.currentTimeMillis()}.m4a")
            voiceOutputPath = outFile.absolutePath
            val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                MediaRecorder(this)
            } else {
                @Suppress("DEPRECATION")
                MediaRecorder()
            }
            recorder.apply {
                setAudioSource(MediaRecorder.AudioSource.MIC)
                setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                setAudioEncodingBitRate(96000)
                setAudioSamplingRate(44100)
                setOutputFile(outFile.absolutePath)
                prepare()
                start()
            }
            voiceRecorder = recorder
            true
        } catch (_: Exception) {
            cancelVoiceRecording()
            false
        }
    }

    private fun handleStopVoiceRecording(result: MethodChannel.Result) {
        val recorder = voiceRecorder
        val outPath = voiceOutputPath
        voiceRecorder = null
        voiceOutputPath = null
        if (recorder == null || outPath == null) {
            result.success(null)
            return
        }
        try {
            recorder.stop()
            recorder.release()
            val file = File(outPath)
            if (file.exists() && file.length() > 0) {
                result.success(outPath)
            } else {
                file.delete()
                result.success(null)
            }
        } catch (_: Exception) {
            try {
                recorder.release()
            } catch (_: Exception) {
            }
            try {
                File(outPath).delete()
            } catch (_: Exception) {
            }
            result.success(null)
        }
    }

    private fun cancelVoiceRecording() {
        val recorder = voiceRecorder
        val outPath = voiceOutputPath
        voiceRecorder = null
        voiceOutputPath = null
        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Exception) {
            }
            try {
                recorder.release()
            } catch (_: Exception) {
            }
        }
        if (outPath != null) {
            try {
                val f = File(outPath)
                if (f.exists()) f.delete()
            } catch (_: Exception) {
            }
        }
    }

    private fun handlePlayAudio(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank()) {
            result.error("INVALID_PATH", "Audio file path is empty", null)
            return
        }
        val file = File(path)
        if (!file.exists()) {
            result.error("FILE_NOT_FOUND", "Audio file not found", null)
            return
        }
        stopAudioPlayer()
        try {
            audioCompleted = false
            val player = MediaPlayer().apply {
                setDataSource(path)
                setOnCompletionListener {
                    audioCompleted = true
                }
                prepare()
                start()
            }
            audioPlayer = player
            result.success(player.duration.coerceAtLeast(0))
        } catch (e: Exception) {
            stopAudioPlayer()
            result.error("AUDIO_PLAY_FAILED", e.message ?: "Could not play audio", null)
        }
    }

    private fun stopAudioPlayer() {
        val player = audioPlayer
        audioPlayer = null
        if (player != null) {
            try {
                if (player.isPlaying) {
                    player.stop()
                }
            } catch (_: Exception) {
            }
            try {
                player.release()
            } catch (_: Exception) {
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_CODE_LOCAL_NETWORK) {
            pendingPermissionResult?.success(grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
            pendingPermissionResult = null
        } else if (requestCode == REQUEST_CODE_RECORD_AUDIO) {
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            val cb = pendingAudioPermissionResult
            pendingAudioPermissionResult = null
            if (cb != null) {
                if (granted) {
                    cb.success(startVoiceRecordingInternal())
                } else {
                    cb.success(false)
                }
            }
        }
    }

    /// Absolute path of the shared "Download" directory (usually /storage/emulated/0/Download).
    @Suppress("DEPRECATION")
    private fun getDownloadsDirectory(): String {
        return Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).absolutePath
    }

    private fun isAnimationsEnabled() : Boolean {
        return Settings.Global.getFloat(this.getContentResolver(),
            Settings.Global.ANIMATOR_DURATION_SCALE, 1.0f) != 0.0f;
    }

    private fun handleScanFile(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank() || !File(path).isAbsolute) {
            result.error("INVALID_ARGUMENT", "Expected an absolute filesystem path", null)
            return
        }

        try {
            MediaScannerConnection.scanFile(applicationContext, arrayOf(path), null) { _, uri ->
                result.success(uri != null)
            }
        } catch (e: Exception) {
            result.error("SCAN_FAILED", e.message ?: "Failed to scan file", null)
        }
    }

    private fun handleGetFileDescriptor(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "r")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            // Ownership of the detached descriptor is transferred to the caller. It must be
            // closed by Rust (or whichever native consumer receives it) after use.
            parcelFileDescriptor.use {
                result.success(it.detachFd())
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null)
        }
    }

    /// Creates a new file inside a SAF directory and opens it for writing.
    ///
    /// Returns the URI of the created document (Android may rename the file on
    /// collisions) and an owned writable file descriptor. The descriptor must be
    /// closed by the native consumer it is passed to.
    private fun handleCreateFile(call: MethodCall, result: MethodChannel.Result) {
        val parentUriString = call.argument<String>("parentUri")
        val fileName = call.argument<String>("fileName")
        if (parentUriString == null || fileName == null) {
            result.error("INVALID_ARGUMENT", "Missing parentUri or fileName", null)
            return
        }

        try {
            val parentUri = Uri.parse(parentUriString)

            // A pure tree URI (content://…/tree/X) must be converted to its
            // document form before it can be used as a parent document.
            val segments = parentUri.pathSegments
            val parentDocumentUri = if (segments.size == 2 && segments[0] == "tree") {
                DocumentsContract.buildDocumentUriUsingTree(
                    parentUri,
                    DocumentsContract.getTreeDocumentId(parentUri)
                )
            } else {
                parentUri
            }

            // Providers append an extension when the MIME type does not match the one Android maps the
            // file's extension to (e.g. "test.conf" as text/plain becomes "test.conf.txt"), so derive it
            // from the same map. application/octet-stream keeps the name as-is for unknown extensions.
            val extension = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            val mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                ?: "application/octet-stream"

            val documentUri =
                DocumentsContract.createDocument(contentResolver, parentDocumentUri, mimeType, fileName)
            if (documentUri == null) {
                result.error("CREATE_FAILED", "Could not create $fileName in $parentUriString", null)
                return
            }

            // "wt" is write + truncate: the document is new, unless the provider
            // handed out an existing one instead of creating a second document.
            val parcelFileDescriptor = contentResolver.openFileDescriptor(documentUri, "wt")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            parcelFileDescriptor.use {
                result.success(
                    mapOf(
                        "uri" to documentUri.toString(),
                        "fd" to it.detachFd(),
                    )
                )
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("CREATE_FAILED", e.message ?: "Failed to create file", null)
        }
    }

    /// Opens an existing document created by [handleCreateFile] for writing,
    /// discarding its current content.
    ///
    /// Used to write a file again after a failed attempt, so that it keeps its
    /// name instead of being created a second time under a numbered one.
    ///
    /// Returns an owned writable file descriptor. It stays open after this call
    /// and must be closed by the native consumer it is passed to.
    private fun handleOpenFileForWriting(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            // "wt" is write + truncate. A document provider may ignore the
            // truncation, so the writer additionally shortens the file itself.
            val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "wt")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            parcelFileDescriptor.use {
                result.success(it.detachFd())
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null)
        }
    }

    private fun openDirectoryPicker(onlyPath: Boolean) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        startActivityForResult(
            intent,
            if (onlyPath) REQUEST_CODE_PICK_DIRECTORY_PATH else REQUEST_CODE_PICK_DIRECTORY
        )
    }

    private fun openFilePicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            putExtra("multi-pick", true)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(intent, REQUEST_CODE_PICK_FILE)
    }

    @SuppressLint("WrongConstant")
    @Override
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_MEDIA_PROJECTION) {
            val action = pendingProjectionAction
            pendingProjectionAction = FloatingCaptureService.PENDING_NONE
            if (resultCode == Activity.RESULT_OK && data != null) {
                try {
                    val serviceIntent = Intent(this, FloatingCaptureService::class.java).apply {
                        this.action = FloatingCaptureService.ACTION_SET_PROJECTION
                        putExtra(FloatingCaptureService.EXTRA_RESULT_CODE, resultCode)
                        putExtra(FloatingCaptureService.EXTRA_PROJECTION_DATA, data)
                        putExtra(FloatingCaptureService.EXTRA_PENDING_ACTION, action)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(serviceIntent)
                    } else {
                        startService(serviceIntent)
                    }
                    if (action == FloatingCaptureService.PENDING_SCREENSHOT ||
                        action == FloatingCaptureService.PENDING_PARTIAL_SCREENSHOT ||
                        action == FloatingCaptureService.PENDING_RECORD
                    ) {
                        moveTaskToBack(true)
                    }
                } catch (e: Exception) {
                    Log.e("MainActivity", "Failed to pass MediaProjection to FloatingCaptureService", e)
                }
            }
            return
        }
        if (resultCode == Activity.RESULT_CANCELED) {
            pendingResult?.error("CANCELED", "Canceled", null)
            pendingResult = null
            return
        }

        if (resultCode != Activity.RESULT_OK || data == null) {
            pendingResult?.error("Error $resultCode", "Failed to access directory or file", null)
            pendingResult = null
            return
        }

        when (requestCode) {
            REQUEST_CODE_PICK_DIRECTORY -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)

                    val files = mutableListOf<FileInfo>()
                    listFiles(uri, files)
                    val resultData = PickDirectoryResult(uri.toString(), files)
                    pendingResult?.success(resultData.toMap())
                    pendingResult = null
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_DIRECTORY_PATH -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)
                    pendingResult?.success(uri.toString())
                    pendingResult = null
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_FILE -> {
                val uriList: List<Uri> = when {
                    data.clipData != null -> {
                        val clipData = data.clipData
                        val uris = mutableListOf<Uri>()
                        for (i in 0 until clipData!!.itemCount) {
                            uris.add(clipData.getItemAt(i).uri)
                        }
                        uris
                    }

                    data.data != null -> listOf(data.data!!)
                    else -> {
                        pendingResult?.error("Error", "Failed to access file", null)
                        return
                    }
                }

                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)

                val resultList = mutableListOf<FileInfo>()
                for (uri in uriList) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)
                    val documentFile = FastDocumentFile.fromDocumentUri(this, uri)
                    if (documentFile == null) {
                        pendingResult?.error("Error", "Failed to access file", null)
                        return
                    }
                    resultList.add(
                        FileInfo(
                            name = documentFile.name,
                            size = documentFile.size,
                            uri = uri.toString(),
                            lastModified = documentFile.lastModified?.toRfc3339(),
                        )
                    )
                }

                pendingResult?.success(resultList.map { it.toMap() })
                pendingResult = null
            }
        }
    }

    private fun listFiles(uri: Uri, files: MutableList<FileInfo>) {
        val pickedDir: FastDocumentFile = FastDocumentFile.fromTreeUri(this, uri)

        for (file in pickedDir.listFiles()) {
            if (file.isDirectory) {
                // Recursive call
                listFiles(file.uri, files)
            } else if (file.isFile) {
                files.add(
                    FileInfo(
                        name = file.name,
                        size = file.size,
                        uri = file.uri.toString(),
                        lastModified = file.lastModified?.toRfc3339(),
                    ),
                )
            }
        }
    }

    @SuppressLint("WrongConstant")
    private fun handleCreateDirectory(call: MethodCall, result: MethodChannel.Result) {
        val documentUri = Uri.parse(call.argument<String>("documentUri")!!)
        val directoryName = call.argument<String>("directoryName")!!

        if (folderExists(documentUri, directoryName)) {
            result.success(null)
            return
        }

        DocumentsContract.createDocument(
            context.contentResolver, documentUri, DocumentsContract.Document.MIME_TYPE_DIR,
            directoryName
        )

        result.success(null)
    }

    private fun folderExists(documentUri: Uri, folderName: String): Boolean {
        var cursor: Cursor? = null
        try {
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(documentUri, DocumentsContract.getDocumentId(documentUri))
            cursor = contentResolver.query(
                childrenUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE
                ),
                null,
                null,
                null,
            )

            if (cursor != null) {
                while (cursor.moveToNext()) {
                    val displayName = cursor.getString(0)
                    val mimeType = cursor.getString(1)

                    if (folderName == displayName && DocumentsContract.Document.MIME_TYPE_DIR == mimeType) {
                        return true
                    }
                }
            }
        } finally {
            cursor?.close()
        }
        return false
    }

    private fun openGallery() {
        val intent = Intent()
        intent.action = Intent.ACTION_VIEW
        intent.type = "image/*"
        startActivity(intent)
    }
}

data class PickDirectoryResult(
    val directoryUri: String,
    val files: List<FileInfo>,
) {
    fun toMap(): Map<String, Any> {
        return mapOf(
            "directoryUri" to directoryUri,
            "files" to files.map { it.toMap() }
        )
    }
}

data class FileInfo(
    val name: String,
    val size: Long,
    val uri: String,
    val lastModified: String?
) {
    fun toMap(): Map<String, Any?> {
        return mapOf(
            "name" to name,
            "size" to size,
            "uri" to uri,
            "lastModified" to lastModified
        )
    }
}

/// Formats milliseconds since epoch as an RFC 3339 string in UTC.
private fun Long.toRfc3339(): String {
    val format = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
    format.timeZone = TimeZone.getTimeZone("UTC")
    return format.format(Date(this))
}
