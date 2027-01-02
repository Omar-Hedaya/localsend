import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';

final _logger = Logger('TinyAsrFfi');

// Native C structs (opaque).
final class _TinyAsrModels extends ffi.Opaque {}

final class _TinyAsrSession extends ffi.Opaque {}

// C heap helpers (stdlib malloc/free without requiring package:ffi).
typedef _MallocNative = ffi.Pointer<ffi.Void> Function(ffi.Size size);
typedef _MallocDart = ffi.Pointer<ffi.Void> Function(int size);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void> ptr);

// TinyASR C API signatures from include/tinyasr.h.
typedef _VersionNative = ffi.Uint32 Function();
typedef _VersionDart = int Function();

typedef _LoadFileNative =
    ffi.Pointer<_TinyAsrModels> Function(
      ffi.Pointer<ffi.Uint8> asrPath,
      ffi.Pointer<ffi.Uint8> vadPath,
      ffi.Pointer<ffi.Uint8> err,
      ffi.Size errLen,
    );
typedef _LoadFileDart =
    ffi.Pointer<_TinyAsrModels> Function(
      ffi.Pointer<ffi.Uint8> asrPath,
      ffi.Pointer<ffi.Uint8> vadPath,
      ffi.Pointer<ffi.Uint8> err,
      int errLen,
    );

typedef _FreeModelsNative = ffi.Void Function(ffi.Pointer<_TinyAsrModels> m);
typedef _FreeModelsDart = void Function(ffi.Pointer<_TinyAsrModels> m);

typedef _SetThreadsNative = ffi.Void Function(ffi.Pointer<_TinyAsrModels> m, ffi.Uint32 threads);
typedef _SetThreadsDart = void Function(ffi.Pointer<_TinyAsrModels> m, int threads);

typedef _SessionNewNative =
    ffi.Pointer<_TinyAsrSession> Function(
      ffi.Pointer<_TinyAsrModels> m,
      ffi.Pointer<ffi.Uint8> lang,
      ffi.Pointer<ffi.Void> clock,
      ffi.Uint32 beam,
      ffi.Int32 lowCpu,
      ffi.Pointer<ffi.Uint8> err,
      ffi.Size errLen,
    );
typedef _SessionNewDart =
    ffi.Pointer<_TinyAsrSession> Function(
      ffi.Pointer<_TinyAsrModels> m,
      ffi.Pointer<ffi.Uint8> lang,
      ffi.Pointer<ffi.Void> clock,
      int beam,
      int lowCpu,
      ffi.Pointer<ffi.Uint8> err,
      int errLen,
    );

typedef _SessionPushNative =
    ffi.Pointer<ffi.Uint8> Function(
      ffi.Pointer<_TinyAsrSession> s,
      ffi.Pointer<ffi.Float> pcm,
      ffi.Size n,
    );
typedef _SessionPushDart =
    ffi.Pointer<ffi.Uint8> Function(
      ffi.Pointer<_TinyAsrSession> s,
      ffi.Pointer<ffi.Float> pcm,
      int n,
    );

typedef _SessionFinishNative = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<_TinyAsrSession> s);
typedef _SessionFinishDart = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<_TinyAsrSession> s);

typedef _SessionFreeNative = ffi.Void Function(ffi.Pointer<_TinyAsrSession> s);
typedef _SessionFreeDart = void Function(ffi.Pointer<_TinyAsrSession> s);

/// Safe Dart FFI loader for the native `tinyasr` C API (`libtinyasr.so` / `tinyasr.dll`).
///
/// Degrades gracefully (`isAvailable == false`) if the native binary has not been built
/// locally yet, so app builds and runtime never crash.
class TinyAsrFfi {
  TinyAsrFfi._();
  static final TinyAsrFfi instance = TinyAsrFfi._();

  bool _attempted = false;
  bool _available = false;

  _MallocDart? _malloc;
  _FreeDart? _free;
  _VersionDart? _version;
  _LoadFileDart? _loadFile;
  _FreeModelsDart? _freeModels;
  _SetThreadsDart? _setThreads;
  _SessionNewDart? _sessionNew;
  _SessionPushDart? _sessionPush;
  _SessionFinishDart? _sessionFinish;
  _SessionFreeDart? _sessionFree;

  bool get isAvailable {
    _ensureLoaded();
    return _available;
  }

  int? get apiVersion {
    if (!isAvailable) return null;
    try {
      return _version?.call();
    } catch (_) {
      return null;
    }
  }

  void _ensureLoaded() {
    if (_attempted) return;
    _attempted = true;

    if (!Platform.isAndroid && !Platform.isWindows) {
      return;
    }

    try {
      final heapLib = Platform.isWindows ? ffi.DynamicLibrary.open('ucrtbase.dll') : ffi.DynamicLibrary.process();
      _malloc = heapLib.lookupFunction<_MallocNative, _MallocDart>('malloc');
      _free = heapLib.lookupFunction<_FreeNative, _FreeDart>('free');

      final lib = Platform.isAndroid ? ffi.DynamicLibrary.open('libtinyasr.so') : ffi.DynamicLibrary.open('tinyasr.dll');
      _version = lib.lookupFunction<_VersionNative, _VersionDart>('tinyasr_version');
      _loadFile = lib.lookupFunction<_LoadFileNative, _LoadFileDart>('tinyasr_load_file');
      _freeModels = lib.lookupFunction<_FreeModelsNative, _FreeModelsDart>('tinyasr_free');
      _setThreads = lib.lookupFunction<_SetThreadsNative, _SetThreadsDart>('tinyasr_set_threads');
      _sessionNew = lib.lookupFunction<_SessionNewNative, _SessionNewDart>('tinyasr_session_new');
      _sessionPush = lib.lookupFunction<_SessionPushNative, _SessionPushDart>('tinyasr_session_push');
      _sessionFinish = lib.lookupFunction<_SessionFinishNative, _SessionFinishDart>('tinyasr_session_finish');
      _sessionFree = lib.lookupFunction<_SessionFreeNative, _SessionFreeDart>('tinyasr_session_free');
      _available = true;
      _logger.info('Loaded native TinyASR library (ABI version=${_version?.call()})');
    } catch (e) {
      _logger.info('Native TinyASR library not available (graceful fallback): $e');
      _available = false;
    }
  }

  ffi.Pointer<ffi.Uint8> _allocUtf8(String value) {
    final bytes = utf8.encode(value);
    final ptr = _malloc!(bytes.length + 1).cast<ffi.Uint8>();
    if (ptr == ffi.nullptr) {
      throw StateError('Out of memory allocating UTF-8 string');
    }
    final list = ptr.asTypedList(bytes.length + 1);
    list.setRange(0, bytes.length, bytes);
    list[bytes.length] = 0;
    return ptr;
  }

  String _readCString(ffi.Pointer<ffi.Uint8> ptr) {
    if (ptr == ffi.nullptr) return '';
    var len = 0;
    while (ptr[len] != 0 && len < 1024 * 1024) {
      len++;
    }
    return utf8.decode(ptr.asTypedList(len), allowMalformed: true);
  }

  /// Opens a streaming TinyASR session backed by uncompressed `.tzf` + `silero_vad.onnx` files on disk.
  TinyAsrStreamingSession? openSession({
    required String asrModelPath,
    required String vadModelPath,
    required String langCode,
    int threads = 2,
    int beam = 0, // 0 = library default (4) for higher accuracy on second-pass finish
  }) {
    if (!isAvailable) return null;

    ffi.Pointer<ffi.Uint8> asrPtr = ffi.nullptr;
    ffi.Pointer<ffi.Uint8> vadPtr = ffi.nullptr;
    ffi.Pointer<ffi.Uint8> langPtr = ffi.nullptr;
    ffi.Pointer<ffi.Uint8> errPtr = ffi.nullptr;
    ffi.Pointer<_TinyAsrModels> modelsPtr = ffi.nullptr;

    try {
      asrPtr = _allocUtf8(asrModelPath);
      vadPtr = _allocUtf8(vadModelPath);
      errPtr = _malloc!(512).cast<ffi.Uint8>();
      errPtr[0] = 0;

      modelsPtr = _loadFile!(asrPtr, vadPtr, errPtr, 512);
      if (modelsPtr == ffi.nullptr) {
        final reason = _readCString(errPtr);
        _logger.warning('tinyasr_load_file failed: $reason');
        return null;
      }

      if (threads > 1) {
        _setThreads?.call(modelsPtr, threads);
      }

      langPtr = _allocUtf8(langCode);
      errPtr[0] = 0;
      final sessionPtr = _sessionNew!(modelsPtr, langPtr, ffi.nullptr, beam, 0, errPtr, 512);
      if (sessionPtr == ffi.nullptr) {
        final reason = _readCString(errPtr);
        _logger.warning('tinyasr_session_new failed: $reason');
        _freeModels!(modelsPtr);
        modelsPtr = ffi.nullptr;
        return null;
      }

      return TinyAsrStreamingSession._(
        ffiBridge: this,
        modelsPtr: modelsPtr,
        sessionPtr: sessionPtr,
      );
    } catch (e, st) {
      _logger.warning('Failed opening TinyASR FFI session', e, st);
      if (modelsPtr != ffi.nullptr) {
        try {
          _freeModels!(modelsPtr);
        } catch (_) {}
      }
      return null;
    } finally {
      if (asrPtr != ffi.nullptr) _free!(asrPtr.cast());
      if (vadPtr != ffi.nullptr) _free!(vadPtr.cast());
      if (langPtr != ffi.nullptr) _free!(langPtr.cast());
      if (errPtr != ffi.nullptr) _free!(errPtr.cast());
    }
  }
}

/// Manages a live streaming TinyASR recognition session and frees native buffers safely.
class TinyAsrStreamingSession {
  final TinyAsrFfi _ffi;
  ffi.Pointer<_TinyAsrModels> _modelsPtr;
  ffi.Pointer<_TinyAsrSession> _sessionPtr;
  bool _disposed = false;

  final List<String> _committedWords = <String>[];
  String _partialText = '';

  TinyAsrStreamingSession._({
    required TinyAsrFfi ffiBridge,
    required ffi.Pointer<_TinyAsrModels> modelsPtr,
    required ffi.Pointer<_TinyAsrSession> sessionPtr,
  }) : _ffi = ffiBridge,
       _modelsPtr = modelsPtr,
       _sessionPtr = sessionPtr;

  String get currentTranscript {
    final committed = _committedWords.join(' ').trim();
    final partial = _partialText.trim();
    if (committed.isEmpty) return partial;
    if (partial.isEmpty) return committed;
    return '$committed $partial';
  }

  /// Feeds 16 kHz mono 16-bit signed LE PCM audio and returns the updated live transcript.
  String pushPcm16(Uint8List pcmBytes) {
    if (_disposed || pcmBytes.length < 2) return currentTranscript;
    final sampleCount = pcmBytes.length ~/ 2;
    final floatPtr = _ffi._malloc!(sampleCount * 4).cast<ffi.Float>();
    if (floatPtr == ffi.nullptr) return currentTranscript;

    try {
      final data = ByteData.sublistView(pcmBytes);
      final floats = floatPtr.asTypedList(sampleCount);
      for (var i = 0; i < sampleCount; i++) {
        floats[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
      }
      final jsonPtr = _ffi._sessionPush!(_sessionPtr, floatPtr, sampleCount);
      _applyEventsJson(_ffi._readCString(jsonPtr));
    } catch (e) {
      _logger.warning('tinyasr_session_push failed', e);
    } finally {
      _ffi._free!(floatPtr.cast());
    }
    return currentTranscript;
  }

  /// Runs TinyASR's second-pass finish refinement for cleaner punctuation and accuracy.
  String finish() {
    if (_disposed) return currentTranscript;
    try {
      final jsonPtr = _ffi._sessionFinish!(_sessionPtr);
      _applyEventsJson(_ffi._readCString(jsonPtr));
    } catch (e) {
      _logger.warning('tinyasr_session_finish failed', e);
    }
    return currentTranscript;
  }

  void _applyEventsJson(String raw) {
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final item in decoded) {
        if (item is! Map) continue;
        final type = item['type']?.toString();
        if (type == 'commit') {
          final words = _extractWordList(item['words']);
          if (words.isNotEmpty) {
            _committedWords.addAll(words);
            _partialText = '';
          }
        } else if (type == 'replace') {
          final words = _extractWordList(item['words']);
          _committedWords
            ..clear()
            ..addAll(words);
          _partialText = '';
        } else if (type == 'partial') {
          final open = _extractWordList(item['open']);
          final tail = _extractWordList(item['tail']);
          _partialText = [...open, ...tail].join(' ').trim();
        }
      }
    } catch (_) {}
  }

  List<String> _extractWordList(dynamic rawList) {
    if (rawList is! List) return const [];
    final out = <String>[];
    for (final w in rawList) {
      if (w is Map) {
        final t = w['text']?.toString().trim() ?? '';
        if (t.isNotEmpty) out.add(t);
      } else if (w is String && w.trim().isNotEmpty) {
        out.add(w.trim());
      }
    }
    return out;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    try {
      if (_sessionPtr != ffi.nullptr) {
        _ffi._sessionFree?.call(_sessionPtr);
      }
    } catch (_) {}
    _sessionPtr = ffi.nullptr;
    try {
      if (_modelsPtr != ffi.nullptr) {
        _ffi._freeModels?.call(_modelsPtr);
      }
    } catch (_) {}
    _modelsPtr = ffi.nullptr;
  }
}
