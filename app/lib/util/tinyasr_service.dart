import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/util/native/android_mod_channel.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Supported offline TinyASR language modes.
enum TinyAsrOfflineLang {
  ar('ar', 'عربي'),
  en('en', 'إنجليزي'),
  auto('auto', 'تلقائي / لغات أخرى')
  ;

  final String code;
  final String label;

  const TinyAsrOfflineLang(this.code, this.label);
}

/// On-demand, offline multi-language Voice-to-Text service backed by TinyASR (WASM)
/// running inside a hidden Android WebView bridge (`TinyAsrBridge.kt`).
///
/// - No model weights are bundled in the base app binary (~866 KB WASM only).
/// - Arabic (`ar.tzf.gz`, ~29.8 MB), English/Multilingual (`en-ru-uk.tzf.gz`, ~31.9 MB),
///   Language ID (`tinylid.bin.gz`, ~3.7 MB), and shared Silero VAD (`silero_vad.onnx.gz`, ~1.8 MB)
///   are downloaded strictly on-demand into app support storage.
/// - Zero audio leaves the device in offline mode.
class TinyAsrService {
  TinyAsrService._();
  static final TinyAsrService instance = TinyAsrService._();

  static const String arModelUrl = 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/ar.tzf.gz';
  static const String enModelUrl = 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz';
  static const String lidModelUrl = 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/tinylid.bin.gz';
  static const String vadModelUrl = 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/silero_vad.onnx.gz';

  static const int arModelExpectedBytes = 31288180;
  static const int enModelExpectedBytes = 33400935;
  static const int lidModelExpectedBytes = 3877996;
  static const int vadModelExpectedBytes = 1936861;

  static const String arFileName = 'ar.tzf.gz';
  static const String enFileName = 'en-ru-uk.tzf.gz';
  static const String lidFileName = 'tinylid.bin.gz';
  static const String vadFileName = 'silero_vad.onnx.gz';

  static const String _prefCachePrefix = 'vesec_tinyasr_cache_';
  static const String _prefFirstUseSeen = 'vesec_tinyasr_first_use_seen';
  static const String _prefAiNoticeSeen = 'vesec_tinyasr_ai_notice_seen';

  static const String firstUseNote = 'التفريغ الصوتي يتم محلياً على جهازك وقد يخطئ في الكلمات الإنجليزية';
  static const String aiPrivacyNotice = 'التفريغ الذكي يرسل الصوت إلى Gemini API للحصول على دقة أعلى ودعم اللغات المختلطة';

  final ValueNotifier<int> modelSizeNotifier = ValueNotifier<int>(0);
  bool _downloadCancelled = false;
  bool _isDownloading = false;
  HttpClient? _activeClient;

  bool get isSupported => Platform.isAndroid;
  bool get isDownloading => _isDownloading;

  List<(String url, String name, int expected)> _requiredFilesFor(TinyAsrOfflineLang lang) {
    return switch (lang) {
      TinyAsrOfflineLang.ar => [
        (vadModelUrl, vadFileName, vadModelExpectedBytes),
        (arModelUrl, arFileName, arModelExpectedBytes),
      ],
      TinyAsrOfflineLang.en => [
        (vadModelUrl, vadFileName, vadModelExpectedBytes),
        (enModelUrl, enFileName, enModelExpectedBytes),
      ],
      TinyAsrOfflineLang.auto => [
        (vadModelUrl, vadFileName, vadModelExpectedBytes),
        (lidModelUrl, lidFileName, lidModelExpectedBytes),
        (enModelUrl, enFileName, enModelExpectedBytes),
        (arModelUrl, arFileName, arModelExpectedBytes),
      ],
    };
  }

  int expectedBytesFor(TinyAsrOfflineLang lang) {
    return _requiredFilesFor(lang).fold<int>(0, (sum, f) => sum + f.$3);
  }

  String expectedSizeLabelFor(TinyAsrOfflineLang lang) {
    return '${(expectedBytesFor(lang) / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<Directory> getModelDir() async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, 'tinyasr'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<bool> isModelReady({TinyAsrOfflineLang lang = TinyAsrOfflineLang.ar}) async {
    try {
      final dir = await getModelDir();
      for (final f in _requiredFilesFor(lang)) {
        final file = File(p.join(dir.path, f.$2));
        if (!await file.exists() || await file.length() < (f.$3 * 0.5).round()) {
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Ensures uncompressed `.tzf` + `silero_vad.onnx` exist on disk for native FFI `tinyasr_load_file`.
  Future<({String asrPath, String vadPath})?> ensureUncompressedModelPaths(TinyAsrOfflineLang lang) async {
    try {
      final dir = await getModelDir();
      final asrGzName = lang == TinyAsrOfflineLang.en ? enFileName : arFileName;
      final asrRawName = asrGzName.replaceFirst('.gz', '');
      final vadRawName = vadFileName.replaceFirst('.gz', '');

      final asrGz = File(p.join(dir.path, asrGzName));
      final vadGz = File(p.join(dir.path, vadFileName));
      if (!await asrGz.exists() || !await vadGz.exists()) return null;

      final asrRaw = File(p.join(dir.path, asrRawName));
      final vadRaw = File(p.join(dir.path, vadRawName));

      if (!await asrRaw.exists() || await asrRaw.length() == 0) {
        final tmp = File('${asrRaw.path}.part');
        await asrGz.openRead().transform(gzip.decoder).pipe(tmp.openWrite());
        await tmp.rename(asrRaw.path);
      }
      if (!await vadRaw.exists() || await vadRaw.length() == 0) {
        final tmp = File('${vadRaw.path}.part');
        await vadGz.openRead().transform(gzip.decoder).pipe(tmp.openWrite());
        await tmp.rename(vadRaw.path);
      }
      return (asrPath: asrRaw.path, vadPath: vadRaw.path);
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, int>> getDownloadedPackSizes() async {
    final sizes = <String, int>{};
    try {
      final dir = await getModelDir();
      for (final name in const [arFileName, enFileName, lidFileName, vadFileName]) {
        final f = File(p.join(dir.path, name));
        sizes[name] = await f.exists() ? await f.length() : 0;
      }
    } catch (_) {}
    final total = sizes.values.fold<int>(0, (a, b) => a + b);
    modelSizeNotifier.value = total;
    return sizes;
  }

  Future<int> getDownloadedModelBytes() async {
    final sizes = await getDownloadedPackSizes();
    return sizes.values.fold<int>(0, (a, b) => a + b);
  }

  Future<void> refreshModelSize() async {
    await getDownloadedModelBytes();
  }

  /// Deletes a specific language pack (keeping shared VAD if another pack remains) or all models.
  Future<void> deleteModel({TinyAsrOfflineLang? lang}) async {
    cancelDownload();
    try {
      final dir = await getModelDir();
      final toDelete = <String>[];
      if (lang == null) {
        toDelete.addAll(const [arFileName, enFileName, lidFileName, vadFileName]);
      } else if (lang == TinyAsrOfflineLang.ar) {
        toDelete.add(arFileName);
      } else if (lang == TinyAsrOfflineLang.en) {
        toDelete.add(enFileName);
      } else {
        toDelete.add(lidFileName);
      }
      for (final name in toDelete) {
        for (final candidate in [name, '$name.part']) {
          final f = File(p.join(dir.path, candidate));
          if (await f.exists()) {
            await f.delete();
          }
        }
      }
      // Clean up shared VAD if neither Arabic nor English packs remain.
      if (lang != null) {
        final hasAr = await File(p.join(dir.path, arFileName)).exists();
        final hasEn = await File(p.join(dir.path, enFileName)).exists();
        if (!hasAr && !hasEn) {
          for (final name in const [vadFileName, lidFileName]) {
            final f = File(p.join(dir.path, name));
            if (await f.exists()) await f.delete();
          }
        }
      }
    } catch (_) {}
    await refreshModelSize();
  }

  void cancelDownload() {
    _downloadCancelled = true;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
  }

  Future<bool> downloadModel({
    TinyAsrOfflineLang lang = TinyAsrOfflineLang.ar,
    required void Function(double progress, int receivedBytes, int totalBytes) onProgress,
  }) async {
    if (_isDownloading) return false;
    _isDownloading = true;
    _downloadCancelled = false;

    try {
      final dir = await getModelDir();
      final files = _requiredFilesFor(lang);
      final totalExpected = expectedBytesFor(lang);

      var completedBefore = 0;
      for (final entry in files) {
        if (_downloadCancelled) return false;
        final (url, name, expected) = entry;
        final target = File(p.join(dir.path, name));
        if (await target.exists() && await target.length() > (expected * 0.8).round()) {
          completedBefore += await target.length();
          onProgress((completedBefore / totalExpected).clamp(0.0, 1.0), completedBefore, totalExpected);
          continue;
        }

        final part = File(p.join(dir.path, '$name.part'));
        if (await part.exists()) {
          await part.delete();
        }

        final client = HttpClient();
        _activeClient = client;
        try {
          final req = await client.getUrl(Uri.parse(url));
          final res = await req.close();
          if (res.statusCode < 200 || res.statusCode >= 300) {
            throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
          }
          final sink = part.openWrite();
          var received = 0;
          try {
            await for (final chunk in res) {
              if (_downloadCancelled) {
                await sink.close();
                if (await part.exists()) await part.delete();
                return false;
              }
              sink.add(chunk);
              received += chunk.length;
              final overall = completedBefore + received;
              onProgress((overall / totalExpected).clamp(0.0, 1.0), overall, totalExpected);
            }
            await sink.flush();
            await sink.close();
          } catch (_) {
            await sink.close();
            if (await part.exists()) await part.delete();
            rethrow;
          }
          await part.rename(target.path);
          completedBefore += received;
        } finally {
          try {
            client.close(force: true);
          } catch (_) {}
          if (identical(_activeClient, client)) {
            _activeClient = null;
          }
        }
      }

      await refreshModelSize();
      return await isModelReady(lang: lang);
    } catch (_) {
      return false;
    } finally {
      _isDownloading = false;
      _activeClient = null;
    }
  }

  Future<bool> hasSeenFirstUseNote() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefFirstUseSeen) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> markFirstUseNoteSeen() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefFirstUseSeen, true);
    } catch (_) {}
  }

  Future<bool> hasSeenAiPrivacyNotice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefAiNoticeSeen) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> markAiPrivacyNoticeSeen() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAiNoticeSeen, true);
    } catch (_) {}
  }

  String _cacheKey(String id, {String mode = 'offline_ar'}) {
    final hash = id.codeUnits.fold<int>(0, (h, c) => ((h * 31) + c) & 0x7fffffff);
    return '$_prefCachePrefix${mode}_${id.length}_$hash';
  }

  Future<String?> getCachedTranscript(String cacheId, {String mode = 'offline_ar'}) async {
    if (cacheId.isEmpty) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_cacheKey(cacheId, mode: mode));
    } catch (_) {
      return null;
    }
  }

  Future<void> saveCachedTranscript(String cacheId, String text, {String mode = 'offline_ar'}) async {
    if (cacheId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey(cacheId, mode: mode), text);
    } catch (_) {}
  }

  /// Trims extra whitespace, normalizes punctuation spacing, and removes obvious duplicate word artifacts.
  static String cleanTranscriptText(String raw) {
    var cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) return '';
    cleaned = cleaned.replaceAllMapped(RegExp(r'([،.,!؟?])\1+'), (m) => m.group(1)!);
    final words = cleaned.split(' ');
    final out = <String>[];
    for (var i = 0; i < words.length; i++) {
      if (i > 0 && words[i] == words[i - 1]) continue;
      out.add(words[i]);
    }
    return out.join(' ').trim();
  }

  /// Heuristic to decide whether to show the quick «ترجمة للعربي» action.
  static bool isMostlyArabic(String text) {
    final letters = RegExp(r'[A-Za-z\u0600-\u06FF]').allMatches(text);
    if (letters.isEmpty) return true;
    final arabicCount = RegExp(r'[\u0600-\u06FF]').allMatches(text).length;
    return (arabicCount / letters.length) >= 0.45;
  }

  /// Runs offline TinyASR transcription via the hidden Android WebView bridge.
  Future<String> transcribeFile({
    required String audioPath,
    TinyAsrOfflineLang lang = TinyAsrOfflineLang.ar,
    required void Function(double progress, String partial) onProgress,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('التفريغ الصوتي المحلي متاح حاليًا على Android فقط.');
    }
    final dir = await getModelDir();
    setTinyAsrProgressHandler((progress, partial) {
      onProgress(progress, cleanTranscriptText(partial));
    });
    final raw = await tinyAsrTranscribe(audioPath: audioPath, modelDir: dir.path, lang: lang.code);
    return cleanTranscriptText(raw);
  }

  Future<void> cancelTranscription() async {
    if (!isSupported) return;
    await tinyAsrCancel();
  }
}
