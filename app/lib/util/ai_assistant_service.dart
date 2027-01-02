import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/error_diagnostics.dart';
import 'package:localsend_app/util/mod_strings.dart';

/// Structured proposal returned by the AI assistant when it wants to perform a VeSec action.
/// Always presented to the user in a Confirm / Cancel card before executing.
class AiToolProposal {
  final String name; // change_setting | send_message | translate_message | explain_feature
  final Map<String, dynamic> args;
  final String summary;

  const AiToolProposal({required this.name, required this.args, required this.summary});
}

class AiReply {
  final String text;
  final AiToolProposal? toolProposal;

  const AiReply({required this.text, this.toolProposal});
}

/// Cancellation handle attached to an in-flight AI request or SSE stream.
class AiRequestHandle {
  HttpClient? _client;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void attach(HttpClient client) {
    _client = client;
    if (_cancelled) {
      client.close(force: true);
    }
  }

  void cancel() {
    _cancelled = true;
    _client?.close(force: true);
  }
}

/// Supported multi-provider BYOK & local AI backends.
enum AiProviderKind {
  gemini('gemini', 'Gemini API', 'gemini-2.5-flash', ''),
  openrouter('openrouter', 'OpenRouter', 'google/gemini-2.5-flash', 'https://openrouter.ai/api/v1'),
  groq('groq', 'Groq', 'llama-3.3-70b-versatile', 'https://api.groq.com/openai/v1'),
  custom('custom', 'Custom OpenAI-Compatible', 'gpt-4o-mini', 'https://api.openai.com/v1'),
  local('local', 'Local (Ollama / LM Studio)', 'llama3.2', 'http://localhost:11434/v1')
  ;

  final String id;
  final String label;
  final String defaultModel;
  final String defaultBaseUrl;

  const AiProviderKind(this.id, this.label, this.defaultModel, this.defaultBaseUrl);

  static AiProviderKind fromId(String id) {
    return AiProviderKind.values.firstWhere((p) => p.id == id, orElse: () => AiProviderKind.gemini);
  }
}

/// Lightweight structured App Capability Map bundled at compile time so the AI assistant
/// accurately knows what VeSec can do without trying to read Dart source files on-device.
const String vesecCapabilitySchema = '''
VeSec (Velocity + Security) is a cross-platform local LAN file sharing & offline chat app (Android + Windows, port 53317, LocalSend v2 compatible).
Screens/Tabs: Receive (identity card, avatar, QR/link web share, update check), Send (nearby peers, favorites, quick-send tools dropdown, drag & drop), Chat (offline outbox queue, WhatsApp-style attachments, voice notes, translation, avatars, themes, peer info sheet), Settings (collapsed-by-default accordion cards: General, Receive, Send, Network, VeSec Extras, AI Assistant, Other).
Editable settings keys for change_setting(key, value):
- theme: "system" | "light" | "dark"
- enableAnimations: bool
- quickSave: bool
- sortFilesByType: bool
- stripExifMetadata: bool
- convertModernImagesToJpg: bool
- autoZipFolders: bool
- forceIpv4: bool
- enableHaptics: bool
Available safe tools (when the user asks to perform an action, output ONLY one JSON block fenced with ```tool ... ```):
- {"tool":"change_setting","args":{"key":"theme","value":"dark"},"summary":"Switch theme to dark mode"}
- {"tool":"send_message","args":{"peer":"<alias>","text":"<message>"},"summary":"Send LAN chat message"}
- {"tool":"translate_message","args":{"text":"<text>","targetLang":"ar"},"summary":"Translate text"}
- {"tool":"explain_feature","args":{"featureName":"<name>"},"summary":"Explain VeSec feature"}
Always respond concisely in the user's language (Arabic or English). Never invent unsupported actions.
''';

/// Unified BYOK + Local HTTP AI adapter using `dart:io` HttpClient (zero extra native dependencies).
class AiAssistantService {
  AiAssistantService._();

  static final _toolBlockRegex = RegExp(r'```tool\s*([\s\S]*?)\s*```', multiLine: true);

  static String resolveModel(PersistenceService p, AiProviderKind kind) {
    final stored = p.getAiModel(kind.id);
    return stored.isNotEmpty ? stored : kind.defaultModel;
  }

  static String resolveBaseUrl(PersistenceService p, AiProviderKind kind) {
    final stored = p.getAiBaseUrl(kind.id);
    return stored.isNotEmpty ? stored : kind.defaultBaseUrl;
  }

  /// Queries the active provider's live models list (`v1beta/models` for Gemini, `/models` for OpenAI-compatible).
  static Future<List<String>> fetchModels(PersistenceService persistence) async {
    final kind = AiProviderKind.fromId(persistence.getAiProvider());
    final apiKey = persistence.getAiApiKey(kind.id);
    final baseUrl = resolveBaseUrl(persistence, kind);

    if (kind != AiProviderKind.local && apiKey.isEmpty) {
      throw StateError(ModStrings.aiErrMissingKey);
    }

    final Uri uri;
    final headers = <String, String>{};
    if (kind == AiProviderKind.gemini) {
      uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models?key=$apiKey');
    } else {
      final normalized = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
      final endpoint = normalized.endsWith('/models') ? normalized : '$normalized/models';
      uri = Uri.parse(endpoint);
      if (apiKey.isNotEmpty) {
        headers[HttpHeaders.authorizationHeader] = 'Bearer $apiKey';
      }
    }

    final json = await _getJson(uri, headers);
    final ids = <String>[];
    if (kind == AiProviderKind.gemini) {
      final models = json['models'];
      if (models is List) {
        for (final item in models) {
          if (item is Map<String, dynamic>) {
            final methods = item['supportedGenerationMethods'];
            if (methods is List && !methods.contains('generateContent')) {
              continue;
            }
            final name = item['name']?.toString() ?? '';
            if (name.isNotEmpty) {
              ids.add(name.startsWith('models/') ? name.substring(7) : name);
            }
          }
        }
      }
    } else {
      final data = json['data'];
      if (data is List) {
        for (final item in data) {
          if (item is Map<String, dynamic>) {
            final id = item['id']?.toString() ?? '';
            if (id.isNotEmpty) ids.add(id);
          }
        }
      } else if (json['models'] is List) {
        for (final item in json['models'] as List) {
          if (item is Map<String, dynamic>) {
            final name = item['name']?.toString() ?? '';
            if (name.isNotEmpty) ids.add(name);
          }
        }
      }
    }

    ids.sort();
    return ids.toSet().toList();
  }

  static Future<String> translateText(
    PersistenceService persistence, {
    required String text,
    required String targetLang,
  }) async {
    final prompt =
        'Translate the following text into language code "$targetLang". Output ONLY the translated text with no quotes or explanation:\n\n$text';
    final reply = await sendPrompt(persistence, userPrompt: prompt, includeSchema: false);
    return reply.text.trim();
  }

  static AiReply _parseReply(String rawText) {
    final match = _toolBlockRegex.firstMatch(rawText);
    AiToolProposal? proposal;
    var cleanText = rawText;
    if (match != null) {
      final jsonStr = match.group(1)?.trim() ?? '';
      try {
        final decoded = jsonDecode(jsonStr);
        if (decoded is Map<String, dynamic> && decoded['tool'] is String) {
          final args = decoded['args'] is Map<String, dynamic> ? decoded['args'] as Map<String, dynamic> : <String, dynamic>{};
          proposal = AiToolProposal(
            name: decoded['tool'] as String,
            args: args,
            summary: (decoded['summary'] as String?) ?? (decoded['tool'] as String),
          );
          cleanText = rawText.replaceFirst(match.group(0)!, '').trim();
        }
      } catch (_) {}
    }
    return AiReply(text: cleanText, toolProposal: proposal);
  }

  static int _estimateTokens(String systemText, String userPrompt, String replyText) {
    final totalChars = systemText.length + userPrompt.length + replyText.length;
    return (totalChars / 4).ceil().clamp(1, 500000);
  }

  static Future<void> _recordUsage(
    PersistenceService persistence,
    AiProviderKind kind,
    int? reportedTokens,
    String sys,
    String usr,
    String out,
  ) async {
    if (kind == AiProviderKind.local) return;
    final tokens = (reportedTokens != null && reportedTokens > 0) ? reportedTokens : _estimateTokens(sys, usr, out);
    await persistence.recordAiTokenUsage(tokens);
  }

  static Future<AiReply> sendPrompt(
    PersistenceService persistence, {
    required String userPrompt,
    bool includeSchema = true,
  }) async {
    final kind = AiProviderKind.fromId(persistence.getAiProvider());
    final apiKey = persistence.getAiApiKey(kind.id);
    final model = resolveModel(persistence, kind);
    final baseUrl = resolveBaseUrl(persistence, kind);

    if (kind != AiProviderKind.local && apiKey.isEmpty) {
      throw StateError(ModStrings.aiErrMissingKey);
    }

    final systemText = includeSchema ? vesecCapabilitySchema : 'You are a concise, accurate translator and assistant.';
    final res = kind == AiProviderKind.gemini
        ? await _callGemini(apiKey: apiKey, model: model, systemText: systemText, userPrompt: userPrompt)
        : await _callOpenAiCompatible(
            baseUrl: baseUrl,
            apiKey: apiKey,
            model: model,
            systemText: systemText,
            userPrompt: userPrompt,
          );

    await _recordUsage(persistence, kind, res.tokens, systemText, userPrompt, res.text);
    return _parseReply(res.text);
  }

  /// Streams tokens in real time via SSE (`streamGenerateContent?alt=sse` for Gemini,
  /// `stream: true` for OpenAI-compatible providers). Falls back to [sendPrompt] cleanly
  /// if streaming is unsupported by the endpoint before any chunks are emitted.
  static Future<AiReply> streamPrompt(
    PersistenceService persistence, {
    required String userPrompt,
    required void Function(String fullTextSoFar) onUpdate,
    AiRequestHandle? handle,
    bool includeSchema = true,
  }) async {
    final kind = AiProviderKind.fromId(persistence.getAiProvider());
    final apiKey = persistence.getAiApiKey(kind.id);
    final model = resolveModel(persistence, kind);
    final baseUrl = resolveBaseUrl(persistence, kind);

    if (kind != AiProviderKind.local && apiKey.isEmpty) {
      throw StateError(ModStrings.aiErrMissingKey);
    }

    final systemText = includeSchema ? vesecCapabilitySchema : 'You are a concise, accurate translator and assistant.';
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    handle?.attach(client);

    final buffer = StringBuffer();
    int? reportedTokens;
    var emittedAny = false;

    try {
      final Uri uri;
      final headers = <String, String>{};
      final Map<String, dynamic> payload;

      if (kind == AiProviderKind.gemini) {
        uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:streamGenerateContent?alt=sse&key=$apiKey');
        payload = {
          'systemInstruction': {
            'parts': [
              {'text': systemText},
            ],
          },
          'contents': [
            {
              'role': 'user',
              'parts': [
                {'text': userPrompt},
              ],
            },
          ],
        };
      } else {
        final normalized = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
        final endpoint = normalized.endsWith('/chat/completions') ? normalized : '$normalized/chat/completions';
        uri = Uri.parse(endpoint);
        if (apiKey.isNotEmpty) {
          headers[HttpHeaders.authorizationHeader] = 'Bearer $apiKey';
        }
        payload = {
          'model': model,
          'stream': true,
          'messages': [
            {'role': 'system', 'content': systemText},
            {'role': 'user', 'content': userPrompt},
          ],
        };
      }

      final req = await client.postUrl(uri).timeout(const Duration(seconds: 30));
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      headers.forEach(req.headers.set);
      req.add(utf8.encode(jsonEncode(payload)));

      final res = await req.close().timeout(const Duration(seconds: 90));
      if (res.statusCode == 404) {
        throw StateError(ModStrings.aiErrModelNotFound);
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw StateError('${ModStrings.aiErrInvalidKey} (HTTP ${res.statusCode})');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        final errBody = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
        throw StateError('HTTP ${res.statusCode}: ${errBody.length > 180 ? '${errBody.substring(0, 180)}…' : errBody}');
      }

      final contentType = res.headers.contentType?.mimeType.toLowerCase() ?? '';
      if (contentType.contains('application/json') && !contentType.contains('event-stream')) {
        // Endpoint replied with non-SSE JSON despite stream request.
        final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 45));
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final extracted = kind == AiProviderKind.gemini ? _extractGeminiChunk(decoded) : _extractOpenAiChunk(decoded);
          final tok = kind == AiProviderKind.gemini ? _extractGeminiTokens(decoded) : _extractOpenAiTokens(decoded);
          if (extracted != null && extracted.isNotEmpty) {
            buffer.write(extracted);
            onUpdate(buffer.toString());
            emittedAny = true;
          }
          if (tok != null) reportedTokens = tok;
        }
      } else {
        await for (final line in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(const Duration(seconds: 90))) {
          if (handle?.isCancelled == true) break;
          final trimmed = line.trim();
          if (!trimmed.startsWith('data:')) continue;
          final dataStr = trimmed.substring(5).trim();
          if (dataStr.isEmpty || dataStr == '[DONE]') continue;
          try {
            final decoded = jsonDecode(dataStr);
            if (decoded is Map<String, dynamic>) {
              final chunk = kind == AiProviderKind.gemini ? _extractGeminiChunk(decoded) : _extractOpenAiChunk(decoded);
              final tok = kind == AiProviderKind.gemini ? _extractGeminiTokens(decoded) : _extractOpenAiTokens(decoded);
              if (tok != null && tok > 0) reportedTokens = tok;
              if (chunk != null && chunk.isNotEmpty) {
                buffer.write(chunk);
                emittedAny = true;
                onUpdate(buffer.toString());
              }
            }
          } catch (_) {}
        }
      }

      if (handle?.isCancelled == true) {
        return _parseReply(buffer.toString());
      }

      if (!emittedAny) {
        return await sendPrompt(persistence, userPrompt: userPrompt, includeSchema: includeSchema);
      }

      final fullText = buffer.toString();
      await _recordUsage(persistence, kind, reportedTokens, systemText, userPrompt, fullText);
      return _parseReply(fullText);
    } on TimeoutException {
      if (handle?.isCancelled == true) return _parseReply(buffer.toString());
      throw StateError(ModStrings.aiErrTimeout90);
    } catch (e) {
      if (handle?.isCancelled == true) return _parseReply(buffer.toString());
      if (emittedAny) return _parseReply(buffer.toString());
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  static String? _extractGeminiChunk(Map<String, dynamic> json) {
    final candidates = json['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final content = (candidates.first as Map<String, dynamic>)['content'];
      final parts = content is Map<String, dynamic> ? content['parts'] : null;
      if (parts is List && parts.isNotEmpty) {
        final text = (parts.first as Map<String, dynamic>)['text'];
        if (text is String) return text;
      }
    }
    return null;
  }

  static int? _extractGeminiTokens(Map<String, dynamic> json) {
    final meta = json['usageMetadata'];
    if (meta is Map<String, dynamic>) {
      final total = meta['totalTokenCount'];
      if (total is int) return total;
    }
    return null;
  }

  static String? _extractOpenAiChunk(Map<String, dynamic> json) {
    final choices = json['choices'];
    if (choices is List && choices.isNotEmpty) {
      final first = choices.first as Map<String, dynamic>;
      final delta = first['delta'];
      if (delta is Map<String, dynamic> && delta['content'] is String) {
        return delta['content'] as String;
      }
      final msg = first['message'];
      if (msg is Map<String, dynamic> && msg['content'] is String) {
        return msg['content'] as String;
      }
    }
    return null;
  }

  static int? _extractOpenAiTokens(Map<String, dynamic> json) {
    final usage = json['usage'];
    if (usage is Map<String, dynamic>) {
      final total = usage['total_tokens'];
      if (total is int) return total;
    }
    return null;
  }

  static Future<({String text, int? tokens})> _callGemini({
    required String apiKey,
    required String model,
    required String systemText,
    required String userPrompt,
  }) async {
    final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$apiKey');
    final payload = {
      'systemInstruction': {
        'parts': [
          {'text': systemText},
        ],
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            {'text': userPrompt},
          ],
        },
      ],
    };
    final json = await _postJson(uri, payload, const {});
    final text = _extractGeminiChunk(json);
    if (text != null && text.trim().isNotEmpty) {
      return (text: text.trim(), tokens: _extractGeminiTokens(json));
    }
    throw StateError('Empty response from Gemini API.');
  }

  static Future<({String text, int? tokens})> _callOpenAiCompatible({
    required String baseUrl,
    required String apiKey,
    required String model,
    required String systemText,
    required String userPrompt,
  }) async {
    final normalized = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    final endpoint = normalized.endsWith('/chat/completions') ? normalized : '$normalized/chat/completions';
    final uri = Uri.parse(endpoint);
    final headers = <String, String>{
      if (apiKey.isNotEmpty) HttpHeaders.authorizationHeader: 'Bearer $apiKey',
    };
    final payload = {
      'model': model,
      'messages': [
        {'role': 'system', 'content': systemText},
        {'role': 'user', 'content': userPrompt},
      ],
    };
    final json = await _postJson(uri, payload, headers);
    final text = _extractOpenAiChunk(json);
    if (text != null && text.trim().isNotEmpty) {
      return (text: text.trim(), tokens: _extractOpenAiTokens(json));
    }
    throw StateError('Empty response from $endpoint.');
  }

  static Future<Map<String, dynamic>> _getJson(
    Uri uri,
    Map<String, String> extraHeaders,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 30));
      extraHeaders.forEach(req.headers.set);
      final res = await req.close().timeout(const Duration(seconds: 30));
      final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
      if (res.statusCode == 404) {
        throw StateError(ModStrings.aiErrModelNotFound);
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw StateError('${ModStrings.aiErrInvalidKey} (HTTP ${res.statusCode})');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StateError('HTTP ${res.statusCode}: ${body.length > 180 ? '${body.substring(0, 180)}…' : body}');
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw StateError('Invalid JSON response.');
    } on TimeoutException {
      throw StateError(ModStrings.aiErrTimeout90);
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>> _postJson(
    Uri uri,
    Map<String, dynamic> payload,
    Map<String, String> extraHeaders,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.postUrl(uri).timeout(const Duration(seconds: 30));
      req.headers.contentType = ContentType.json;
      extraHeaders.forEach(req.headers.set);
      req.add(utf8.encode(jsonEncode(payload)));
      final res = await req.close().timeout(const Duration(seconds: 90));
      final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 45));
      if (res.statusCode == 404) {
        throw StateError(ModStrings.aiErrModelNotFound);
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw StateError('${ModStrings.aiErrInvalidKey} (HTTP ${res.statusCode})');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StateError('HTTP ${res.statusCode}: ${body.length > 180 ? '${body.substring(0, 180)}…' : body}');
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw StateError('Invalid JSON response.');
    } on TimeoutException {
      throw StateError(ModStrings.aiErrTimeout90);
    } finally {
      client.close(force: true);
    }
  }

  static bool hasGeminiApiKey(PersistenceService persistence) {
    return persistence.getAiApiKey(AiProviderKind.gemini.id).trim().isNotEmpty;
  }

  static String _inferAudioMimeType(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.mp3')) return 'audio/mp3';
    if (lower.endsWith('.ogg') || lower.endsWith('.opus')) return 'audio/ogg';
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.webm')) return 'audio/webm';
    if (lower.endsWith('.3gp')) return 'audio/3gpp';
    if (lower.endsWith('.flac')) return 'audio/flac';
    return 'audio/mp4';
  }

  static String _extractGeminiText(Map<String, dynamic> json) {
    final candidates = json['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final content = (candidates.first as Map?)?['content'];
      final parts = (content is Map) ? content['parts'] : null;
      if (parts is List) {
        final buf = StringBuffer();
        for (final part in parts) {
          final text = (part is Map) ? part['text'] : null;
          if (text is String && text.isNotEmpty) buf.write(text);
        }
        return buf.toString().trim();
      }
    }
    return '';
  }

  static Future<Map<String, dynamic>> _postGeminiCancellable({
    required PersistenceService persistence,
    required Map<String, dynamic> payload,
    AiRequestHandle? handle,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final apiKey = persistence.getAiApiKey(AiProviderKind.gemini.id).trim();
    if (apiKey.isEmpty) {
      throw StateError('MISSING_GEMINI_KEY');
    }
    final model = resolveModel(persistence, AiProviderKind.gemini);
    final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$apiKey');
    final connTimeout = timeout < const Duration(seconds: 15) ? timeout : const Duration(seconds: 15);
    final client = HttpClient()..connectionTimeout = connTimeout;
    handle?.attach(client);
    try {
      if (handle?.isCancelled == true) throw StateError('CANCELLED');
      final req = await client.postUrl(uri).timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(payload)));
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join().timeout(timeout);
      if (handle?.isCancelled == true) throw StateError('CANCELLED');
      if (res.statusCode == 404) {
        throw StateError(ModStrings.aiErrModelNotFound);
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw StateError('${ModStrings.aiErrInvalidKey} (HTTP ${res.statusCode})');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StateError('HTTP ${res.statusCode}: ${body.length > 180 ? '${body.substring(0, 180)}…' : body}');
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw StateError('Invalid JSON response.');
    } on TimeoutException {
      throw StateError(
        timeout.inSeconds <= 20 ? 'انتهت مهلة الاتصال بـ Gemini (${timeout.inSeconds} ثانية).' : ModStrings.aiErrTimeout90,
      );
    } catch (e) {
      if (handle?.isCancelled == true) throw StateError('CANCELLED');
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends the actual voice note audio file to Gemini BYOK for accurate multilingual / code-switching transcription.
  static Future<String> transcribeAudioWithGemini({
    required PersistenceService persistence,
    required String audioPath,
    AiRequestHandle? handle,
  }) async {
    final file = File(audioPath);
    if (!await file.exists()) {
      throw StateError('ملف الصوت غير موجود.');
    }
    final size = await file.length();
    if (size > 15 * 1024 * 1024) {
      throw StateError('حجم ملف الصوت أكبر من 15 MB — استخدم التفريغ المحلي أو قصّ الملف.');
    }
    final bytes = await file.readAsBytes();
    if (handle?.isCancelled == true) throw StateError('CANCELLED');
    final b64 = base64Encode(bytes);
    final mime = _inferAudioMimeType(audioPath);

    final payload = <String, dynamic>{
      'contents': [
        {
          'parts': [
            {
              'text':
                  'Transcribe this audio accurately verbatim. '
                  'Auto-detect the spoken language(s) including Arabic (Modern Standard or Egyptian dialect), '
                  'English, or mixed Arabic+English code-switching. '
                  'Keep technical English words in English letters with correct spelling inside Arabic sentences. '
                  'Do NOT translate unless explicitly spoken. Add natural punctuation. '
                  'Return ONLY the final transcript text with no preamble or commentary.',
            },
            {
              'inline_data': {
                'mime_type': mime,
                'data': b64,
              },
            },
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.1,
      },
    };
    final json = await _postGeminiCancellable(persistence: persistence, payload: payload, handle: handle);
    return _extractGeminiText(json);
  }

  /// Lightweight text-only Gemini call to fix spelling, punctuation, and obvious misheard words.
  static Future<String> cleanupTranscriptWithGemini({
    required PersistenceService persistence,
    required String text,
    AiRequestHandle? handle,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    final payload = <String, dynamic>{
      'contents': [
        {
          'parts': [
            {
              'text':
                  'Fix spelling, punctuation, and obvious speech-recognition typos in this transcript. '
                  'Keep the original language(s) and keep technical English words accurately spelled in English letters. '
                  'Do NOT translate or summarize. Return ONLY the cleaned text.\n\n$trimmed',
            },
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.1,
      },
    };
    final json = await _postGeminiCancellable(persistence: persistence, payload: payload, handle: handle);
    return _extractGeminiText(json);
  }

  /// Lightweight text-only Gemini call to translate a transcript into natural Arabic.
  static Future<String> translateTranscriptToArabicWithGemini({
    required PersistenceService persistence,
    required String text,
    AiRequestHandle? handle,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    final payload = <String, dynamic>{
      'contents': [
        {
          'parts': [
            {
              'text':
                  'Translate the following transcript into clear, natural Arabic. '
                  'Keep technical English terms in English letters when appropriate. '
                  'Return ONLY the Arabic translation.\n\n$trimmed',
            },
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.2,
      },
    };
    final json = await _postGeminiCancellable(persistence: persistence, payload: payload, handle: handle);
    return _extractGeminiText(json);
  }

  /// Defensively parses Gemini's diagnostic JSON output (stripping markdown fences if present)
  /// and strictly validates `suggested_fix_id` against [SafeFixAction].
  static AiDiagnosticResult parseAiDiagnosticJson(String rawText) {
    var cleaned = rawText.trim();
    if (cleaned.startsWith('```')) {
      cleaned = cleaned.replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '');
      cleaned = cleaned.replaceFirst(RegExp(r'\s*```$'), '').trim();
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } catch (_) {
      final firstBrace = cleaned.indexOf('{');
      final lastBrace = cleaned.lastIndexOf('}');
      if (firstBrace != -1 && lastBrace > firstBrace) {
        try {
          decoded = jsonDecode(cleaned.substring(firstBrace, lastBrace + 1));
        } catch (_) {}
      }
    }

    if (decoded is Map<String, dynamic>) {
      final reasonRaw = decoded['reason']?.toString().trim() ?? '';
      final stepsRaw = decoded['steps'];
      final steps = <String>[];
      if (stepsRaw is List) {
        for (final item in stepsRaw) {
          final s = item?.toString().trim() ?? '';
          if (s.isNotEmpty) steps.add(s);
        }
      }
      final rawFixId = decoded['suggested_fix_id']?.toString();
      final validatedFix = SafeFixAction.fromId(rawFixId);
      return AiDiagnosticResult(
        reason: reasonRaw.isNotEmpty ? reasonRaw : 'تعذر استخراج تفسير واضح من رد الذكاء الاصطناعي.',
        steps: steps,
        suggestedFix: validatedFix,
      );
    }

    return AiDiagnosticResult(
      reason: cleaned.isNotEmpty ? cleaned : 'تعذر قراءة رد الذكاء الاصطناعي.',
    );
  }

  /// On-demand error diagnosis using the user's existing Gemini BYOK key/model settings.
  /// Sends ONLY the privacy-redacted [ErrorDiagnosticSnapshot] with a 15-second timeout
  /// and records token usage via [PersistenceService.recordAiTokenUsage].
  static Future<AiDiagnosticResult> diagnoseErrorWithGemini({
    required PersistenceService persistence,
    required ErrorDiagnosticSnapshot snapshot,
    String languageCode = 'ar',
    AiRequestHandle? handle,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final isArabic = languageCode.toLowerCase().startsWith('ar');
    final allowedIds = SafeFixAction.values.map((a) => '"${a.id}"').join(', ');
    final redactedReport = snapshot.toRedactedReport();
    final targetLang = isArabic ? 'Arabic' : 'English';

    final prompt =
        'You are a concise, expert troubleshooting assistant for the VeSec app (Android & Windows, Flutter/Rust/FFmpeg).\n'
        'Analyze this privacy-redacted diagnostic snapshot and reply ONLY with strict JSON matching this exact schema:\n'
        '{\n'
        '  "reason": "Short, clear explanation of the likely root cause in $targetLang.",\n'
        '  "steps": ["Optional actionable step 1 in $targetLang", "Optional step 2 in $targetLang"],\n'
        '  "suggested_fix_id": one of [$allowedIds] or null if none apply\n'
        '}\n'
        'Rules:\n'
        '- Output ONLY valid JSON. Do not include markdown fences or extra text.\n'
        '- Never invent a suggested_fix_id outside the whitelist; use null if unsure.\n'
        '- Keep "reason" concise (1-2 sentences) and "steps" to at most 3 short items.\n\n'
        '$redactedReport';

    final payload = <String, dynamic>{
      'contents': [
        {
          'parts': [
            {'text': prompt},
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.1,
        'responseMimeType': 'application/json',
      },
    };

    final json = await _postGeminiCancellable(
      persistence: persistence,
      payload: payload,
      handle: handle,
      timeout: timeout,
    );
    final rawText = _extractGeminiText(json);
    await _recordUsage(
      persistence,
      AiProviderKind.gemini,
      _extractGeminiTokens(json),
      '',
      prompt,
      rawText,
    );
    return parseAiDiagnosticJson(rawText);
  }
}
