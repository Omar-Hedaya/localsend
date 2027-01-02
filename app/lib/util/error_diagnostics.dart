import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localsend_app/util/native/windows_screen_recorder.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Feature/context tags for offline and AI-assisted error diagnostics.
enum DiagnosticFeature {
  screenRecording('screen_recording'),
  audio('audio'),
  fileTransfer('file_transfer'),
  storage('storage'),
  ffmpeg('ffmpeg'),
  general('general')
  ;

  final String id;

  const DiagnosticFeature(this.id);
}

/// Strict whitelist of safe, reversible auto-fix actions.
/// Actions are NEVER executed automatically — explicit user confirmation is required.
enum SafeFixAction {
  openAppSettings('open_app_settings', 'فتح إعدادات التطبيق', 'Open App Settings'),
  retryWithoutAudio('retry_without_audio', 'إعادة المحاولة بدون صوت', 'Retry Without Audio'),
  switchToSoftwareEncoder('switch_to_software_encoder', 'التبديل إلى مشفّر المعالج (libx264)', 'Switch to Software Encoder'),
  fallbackTo30Fps('fallback_to_30fps', 'خفض معدل الإطارات إلى 30 FPS', 'Fallback to 30 FPS'),
  clearCorruptedTempFiles('clear_corrupted_temp_files', 'حذف الملفات المؤقتة التالفة', 'Clear Corrupted Temp Files'),
  showFfmpegSetupHelp('show_ffmpeg_setup_help', 'عرض تعليمات تثبيت FFmpeg', 'Show FFmpeg Setup Help'),
  retryLastOperation('retry_last_operation', 'إعادة المحاولة', 'Retry Last Operation')
  ;

  final String id;
  final String labelAr;
  final String labelEn;

  const SafeFixAction(this.id, this.labelAr, this.labelEn);

  static SafeFixAction? fromId(String? id) {
    if (id == null || id.trim().isEmpty) return null;
    final norm = id.trim();
    for (final action in SafeFixAction.values) {
      if (action.id == norm) return action;
    }
    return null;
  }
}

/// Result returned after executing a [SafeFixAction].
class SafeFixResult {
  final bool success;
  final String messageAr;
  final String messageEn;

  const SafeFixResult({
    required this.success,
    required this.messageAr,
    required this.messageEn,
  });
}

/// Privacy-redacted snapshot of a runtime error and basic environment state.
class ErrorDiagnosticSnapshot {
  final String platform;
  final String osVersion;
  final String appVersion;
  final DiagnosticFeature feature;
  final String errorType;
  final String errorMessage;
  final List<String> recentLogLines;
  final Map<String, String> runtimeState;
  final DateTime capturedAt;

  const ErrorDiagnosticSnapshot({
    required this.platform,
    required this.osVersion,
    required this.appVersion,
    required this.feature,
    required this.errorType,
    required this.errorMessage,
    required this.recentLogLines,
    required this.runtimeState,
    required this.capturedAt,
  });

  /// Strips Windows usernames, private/local IPv4 addresses, and API keys/tokens.
  static String redactSensitiveData(String input) {
    var out = input;
    // Windows user profile paths (both backslash and forward-slash forms).
    out = out.replaceAllMapped(
      RegExp(
        r'([A-Za-z]:\\Users\\)([^\\/\s"'
        "'"
        ']+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<USER>',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'([A-Za-z]:/Users/)([^\\/\s"'
        "'"
        ']+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<USER>',
    );
    // Private / local IPv4 addresses.
    out = out.replaceAll(
      RegExp(r'\b(?:192\.168\.\d{1,3}\.\d{1,3}|10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b'),
      '<LOCAL_IP>',
    );
    // Common API key / bearer token patterns.
    out = out.replaceAll(RegExp(r'\bAIza[0-9A-Za-z_\-]{20,}\b'), '<REDACTED_KEY>');
    out = out.replaceAll(RegExp(r'\bsk-[0-9A-Za-z_\-]{16,}\b'), '<REDACTED_KEY>');
    out = out.replaceAll(RegExp(r'\bgsk_[0-9A-Za-z_\-]{16,}\b'), '<REDACTED_KEY>');
    out = out.replaceAll(RegExp(r'\bgh[pousr]_[0-9A-Za-z]{16,}\b'), '<REDACTED_TOKEN>');
    out = out.replaceAllMapped(
      RegExp(r'(Bearer\s+)[A-Za-z0-9._\-]{12,}', caseSensitive: false),
      (m) => '${m.group(1)}<REDACTED_TOKEN>',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'((?:api[_-]?key|key|token|secret)\s*[=:]\s*)[^\s&"'
        "'"
        ',}]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<REDACTED>',
    );
    return out;
  }

  /// Keeps only the last [maxLines] non-empty log lines and redacts each line.
  static List<String> sanitizeLogTail(String? rawLogs, {int maxLines = 20}) {
    if (rawLogs == null || rawLogs.trim().isEmpty) return const [];
    final lines = rawLogs.split(RegExp(r'\r?\n')).map((l) => l.trimRight()).where((l) => l.trim().isNotEmpty).toList();
    final tail = lines.length > maxLines ? lines.sublist(lines.length - maxLines) : lines;
    return tail.map(redactSensitiveData).toList(growable: false);
  }

  /// Captures a redacted diagnostic snapshot without throwing even if optional probes fail.
  static Future<ErrorDiagnosticSnapshot> capture({
    required DiagnosticFeature feature,
    required Object error,
    String? rawLogs,
    StackTrace? stackTrace,
    Map<String, String> extraState = const {},
  }) async {
    final platform = Platform.isAndroid
        ? 'android'
        : Platform.isWindows
        ? 'windows'
        : Platform.operatingSystem;
    final osVersion = redactSensitiveData(Platform.operatingSystemVersion);

    var appVersion = 'unknown';
    try {
      final info = await PackageInfo.fromPlatform();
      appVersion = '${info.version}+${info.buildNumber}';
    } catch (_) {}

    final state = <String, String>{};
    if (Platform.isWindows) {
      try {
        final hasFfmpeg = await WindowsScreenRecorder.instance.isFfmpegAvailable();
        state['ffmpeg_detected'] = hasFfmpeg ? 'yes' : 'no';
      } catch (_) {}
    }
    if (Platform.isAndroid && (feature == DiagnosticFeature.audio || feature == DiagnosticFeature.screenRecording)) {
      try {
        final status = await Permission.microphone.status;
        state['record_audio_permission'] = status.name;
      } catch (_) {}
    }
    if (Platform.isAndroid && (feature == DiagnosticFeature.storage || feature == DiagnosticFeature.fileTransfer)) {
      try {
        final status = await Permission.storage.status;
        state['storage_permission'] = status.name;
      } catch (_) {}
    }
    extraState.forEach((k, v) {
      state[k] = redactSensitiveData(v);
    });

    final combinedLogs = [
      if (rawLogs != null && rawLogs.trim().isNotEmpty) rawLogs,
      if (stackTrace != null) stackTrace.toString(),
    ].join('\n');

    return ErrorDiagnosticSnapshot(
      platform: platform,
      osVersion: osVersion,
      appVersion: appVersion,
      feature: feature,
      errorType: error.runtimeType.toString(),
      errorMessage: redactSensitiveData(error.toString()),
      recentLogLines: sanitizeLogTail(combinedLogs, maxLines: 20),
      runtimeState: state,
      capturedAt: DateTime.now().toUtc(),
    );
  }

  /// Renders a compact, privacy-redacted plain-text report suitable for clipboard sharing or AI diagnosis.
  String toRedactedReport() {
    final buf = StringBuffer()
      ..writeln('=== VeSec Diagnostic Report ===')
      ..writeln('Timestamp: ${capturedAt.toIso8601String()}')
      ..writeln('Platform: $platform ($osVersion)')
      ..writeln('App Version: $appVersion')
      ..writeln('Feature: ${feature.id}')
      ..writeln('Error Type: $errorType')
      ..writeln('Message: $errorMessage');
    if (runtimeState.isNotEmpty) {
      buf.writeln('Runtime State:');
      runtimeState.forEach((k, v) {
        buf.writeln('  - $k: $v');
      });
    }
    if (recentLogLines.isNotEmpty) {
      buf.writeln('Recent Logs (${recentLogLines.length} lines):');
      for (final line in recentLogLines) {
        buf.writeln('  $line');
      }
    }
    return buf.toString().trim();
  }
}

/// Structured offline rule match returned by [OfflineErrorMatcher].
class OfflineErrorMatch {
  final String ruleId;
  final String titleAr;
  final String explanationAr;
  final String titleEn;
  final String explanationEn;
  final SafeFixAction? suggestedFix;

  const OfflineErrorMatch({
    required this.ruleId,
    required this.titleAr,
    required this.explanationAr,
    required this.titleEn,
    required this.explanationEn,
    this.suggestedFix,
  });
}

/// Structured on-demand AI diagnosis result with strict [SafeFixAction] whitelist validation.
class AiDiagnosticResult {
  final String reason;
  final List<String> steps;
  final SafeFixAction? suggestedFix;

  const AiDiagnosticResult({
    required this.reason,
    this.steps = const [],
    this.suggestedFix,
  });

  /// Formats the AI diagnosis section for clipboard / GitHub Issue reports.
  String toReportSection() {
    final buf = StringBuffer()
      ..writeln()
      ..writeln('--- AI-Assisted Diagnosis ---')
      ..writeln('Reason: ${ErrorDiagnosticSnapshot.redactSensitiveData(reason)}');
    if (steps.isNotEmpty) {
      buf.writeln('Steps:');
      for (var i = 0; i < steps.length; i++) {
        buf.writeln('  ${i + 1}. ${ErrorDiagnosticSnapshot.redactSensitiveData(steps[i])}');
      }
    }
    if (suggestedFix != null) {
      buf.writeln('Suggested Safe Fix: ${suggestedFix!.id}');
    }
    return buf.toString().trimRight();
  }
}

/// 100% offline rule-based error filter covering common Android & Windows failures.
/// Returns `null` when an error is unknown so the UI can offer on-demand AI diagnosis.
class OfflineErrorMatcher {
  OfflineErrorMatcher._();

  static OfflineErrorMatch? match(ErrorDiagnosticSnapshot snapshot) {
    final haystack = [
      snapshot.errorType,
      snapshot.errorMessage,
      ...snapshot.recentLogLines,
    ].join('\n').toLowerCase();

    if (snapshot.runtimeState['ffmpeg_detected'] == 'no' ||
        RegExp(r'ffmpeg(\.exe)?\s*(not found|is not recognized|غير موجود|missing|cannot find)', caseSensitive: false).hasMatch(haystack)) {
      return const OfflineErrorMatch(
        ruleId: 'ffmpeg_missing',
        titleAr: 'أداة FFmpeg غير موجودة',
        explanationAr: 'لم يتم العثور على ffmpeg.exe داخل مجلد bin بجانب التطبيق أو في متغير PATH على Windows. يمكنك تثبيتها ثم إعادة المحاولة.',
        titleEn: 'FFmpeg Not Found',
        explanationEn: 'ffmpeg.exe was not found in the app bin/ folder or system PATH on Windows.',
        suggestedFix: SafeFixAction.showFfmpegSetupHelp,
      );
    }

    if (RegExp(
          r'(record_audio|mic_permission_denied|microphone permission|audio permission|صلاحية الميكروفون)',
          caseSensitive: false,
        ).hasMatch(haystack) ||
        snapshot.runtimeState['record_audio_permission'] == 'denied' ||
        snapshot.runtimeState['record_audio_permission'] == 'permanentlyDenied') {
      return const OfflineErrorMatch(
        ruleId: 'permission_denied_audio',
        titleAr: 'صلاحية الميكروفون مرفوضة',
        explanationAr:
            'يحتاج التطبيق إلى صلاحية الميكروفون (RECORD_AUDIO) لتسجيل الصوت أو الإملاء الصوتي. يمكنك منح الصلاحية من الإعدادات أو المتابعة بدون صوت.',
        titleEn: 'Microphone Permission Denied',
        explanationEn: 'RECORD_AUDIO permission is required to record audio or use voice input.',
        suggestedFix: SafeFixAction.openAppSettings,
      );
    }

    if (RegExp(r'(enospc|no space left|insufficient storage|disk full|not enough space|مساحة غير كافية)', caseSensitive: false).hasMatch(haystack)) {
      return const OfflineErrorMatch(
        ruleId: 'insufficient_storage',
        titleAr: 'المساحة التخزينية غير كافية',
        explanationAr: 'لا توجد مساحة فارغة كافية لإكمال الحفظ أو التسجيل. جرّب حذف الملفات المؤقتة التالفة أو تحرير مساحة على الجهاز.',
        titleEn: 'Insufficient Storage Space',
        explanationEn: 'There is not enough free disk space to complete this operation.',
        suggestedFix: SafeFixAction.clearCorruptedTempFiles,
      );
    }

    if (RegExp(
      r'(eacces|permission denied|access is denied|read-only file system|securityexception|صلاحية التخزين)',
      caseSensitive: false,
    ).hasMatch(haystack)) {
      return const OfflineErrorMatch(
        ruleId: 'permission_denied_storage',
        titleAr: 'تعذر الكتابة إلى المجلد المحدد',
        explanationAr:
            'لا يملك التطبيق صلاحية الكتابة في هذا المجلد أو أن المجلد للقراءة فقط. افتح إعدادات التطبيق لمنح الصلاحية أو اختر مجلداً آخر.',
        titleEn: 'Storage Permission Denied',
        explanationEn: 'The app does not have write permission to the selected folder or it is read-only.',
        suggestedFix: SafeFixAction.openAppSettings,
      );
    }

    if (RegExp(
      r'(h264_nvenc|h264_qsv|h264_amf|cannot load nvcuda|no nvenc capable|failed to initialize qsv|amf failed|hardware encoder|تشفير بالعتاد)',
      caseSensitive: false,
    ).hasMatch(haystack)) {
      return const OfflineErrorMatch(
        ruleId: 'encoder_failure',
        titleAr: 'فشل مشفّر الفيديو بالعتاد (Hardware Encoder)',
        explanationAr:
            'تعذر تشغيل مشفّر الفيديو المعتمد على كارت الشاشة (NVENC / QSV / AMF). يمكنك التبديل إلى مشفّر المعالج (libx264) الأكثر توافقاً.',
        titleEn: 'Hardware Encoder Failed',
        explanationEn: 'The hardware H.264 encoder failed. Switch to the software libx264 encoder for reliable recording.',
        suggestedFix: SafeFixAction.switchToSoftwareEncoder,
      );
    }

    if (RegExp(
      r'(53317|53318|econnrefused|socketexception|connection refused|network is unreachable|timed out|ap isolation|address already in use)',
      caseSensitive: false,
    ).hasMatch(haystack)) {
      return const OfflineErrorMatch(
        ruleId: 'port_or_network_error',
        titleAr: 'خطأ في الاتصال بالشبكة المحلية (LAN)',
        explanationAr:
            'تعذر الاتصال بالجهاز الآخر عبر المنفذ 53317/53318. تأكد من اتصال الجهازين بنفس الشبكة والسماح للتطبيق في الجدار الناري (Firewall).',
        titleEn: 'LAN Connection / Port Error',
        explanationEn: 'Could not reach the peer over port 53317/53318. Verify both devices share the same network and check firewall rules.',
        suggestedFix: SafeFixAction.retryLastOperation,
      );
    }

    return null;
  }
}

/// Dispatcher for whitelisted [SafeFixAction] items.
/// Every action is safe, reversible, and wrapped in `try/catch`.
class SafeFixDispatcher {
  SafeFixDispatcher._();

  static const String _prefForceSoftwareEncoder = 'vesec_win_rec_force_software_encoder';

  static Future<bool> isSoftwareEncoderForced() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefForceSoftwareEncoder) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<SafeFixResult> execute(
    SafeFixAction action, {
    BuildContext? context,
    Future<void> Function()? onRetryOperation,
    Future<void> Function()? onRetryWithoutAudio,
  }) async {
    try {
      switch (action) {
        case SafeFixAction.openAppSettings:
          final opened = await openAppSettings();
          return SafeFixResult(
            success: opened,
            messageAr: opened ? 'تم فتح إعدادات التطبيق.' : 'تعذر فتح إعدادات التطبيق تلقائياً.',
            messageEn: opened ? 'Opened app settings.' : 'Could not open app settings.',
          );

        case SafeFixAction.retryWithoutAudio:
          if (Platform.isWindows) {
            final current = await WindowsScreenRecorder.instance.loadSettings();
            await WindowsScreenRecorder.instance.saveSettings(
              current.copyWith(audioMode: WindowsRecAudioMode.none),
            );
          }
          if (onRetryWithoutAudio != null) {
            await onRetryWithoutAudio();
          }
          return const SafeFixResult(
            success: true,
            messageAr: 'تم إيقاف تسجيل الصوت وتجهيز إعادة المحاولة بدون صوت.',
            messageEn: 'Audio disabled and prepared to retry without audio.',
          );

        case SafeFixAction.switchToSoftwareEncoder:
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(_prefForceSoftwareEncoder, true);
          return const SafeFixResult(
            success: true,
            messageAr: 'تم التبديل إلى مشفّر المعالج (libx264) للتسجيل القادم.',
            messageEn: 'Switched to software encoder (libx264) for the next recording.',
          );

        case SafeFixAction.fallbackTo30Fps:
          if (Platform.isWindows) {
            final current = await WindowsScreenRecorder.instance.loadSettings();
            await WindowsScreenRecorder.instance.saveSettings(current.copyWith(fps: 30));
          }
          return const SafeFixResult(
            success: true,
            messageAr: 'تم خفض معدل الإطارات إلى 30 FPS لتحسين الاستقرار.',
            messageEn: 'Frame rate lowered to 30 FPS for better stability.',
          );

        case SafeFixAction.clearCorruptedTempFiles:
          final deletedCount = await _deleteCorruptedTempFiles();
          return SafeFixResult(
            success: true,
            messageAr: deletedCount > 0 ? 'تم حذف $deletedCount ملف مؤقت تالف.' : 'لم يتم العثور على ملفات مؤقتة تالفة.',
            messageEn: deletedCount > 0 ? 'Deleted $deletedCount corrupted temp file(s).' : 'No corrupted temp files found.',
          );

        case SafeFixAction.showFfmpegSetupHelp:
          if (context != null && context.mounted) {
            await showDialog<void>(
              context: context,
              builder: (dialogCtx) => Directionality(
                textDirection: TextDirection.rtl,
                child: AlertDialog(
                  title: const Text('تثبيت FFmpeg على Windows'),
                  content: const Text(
                    '1) ثبّت FFmpeg عبر PowerShell:\nwinget install Gyan.FFmpeg\n\n'
                    '2) أو ضع ملف ffmpeg.exe مباشرة داخل مجلد bin\\ بجانب VeSec.exe ثم أعد المحاولة.',
                  ),
                  actions: [
                    FilledButton(
                      onPressed: () => Navigator.of(dialogCtx).pop(),
                      child: const Text('حسناً'),
                    ),
                  ],
                ),
              ),
            );
          }
          return const SafeFixResult(
            success: true,
            messageAr: 'تم عرض تعليمات تثبيت FFmpeg.',
            messageEn: 'Displayed FFmpeg setup instructions.',
          );

        case SafeFixAction.retryLastOperation:
          if (onRetryOperation != null) {
            await onRetryOperation();
          }
          return const SafeFixResult(
            success: true,
            messageAr: 'تمت إعادة المحاولة.',
            messageEn: 'Retried the operation.',
          );
      }
    } catch (e) {
      return SafeFixResult(
        success: false,
        messageAr: 'تعذر تطبيق الحل المقترح: $e',
        messageEn: 'Failed to apply suggested fix: $e',
      );
    }
  }

  static Future<int> _deleteCorruptedTempFiles() async {
    var deleted = 0;
    try {
      final tempDir = await getTemporaryDirectory();
      if (!await tempDir.exists()) return 0;
      await for (final entity in tempDir.list(recursive: false, followLinks: false)) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        final isPartOrTinyRecord =
            lower.endsWith('.part') ||
            lower.endsWith('.tmp') ||
            (lower.contains('vesec_record_') && lower.endsWith('.mp4') && await entity.length() < 1024);
        if (isPartOrTinyRecord) {
          try {
            await entity.delete();
            deleted++;
          } catch (_) {}
        }
      }
    } catch (_) {}
    return deleted;
  }
}
