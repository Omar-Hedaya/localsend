import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('org.localsend.localsend_app/localsend');

/// Payload extracted from an Android `org.localsend.omar_mod.DIRECT_SEND` intent.
class DirectSendPayload {
  final String? filePath;
  final String? text;
  final String? targetAlias;
  final String? targetIp;

  const DirectSendPayload({
    this.filePath,
    this.text,
    this.targetAlias,
    this.targetIp,
  });
}

/// Battery and thermal snapshot from Android system services.
class BatteryThermalStatus {
  final int level; // 0..100
  final bool isCharging;
  final int thermalStatus; // PowerManager.THERMAL_STATUS_* (0 = none)

  const BatteryThermalStatus({
    required this.level,
    required this.isCharging,
    required this.thermalStatus,
  });
}

/// Returns `true` when Android battery optimization is already disabled for this app.
/// Always returns `true` on non-Android platforms.
Future<bool> isIgnoringBatteryOptimizations() async {
  if (!Platform.isAndroid) return true;
  try {
    return await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;
  } catch (_) {
    return false;
  }
}

/// Opens the Android system prompt/settings to exclude the app from battery optimization.
Future<void> requestIgnoreBatteryOptimizations() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
  } catch (_) {}
}

/// Reads and clears any pending `org.localsend.omar_mod.DIRECT_SEND` intent payload.
Future<DirectSendPayload?> consumeDirectSendIntent() async {
  if (!Platform.isAndroid) return null;
  try {
    final map = await _channel.invokeMapMethod<String, dynamic>('consumeDirectSendIntent');
    if (map == null) return null;
    return DirectSendPayload(
      filePath: map['file_path'] as String?,
      text: map['text'] as String?,
      targetAlias: map['target_alias'] as String?,
      targetIp: map['target_ip'] as String?,
    );
  } catch (_) {
    return null;
  }
}

/// Acquires an Android WifiLock (reference-counted on the native side) for stable
/// high-throughput transfers. No-op on non-Android platforms.
Future<void> acquireWifiLock() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('acquireWifiLock');
  } catch (_) {}
}

/// Releases one reference to the Android WifiLock. No-op on non-Android platforms.
Future<void> releaseWifiLock() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('releaseWifiLock');
  } catch (_) {}
}

/// Returns available free storage bytes for [directoryPath] on Android, or `null`
/// if unavailable (including on non-Android platforms).
Future<int?> getFreeDiskSpaceBytes(String directoryPath) async {
  if (!Platform.isAndroid) return null;
  try {
    return await _channel.invokeMethod<int>('getFreeDiskSpace', {'path': directoryPath});
  } catch (_) {
    return null;
  }
}

/// Returns current battery percentage, charging state, and thermal status on Android.
Future<BatteryThermalStatus?> getBatteryAndThermalStatus() async {
  if (!Platform.isAndroid) return null;
  try {
    final map = await _channel.invokeMapMethod<String, dynamic>('getBatteryAndThermalStatus');
    if (map == null) return null;
    return BatteryThermalStatus(
      level: (map['level'] as int?) ?? 100,
      isCharging: (map['isCharging'] as bool?) ?? true,
      thermalStatus: (map['thermalStatus'] as int?) ?? 0,
    );
  } catch (_) {
    return null;
  }
}

/// Displays a high-priority heads-up notification with Accept / Decline buttons on Android.
Future<void> showIncomingRequestNotification({
  required String title,
  required String body,
  required String acceptLabel,
  required String declineLabel,
}) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('showIncomingRequestNotification', {
      'title': title,
      'body': body,
      'acceptLabel': acceptLabel,
      'declineLabel': declineLabel,
    });
  } catch (_) {}
}

/// Dismisses the heads-up incoming transfer notification on Android.
Future<void> cancelIncomingRequestNotification() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('cancelIncomingRequestNotification');
  } catch (_) {}
}

void Function(String action)? _incomingRequestHandler;
void Function(String action, String version)? _updateNotificationHandler;
void Function(String path, String type)? _floatingCaptureResultHandler;
void Function(String action, Map<String, dynamic> data)? _transferNotificationHandler;
void Function(double progress, String partial)? _tinyAsrProgressHandler;
void Function(Uint8List chunk)? _pcmChunkHandler;
bool _methodCallHandlerRegistered = false;

void _ensureMethodCallHandler() {
  if (_methodCallHandlerRegistered || !Platform.isAndroid) return;
  _methodCallHandlerRegistered = true;
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'onIncomingRequestAction') {
      final action = call.arguments as String?;
      if (action != null) {
        _incomingRequestHandler?.call(action);
      }
    } else if (call.method == 'onUpdateNotificationAction') {
      final args = call.arguments;
      if (args is Map) {
        final action = args['action'] as String?;
        final version = (args['version'] as String?) ?? '';
        if (action != null) {
          _updateNotificationHandler?.call(action, version);
        }
      }
    } else if (call.method == 'onTransferNotificationAction') {
      final args = call.arguments;
      if (args is Map) {
        final action = args['action'] as String?;
        if (action != null) {
          _transferNotificationHandler?.call(action, Map<String, dynamic>.from(args));
        }
      }
    } else if (call.method == 'onFloatingCaptureResult') {
      final args = call.arguments;
      if (args is Map) {
        final path = args['path'] as String?;
        final type = (args['type'] as String?) ?? 'image';
        if (path != null && path.isNotEmpty) {
          _floatingCaptureResultHandler?.call(path, type);
        }
      }
    } else if (call.method == 'onTinyAsrProgress') {
      final args = call.arguments;
      if (args is Map) {
        final progress = (args['progress'] as num?)?.toDouble() ?? 0.0;
        final partial = (args['partial'] as String?) ?? '';
        _tinyAsrProgressHandler?.call(progress, partial);
      }
    } else if (call.method == 'onPcmChunk') {
      final args = call.arguments;
      if (args is Uint8List) {
        _pcmChunkHandler?.call(args);
      }
    }
  });
}

/// Registers a callback invoked when the user taps Accept or Decline on the heads-up notification.
void setIncomingRequestActionHandler(void Function(String action) onAction) {
  if (!Platform.isAndroid) return;
  _incomingRequestHandler = onAction;
  _ensureMethodCallHandler();
}

/// Registers a callback invoked when the Android floating capture bubble finishes a screenshot or recording.
void setFloatingCaptureResultHandler(void Function(String path, String type) onResult) {
  if (!Platform.isAndroid) return;
  _floatingCaptureResultHandler = onResult;
  _ensureMethodCallHandler();
}

/// Returns `true` when Android `SYSTEM_ALERT_WINDOW` (Display over other apps) permission is granted.
Future<bool> canDrawOverlays() async {
  if (!Platform.isAndroid) return false;
  try {
    return await _channel.invokeMethod<bool>('canDrawOverlays') ?? false;
  } catch (_) {
    return false;
  }
}

/// Opens the Android system settings screen to grant `SYSTEM_ALERT_WINDOW` overlay permission.
Future<void> requestOverlayPermission() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('requestOverlayPermission');
  } catch (_) {}
}

/// Starts the native Android VeSec floating capture bubble foreground service.
Future<bool> startFloatingCaptureBubble() async {
  if (!Platform.isAndroid) return false;
  try {
    return await _channel.invokeMethod<bool>('startFloatingCaptureBubble') ?? false;
  } catch (_) {
    return false;
  }
}

/// Stops the native Android VeSec floating capture bubble foreground service.
Future<void> stopFloatingCaptureBubble() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('stopFloatingCaptureBubble');
  } catch (_) {}
}

/// Displays a dismissible VeSec update notification on the `vesec_updates` channel (Android 8+).
Future<void> showUpdateNotification({
  required String title,
  required String body,
  required String version,
  required String updateLabel,
  required String dismissLabel,
}) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('showUpdateNotification', {
      'title': title,
      'body': body,
      'version': version,
      'updateLabel': updateLabel,
      'dismissLabel': dismissLabel,
    });
  } catch (_) {}
}

/// Cancels the VeSec update notification if visible.
Future<void> cancelUpdateNotification() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('cancelUpdateNotification');
  } catch (_) {}
}

/// Registers a callback invoked when the user dismisses (`×`) the update notification.
void setUpdateNotificationActionHandler(void Function(String action, String version) onAction) {
  if (!Platform.isAndroid) return;
  _updateNotificationHandler = onAction;
  _ensureMethodCallHandler();
}

/// Displays or updates the silent Android transfer progress bar notification with a Cancel action.
Future<void> showTransferProgressNotification({
  required String sessionId,
  required String title,
  required String body,
  required int progress,
  String cancelLabel = 'إلغاء',
}) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('showTransferProgressNotification', {
      'sessionId': sessionId,
      'title': title,
      'body': body,
      'progress': progress.clamp(0, 100),
      'cancelLabel': cancelLabel,
    });
  } catch (_) {}
}

/// Replaces the transfer notification with a completion notification and an Open File/Folder button.
Future<void> showTransferCompleteNotification({
  required String title,
  required String body,
  String openLabel = 'فتح الملف',
  required String path,
  bool isFolder = false,
}) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('showTransferCompleteNotification', {
      'title': title,
      'body': body,
      'openLabel': openLabel,
      'path': path,
      'isFolder': isFolder,
    });
  } catch (_) {}
}

/// Cancels the transfer progress/completion notification if visible.
Future<void> cancelTransferNotification() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('cancelTransferNotification');
  } catch (_) {}
}

/// Registers a callback invoked when the user taps Cancel or Open File on the transfer notification.
void setTransferNotificationActionHandler(void Function(String action, Map<String, dynamic> data) onAction) {
  if (!Platform.isAndroid) return;
  _transferNotificationHandler = onAction;
  _ensureMethodCallHandler();
}

/// Returns `true` when native voice note recording is supported on the current platform (Android or Windows).
bool get isVoiceRecordingSupported => Platform.isAndroid || Platform.isWindows;

/// Windows only: excludes VeSec's own window from screen capture (`WDA_EXCLUDEFROMCAPTURE`) while
/// keeping it visible to the user. Returns `false` when unsupported (Windows < 10 2004) or on failure.
Future<bool> setWindowExcludedFromCapture(bool enabled) async {
  if (!Platform.isWindows) return false;
  try {
    return await _channel.invokeMethod<bool>('setWindowExcludedFromCapture', {'enabled': enabled}) ?? false;
  } catch (_) {
    return false;
  }
}

/// Starts recording a voice note (`.m4a` on Android, `.wav` on Windows) into the temp/cache dir.
/// Returns `true` if recording started, `false` if permission denied or unavailable.
/// May throw a [PlatformException] with a specific error code (`NO_MIC_DEVICE`, etc.).
Future<bool> startVoiceRecording() async {
  if (!isVoiceRecordingSupported) return false;
  return await _channel.invokeMethod<bool>('startVoiceRecording') ?? false;
}

/// Stops the active voice note recording and returns the recorded file path, or `null` on failure.
Future<String?> stopVoiceRecording() async {
  if (!isVoiceRecordingSupported) return null;
  return await _channel.invokeMethod<String>('stopVoiceRecording');
}

/// Cancels the active voice note recording and deletes any temporary recording file.
Future<void> cancelVoiceRecording() async {
  if (!isVoiceRecordingSupported) return;
  try {
    await _channel.invokeMethod<void>('cancelVoiceRecording');
  } catch (_) {}
}

/// Returns `true` when native inline audio playback is supported on the current platform (Android or Windows).
bool get isAudioPlaybackSupported => Platform.isAndroid || Platform.isWindows;

/// Starts playing the local audio file at [path]. Returns the track duration in milliseconds.
Future<int> playAudioFile(String path) async {
  if (!isAudioPlaybackSupported) return 0;
  return await _channel.invokeMethod<int>('playAudio', {'path': path}) ?? 0;
}

/// Pauses the active audio playback.
Future<void> pauseAudioFile() async {
  if (!isAudioPlaybackSupported) return;
  try {
    await _channel.invokeMethod<void>('pauseAudio');
  } catch (_) {}
}

/// Resumes the paused audio playback.
Future<void> resumeAudioFile() async {
  if (!isAudioPlaybackSupported) return;
  try {
    await _channel.invokeMethod<void>('resumeAudio');
  } catch (_) {}
}

/// Seeks the active audio playback to [positionMs].
Future<void> seekAudioFile(int positionMs) async {
  if (!isAudioPlaybackSupported) return;
  try {
    await _channel.invokeMethod<void>('seekAudio', {'positionMs': positionMs});
  } catch (_) {}
}

/// Stops and releases the active audio player.
Future<void> stopAudioFile() async {
  if (!isAudioPlaybackSupported) return;
  try {
    await _channel.invokeMethod<void>('stopAudio');
  } catch (_) {}
}

/// Returns the current audio playback state (`playing`, `completed`, `positionMs`, `durationMs`).
Future<({bool playing, bool completed, int positionMs, int durationMs})> getAudioPlaybackState() async {
  if (!isAudioPlaybackSupported) {
    return (playing: false, completed: false, positionMs: 0, durationMs: 0);
  }
  try {
    final map = await _channel.invokeMapMethod<String, dynamic>('getAudioState');
    if (map == null) {
      return (playing: false, completed: false, positionMs: 0, durationMs: 0);
    }
    return (
      playing: map['playing'] == true,
      completed: map['completed'] == true,
      positionMs: (map['positionMs'] as num?)?.toInt() ?? 0,
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
    );
  } catch (_) {
    return (playing: false, completed: false, positionMs: 0, durationMs: 0);
  }
}

/// Registers a callback invoked while the hidden Android TinyASR WebView bridge reports progress.
void setTinyAsrProgressHandler(void Function(double progress, String partial)? onProgress) {
  if (!Platform.isAndroid) return;
  _tinyAsrProgressHandler = onProgress;
  _ensureMethodCallHandler();
}

/// Runs offline TinyASR (WASM) transcription inside the hidden Android WebView bridge.
Future<String> tinyAsrTranscribe({
  required String audioPath,
  required String modelDir,
  String lang = 'ar',
}) async {
  if (!Platform.isAndroid) {
    throw UnsupportedError('TinyASR WebView bridge is available on Android only.');
  }
  _ensureMethodCallHandler();
  final result = await _channel.invokeMethod<String>(
    'tinyAsrTranscribe',
    {'audioPath': audioPath, 'modelDir': modelDir, 'lang': lang},
  );
  return result ?? '';
}

/// Cancels an active offline TinyASR transcription immediately.
Future<void> tinyAsrCancel() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('tinyAsrCancel');
  } catch (_) {}
}

/// Registers a callback invoked with raw 16 kHz mono 16-bit LE PCM mic chunks on Android.
void setPcmChunkHandler(void Function(Uint8List chunk)? onChunk) {
  if (!Platform.isAndroid) return;
  _pcmChunkHandler = onChunk;
  _ensureMethodCallHandler();
}

/// Starts live 16 kHz mono 16-bit PCM microphone streaming on Android (requires RECORD_AUDIO).
Future<bool> startPcmMicStream() async {
  if (!Platform.isAndroid) return false;
  _ensureMethodCallHandler();
  try {
    return await _channel.invokeMethod<bool>('startPcmMicStream') ?? false;
  } catch (_) {
    return false;
  }
}

/// Stops live PCM microphone streaming on Android.
Future<void> stopPcmMicStream() async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('stopPcmMicStream');
  } catch (_) {}
}
