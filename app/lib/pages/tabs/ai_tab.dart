import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/provider/chat_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/ai_assistant_service.dart';
import 'package:localsend_app/util/error_diagnostics.dart';
import 'package:localsend_app/util/mod_strings.dart';
import 'package:localsend_app/util/native/android_mod_channel.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/tinyasr_ffi.dart';
import 'package:localsend_app/util/tinyasr_service.dart';
import 'package:localsend_app/widget/ai_rich_message.dart';
import 'package:localsend_app/widget/ai_usage_cards.dart';
import 'package:localsend_app/widget/dialogs/error_diagnostic_dialog.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _AiQuickMode {
  standard,
  appActions,
  translate,
  deepExplain
  ;

  String get label {
    switch (this) {
      case _AiQuickMode.standard:
        return ModStrings.aiTab;
      case _AiQuickMode.appActions:
        return ModStrings.aiModeAppActions;
      case _AiQuickMode.translate:
        return ModStrings.aiModeTranslate;
      case _AiQuickMode.deepExplain:
        return ModStrings.aiModeDeep;
    }
  }

  IconData get icon {
    switch (this) {
      case _AiQuickMode.standard:
        return Icons.auto_awesome;
      case _AiQuickMode.appActions:
        return Icons.tune_rounded;
      case _AiQuickMode.translate:
        return Icons.translate_rounded;
      case _AiQuickMode.deepExplain:
        return Icons.psychology_outlined;
    }
  }
}

class _AiChatMsg {
  final bool isUser;
  final String text;
  final String? attachmentName;
  final String? attachmentExcerpt;
  final AiToolProposal? proposal;
  final bool proposalResolved;
  final bool isError;

  const _AiChatMsg({
    required this.isUser,
    required this.text,
    this.attachmentName,
    this.attachmentExcerpt,
    this.proposal,
    this.proposalResolved = false,
    this.isError = false,
  });

  _AiChatMsg resolve({String? outcomeText, bool? isError}) {
    final trimmedExisting = text.trim();
    final trimmedOutcome = outcomeText?.trim() ?? '';
    final nextText = trimmedOutcome.isEmpty
        ? text
        : ((trimmedExisting.isEmpty || this.isError) ? trimmedOutcome : '$trimmedExisting\n\n$trimmedOutcome');
    return _AiChatMsg(
      isUser: isUser,
      text: nextText,
      attachmentName: attachmentName,
      attachmentExcerpt: attachmentExcerpt,
      proposal: proposal,
      proposalResolved: true,
      isError: isError ?? this.isError,
    );
  }

  Map<String, dynamic> toJson() => {
    'isUser': isUser,
    'text': text,
    if (attachmentName != null) 'attachmentName': attachmentName,
    if (attachmentExcerpt != null) 'attachmentExcerpt': attachmentExcerpt,
    if (proposal != null)
      'proposal': {
        'name': proposal!.name,
        'args': proposal!.args,
        'summary': proposal!.summary,
      },
    'proposalResolved': proposalResolved,
    'isError': isError,
  };

  factory _AiChatMsg.fromJson(Map<String, dynamic> json) {
    AiToolProposal? proposal;
    final rawProposal = json['proposal'];
    if (rawProposal is Map<String, dynamic> && rawProposal['name'] is String) {
      proposal = AiToolProposal(
        name: rawProposal['name'] as String,
        args: rawProposal['args'] is Map<String, dynamic> ? rawProposal['args'] as Map<String, dynamic> : <String, dynamic>{},
        summary: (rawProposal['summary'] as String?) ?? (rawProposal['name'] as String),
      );
    }
    return _AiChatMsg(
      isUser: json['isUser'] == true,
      text: (json['text'] as String?) ?? '',
      attachmentName: json['attachmentName'] as String?,
      attachmentExcerpt: json['attachmentExcerpt'] as String?,
      proposal: proposal,
      proposalResolved: json['proposalResolved'] == true,
      isError: json['isError'] == true,
    );
  }
}

class _AiConversation {
  final String id;
  final String title;
  final int updatedAtMs;
  final List<_AiChatMsg> messages;

  const _AiConversation({
    required this.id,
    required this.title,
    required this.updatedAtMs,
    required this.messages,
  });

  _AiConversation copyWith({
    String? title,
    int? updatedAtMs,
    List<_AiChatMsg>? messages,
  }) => _AiConversation(
    id: id,
    title: title ?? this.title,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    messages: messages ?? this.messages,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'updatedAtMs': updatedAtMs,
    'messages': messages.map((m) => m.toJson()).toList(),
  };

  factory _AiConversation.fromJson(Map<String, dynamic> json) {
    final rawMsgs = json['messages'];
    final msgs = <_AiChatMsg>[];
    if (rawMsgs is List) {
      for (final item in rawMsgs) {
        if (item is Map<String, dynamic>) {
          msgs.add(_AiChatMsg.fromJson(item));
        }
      }
    }
    return _AiConversation(
      id: (json['id'] as String?) ?? DateTime.now().microsecondsSinceEpoch.toString(),
      title: (json['title'] as String?) ?? ModStrings.aiNewChat,
      updatedAtMs: (json['updatedAtMs'] as int?) ?? 0,
      messages: msgs,
    );
  }
}

/// Full-screen Gemini / Claude-style AI Assistant workspace tab.
class AiTab extends StatefulWidget {
  const AiTab({super.key});

  @override
  State<AiTab> createState() => _AiTabState();
}

class _AiTabState extends State<AiTab> with Refena {
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();

  List<_AiConversation> _conversations = [];
  String? _activeId;
  _AiQuickMode _mode = _AiQuickMode.standard;

  String? _pendingAttachmentName;
  String? _pendingAttachmentExcerpt;

  bool _loading = false;
  int _requestToken = 0;
  AiRequestHandle? _activeHandle;
  String? _statusText;
  bool _userScrolledUp = false;

  bool _isListening = false;
  bool _isPreparingMic = false;
  TinyAsrOfflineLang _micLang = TinyAsrOfflineLang.ar;
  TinyAsrStreamingSession? _micSession;
  String _micBaseText = '';
  Timer? _micPulseTimer;
  bool _micPulseOn = false;

  @override
  void initState() {
    super.initState();
    _loadConversations();
    _scrollController.addListener(_onScrollChanged);
  }

  @override
  void deactivate() {
    if (_isListening || _micSession != null) {
      unawaited(_stopMicDictation(finalize: false));
    }
    super.deactivate();
  }

  @override
  void dispose() {
    _micPulseTimer?.cancel();
    _micPulseTimer = null;
    if (_isListening || _micSession != null) {
      setPcmChunkHandler(null);
      unawaited(stopPcmMicStream());
      _micSession?.dispose();
      _micSession = null;
    }
    _activeHandle?.cancel();
    _scrollController.removeListener(_onScrollChanged);
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _showMicSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  void _appendTranscriptToInput(String transcript) {
    final clean = TinyAsrService.cleanTranscriptText(transcript);
    final base = _micBaseText.trimRight();
    final combined = clean.isEmpty ? base : (base.isEmpty ? clean : '$base $clean');
    _inputController.value = TextEditingValue(
      text: combined,
      selection: TextSelection.collapsed(offset: combined.length),
    );
  }

  Future<bool> _ensureMicPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      final status = await Permission.microphone.status;
      if (status.isGranted) return true;
      final req = await Permission.microphone.request();
      if (req.isGranted) return true;
      _showMicSnack('صلاحية الميكروفون مطلوبة للإملاء الصوتي.');
      return false;
    } catch (_) {
      _showMicSnack('تعذر التحقق من صلاحية الميكروفون.');
      return false;
    }
  }

  Future<bool> _confirmAndDownloadMicModel(TinyAsrOfflineLang lang) async {
    final service = TinyAsrService.instance;
    if (await service.isModelReady(lang: lang)) return true;
    if (!mounted) return false;

    final sizeLabel = service.expectedSizeLabelFor(lang);
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        var downloading = false;
        var progress = 0.0;
        String? error;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => Directionality(
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              title: Text('تنزيل موديل «${lang.label}»'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('سيتم تنزيل موديل TinyASR (${lang.label}) مرة واحدة ليعمل محلياً بدون إنترنت. الحجم التقريبي: $sizeLabel.'),
                  if (downloading) ...[
                    const SizedBox(height: 12),
                    LinearProgressIndicator(value: progress > 0 ? progress : null),
                    const SizedBox(height: 6),
                    Text('${(progress * 100).round()}%'),
                  ],
                  if (error != null) ...[
                    const SizedBox(height: 8),
                    Text(error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    if (downloading) service.cancelDownload();
                    Navigator.of(dialogCtx).pop(false);
                  },
                  child: const Text('إلغاء'),
                ),
                if (!downloading)
                  FilledButton(
                    onPressed: () async {
                      setDialogState(() {
                        downloading = true;
                        progress = 0.0;
                        error = null;
                      });
                      final ok = await service.downloadModel(
                        lang: lang,
                        onProgress: (p, _, _) {
                          if (!dialogCtx.mounted) return;
                          setDialogState(() => progress = p);
                        },
                      );
                      if (!dialogCtx.mounted) return;
                      if (ok) {
                        Navigator.of(dialogCtx).pop(true);
                      } else {
                        setDialogState(() {
                          downloading = false;
                          error = 'تعذر تنزيل الموديل. تحقق من الاتصال وحاول مرة أخرى.';
                        });
                      }
                    },
                    child: const Text('تنزيل وبدء'),
                  ),
              ],
            ),
          ),
        );
      },
    );
    return result == true;
  }

  Future<void> _toggleMicDictation() async {
    if (_isPreparingMic) return;
    if (_isListening) {
      await _stopMicDictation(finalize: true);
      return;
    }

    if (!Platform.isAndroid && !Platform.isWindows) {
      _showMicSnack('الإملاء الصوتي غير متصل على هذا النظام حالياً.');
      return;
    }

    if (!await _ensureMicPermission()) return;
    if (!mounted) return;

    if (!TinyAsrFfi.instance.isAvailable) {
      _showMicSnack('مكتبة TinyASR الأصلية (libtinyasr.so / tinyasr.dll) غير متوفرة في هذا البناء بعد.');
      return;
    }

    final ready = await _confirmAndDownloadMicModel(_micLang);
    if (!ready || !mounted) return;

    setState(() => _isPreparingMic = true);
    try {
      final paths = await TinyAsrService.instance.ensureUncompressedModelPaths(_micLang);
      if (paths == null) {
        _showMicSnack('تعذر تجهيز ملفات الموديل المحلي.');
        return;
      }

      final session = TinyAsrFfi.instance.openSession(
        asrModelPath: paths.asrPath,
        vadModelPath: paths.vadPath,
        langCode: _micLang.code,
      );
      if (session == null) {
        _showMicSnack('تعذر بدء جلسة TinyASR المحلية.');
        return;
      }

      _micBaseText = _inputController.text;
      _micSession = session;

      setPcmChunkHandler((chunk) {
        if (!_isListening || !mounted) return;
        final text = _micSession?.pushPcm16(chunk) ?? '';
        _appendTranscriptToInput(text);
      });

      final started = await startPcmMicStream();
      if (!started) {
        setPcmChunkHandler(null);
        session.dispose();
        _micSession = null;
        if (Platform.isWindows) {
          _showMicSnack('التقاط الميكروفون المباشر لـ Windows قيد التجهيز — يمكنك استخدام الكتابة أو النسخ.');
        } else if (mounted) {
          unawaited(
            ErrorDiagnosticDialog.captureAndShow(
              context,
              feature: DiagnosticFeature.audio,
              error: 'تعذر تشغيل الميكروفون لالتقاط الصوت.',
              persistence: ref.read(persistenceProvider),
              onRetryOperation: _toggleMicDictation,
            ),
          );
        }
        return;
      }

      if (!mounted) {
        await _stopMicDictation(finalize: false);
        return;
      }

      _micPulseTimer?.cancel();
      _micPulseOn = true;
      _micPulseTimer = Timer.periodic(const Duration(milliseconds: 550), (_) {
        if (!mounted || !_isListening) return;
        setState(() => _micPulseOn = !_micPulseOn);
      });

      setState(() => _isListening = true);
    } finally {
      if (mounted) {
        setState(() => _isPreparingMic = false);
      }
    }
  }

  Future<void> _stopMicDictation({required bool finalize}) async {
    _micPulseTimer?.cancel();
    _micPulseTimer = null;
    _micPulseOn = false;

    setPcmChunkHandler(null);
    await stopPcmMicStream();

    final session = _micSession;
    _micSession = null;
    if (session != null) {
      if (finalize) {
        final refined = session.finish();
        if (mounted && refined.isNotEmpty) {
          _appendTranscriptToInput(refined);
        }
      }
      session.dispose();
    }

    if (mounted) {
      setState(() => _isListening = false);
    }
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    _userScrolledUp = (pos.maxScrollExtent - pos.pixels) > 90;
  }

  void _loadConversations() {
    final raw = ref.read(persistenceProvider).getAiConversationsJson();
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final loaded = decoded.whereType<Map<String, dynamic>>().map(_AiConversation.fromJson).toList()
          ..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
        _conversations = loaded;
        if (loaded.isNotEmpty) {
          _activeId = loaded.first.id;
        }
      }
    } catch (_) {}
  }

  Future<void> _persistConversations() async {
    try {
      final trimmed = _conversations.take(30).toList();
      final encoded = jsonEncode(trimmed.map((c) => c.toJson()).toList());
      await ref.read(persistenceProvider).setAiConversationsJson(encoded);
    } catch (_) {}
  }

  _AiConversation? get _activeConversation {
    if (_activeId == null) return null;
    for (final c in _conversations) {
      if (c.id == _activeId) return c;
    }
    return null;
  }

  List<_AiChatMsg> get _activeMessages => _activeConversation?.messages ?? const [];

  void _startNewChat() {
    _activeHandle?.cancel();
    setState(() {
      _activeId = null;
      _pendingAttachmentName = null;
      _pendingAttachmentExcerpt = null;
      _loading = false;
      _statusText = null;
      _userScrolledUp = false;
      _requestToken++;
    });
  }

  void _scrollToBottom({bool force = false}) {
    if (!force && _userScrolledUp) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        unawaited(
          _scrollController.animateTo(
            _scrollController.position.maxScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          ),
        );
      }
    });
  }

  void _openAiSettings() {
    unawaited(ref.read(persistenceProvider).setSettingsSectionExpanded('ai_assistant', true));
    ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.settings));
  }

  bool _isProviderConfigured(PersistenceService p, AiProviderKind kind) {
    if (kind == AiProviderKind.local) return true;
    return p.getAiApiKey(kind.id).trim().isNotEmpty;
  }

  String _composePrompt(String userText, {String? attachmentName, String? attachmentExcerpt}) {
    final p = ref.read(persistenceProvider);
    final buffer = StringBuffer();
    switch (_mode) {
      case _AiQuickMode.appActions:
        buffer.writeln('[Mode: App Actions — propose a VeSec tool call if appropriate.]');
      case _AiQuickMode.translate:
        final target = p.getTranslateTargetLang();
        buffer.writeln('[Mode: Quick Translate into language "$target". Output clean translation.]');
      case _AiQuickMode.deepExplain:
        buffer.writeln('[Mode: Deep Explain — give a thorough, well-structured explanation.]');
      case _AiQuickMode.standard:
        break;
    }
    if (attachmentName != null && attachmentName.isNotEmpty) {
      buffer.writeln('[Attached file: $attachmentName]');
      if (attachmentExcerpt != null && attachmentExcerpt.isNotEmpty) {
        buffer.writeln('---\n$attachmentExcerpt\n---');
      }
    }
    buffer.write(userText);
    return buffer.toString();
  }

  Future<void> _sendPrompt({String? overrideText, bool isRegenerate = false, int? truncateFromIndex}) async {
    if (_isListening || _micSession != null) {
      await _stopMicDictation(finalize: true);
    }
    final rawText = (overrideText ?? _inputController.text).trim();
    final attName = isRegenerate ? null : _pendingAttachmentName;
    final attExcerpt = isRegenerate ? null : _pendingAttachmentExcerpt;
    if ((rawText.isEmpty && attName == null) || _loading) return;

    if (overrideText == null) {
      _inputController.clear();
    }

    final displayText = rawText.isNotEmpty ? rawText : attName!;
    final userMsg = _AiChatMsg(
      isUser: true,
      text: displayText,
      attachmentName: attName,
      attachmentExcerpt: attExcerpt,
    );

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final convId = _activeId ?? nowMs.toString();
    final existing = _activeConversation;

    final updatedMsgs = List<_AiChatMsg>.from(existing?.messages ?? const []);
    if (truncateFromIndex != null && truncateFromIndex >= 0 && truncateFromIndex < updatedMsgs.length) {
      updatedMsgs.removeRange(truncateFromIndex, updatedMsgs.length);
      updatedMsgs.add(userMsg);
    } else if (isRegenerate) {
      if (updatedMsgs.isNotEmpty && !updatedMsgs.last.isUser) {
        updatedMsgs.removeLast();
      }
    } else {
      updatedMsgs.add(userMsg);
    }

    final cleanTitle = displayText.replaceAll(RegExp(r'\s+'), ' ').trim();
    final title = existing != null && truncateFromIndex != 0
        ? existing.title
        : (cleanTitle.length > 40 ? '${cleanTitle.substring(0, 40)}…' : cleanTitle);

    final placeholderAssistant = const _AiChatMsg(isUser: false, text: '');
    final updatedConv = _AiConversation(
      id: convId,
      title: title,
      updatedAtMs: nowMs,
      messages: [...updatedMsgs, placeholderAssistant],
    );

    final p = ref.read(persistenceProvider);
    final kind = AiProviderKind.fromId(p.getAiProvider());
    final activeModel = AiAssistantService.resolveModel(p, kind);

    final handle = AiRequestHandle();
    _activeHandle = handle;
    final token = ++_requestToken;
    _userScrolledUp = false;

    setState(() {
      _activeId = convId;
      _pendingAttachmentName = null;
      _pendingAttachmentExcerpt = null;
      _loading = true;
      _statusText = ModStrings.aiConnectingTo(activeModel);
      _conversations = [
        updatedConv,
        ..._conversations.where((c) => c.id != convId),
      ];
    });
    _scrollToBottom(force: true);
    await _persistConversations();

    final composed = _composePrompt(
      displayText,
      attachmentName: attName,
      attachmentExcerpt: attExcerpt,
    );

    try {
      final reply = await AiAssistantService.streamPrompt(
        p,
        userPrompt: composed,
        handle: handle,
        includeSchema: _mode == _AiQuickMode.standard || _mode == _AiQuickMode.appActions,
        onUpdate: (partial) {
          if (!mounted || token != _requestToken) return;
          _replaceLastAssistantMsg(convId, _AiChatMsg(isUser: false, text: partial), persist: false);
          if (_statusText != null) {
            setState(() => _statusText = null);
          }
          _scrollToBottom();
        },
      );
      if (!mounted || token != _requestToken) return;
      final isEmptyNoTool = reply.text.trim().isEmpty && reply.toolProposal == null && !handle.isCancelled;
      final finalText = handle.isCancelled && reply.text.trim().isEmpty
          ? ModStrings.aiStoppedResponse
          : (isEmptyNoTool ? ModStrings.aiEmptyReplyFallback : reply.text);
      _replaceLastAssistantMsg(
        convId,
        _AiChatMsg(
          isUser: false,
          text: finalText,
          proposal: reply.toolProposal,
          isError: isEmptyNoTool,
        ),
        persist: true,
      );
    } catch (e) {
      if (!mounted || token != _requestToken) return;
      _replaceLastAssistantMsg(
        convId,
        _AiChatMsg(isUser: false, text: '$e', isError: true),
        persist: true,
      );
    } finally {
      if (mounted && token == _requestToken) {
        setState(() {
          _loading = false;
          _statusText = null;
          _activeHandle = null;
        });
      }
    }
  }

  void _replaceLastAssistantMsg(String convId, _AiChatMsg msg, {required bool persist}) {
    final idx = _conversations.indexWhere((c) => c.id == convId);
    if (idx == -1) return;
    final conv = _conversations[idx];
    final msgs = List<_AiChatMsg>.from(conv.messages);
    if (msgs.isNotEmpty && !msgs.last.isUser) {
      msgs[msgs.length - 1] = msg;
    } else {
      msgs.add(msg);
    }
    final updated = conv.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch, messages: msgs);
    setState(() {
      _conversations = [updated, ..._conversations.where((c) => c.id != convId)];
    });
    if (persist) {
      unawaited(_persistConversations());
      _scrollToBottom();
    }
  }

  void _stopGeneration() {
    final convId = _activeId;
    _activeHandle?.cancel();
    _activeHandle = null;
    _requestToken++;
    setState(() {
      _loading = false;
      _statusText = null;
    });
    if (convId != null) {
      final conv = _activeConversation;
      if (conv != null && conv.messages.isNotEmpty && !conv.messages.last.isUser && conv.messages.last.text.trim().isEmpty) {
        _replaceLastAssistantMsg(convId, _AiChatMsg(isUser: false, text: ModStrings.aiStoppedResponse), persist: true);
      } else {
        unawaited(_persistConversations());
      }
    }
  }

  Future<void> _editAndResend(int index, String originalText) async {
    final ctrl = TextEditingController(text: originalText);
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(ModStrings.aiEditMessage),
        content: TextField(
          controller: ctrl,
          minLines: 2,
          maxLines: 6,
          autofocus: true,
          decoration: InputDecoration(
            filled: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: Text(t.general.cancel)),
          FilledButton(onPressed: () => Navigator.of(dialogCtx).pop(ctrl.text.trim()), child: Text(ModStrings.aiEditAndResend)),
        ],
      ),
    );
    ctrl.dispose();
    if (updated != null && updated.isNotEmpty && mounted) {
      await _sendPrompt(overrideText: updated, truncateFromIndex: index);
    }
  }

  String _formatConversationExport(_AiConversation conv, {required bool markdown}) {
    final buf = StringBuffer();
    if (markdown) {
      buf.writeln('# ${conv.title}');
      buf.writeln();
    } else {
      buf.writeln(conv.title);
      buf.writeln('=' * conv.title.length.clamp(6, 40));
      buf.writeln();
    }
    for (final m in conv.messages) {
      final speaker = m.isUser ? (markdown ? '### User' : 'User:') : (markdown ? '### VeSec AI' : 'VeSec AI:');
      buf.writeln(speaker);
      buf.writeln(m.text);
      buf.writeln();
    }
    return buf.toString().trimRight();
  }

  Future<void> _exportContent(String content, String fileStem) async {
    final safeStem = fileStem.replaceAll(RegExp(r'[^a-zA-Z0-9_\u0600-\u06FF-]+'), '_').trim();
    final stem = safeStem.isEmpty ? 'vesec_ai_export' : (safeStem.length > 36 ? safeStem.substring(0, 36) : safeStem);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: Text(ModStrings.aiExportMd),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _saveExportFile(content, '$stem.md');
              },
            ),
            ListTile(
              leading: const Icon(Icons.text_snippet_outlined),
              title: Text(ModStrings.aiExportTxt),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _saveExportFile(content, '$stem.txt');
              },
            ),
            ListTile(
              leading: const Icon(Icons.send_rounded),
              title: Text(ModStrings.aiExportSendLan),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _sendExportOverLan(content, '$stem.md');
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _saveExportFile(String content, String fileName) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final outDir = Directory('${dir.path}${Platform.pathSeparator}VeSec_AI');
      if (!await outDir.exists()) {
        await outDir.create(recursive: true);
      }
      final file = File('${outDir.path}${Platform.pathSeparator}$fileName');
      await file.writeAsString(content);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.aiExportSaved(file.path))));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _sendExportOverLan(String content, String fileName) async {
    try {
      final file = File('${Directory.systemTemp.path}${Platform.pathSeparator}$fileName');
      await file.writeAsString(content);
      await ref
          .redux(selectedSendingFilesProvider)
          .dispatchAsync(
            AddFilesAction(files: [file], converter: CrossFileConverters.convertFile),
          );
      if (mounted) {
        ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  void _appendAssistantMsg(String convId, _AiChatMsg msg) {
    final idx = _conversations.indexWhere((c) => c.id == convId);
    if (idx == -1) return;
    final conv = _conversations[idx];
    final updated = conv.copyWith(
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      messages: [...conv.messages, msg],
    );
    setState(() {
      _conversations = [
        updated,
        ..._conversations.where((c) => c.id != convId),
      ];
    });
    unawaited(_persistConversations());
    _scrollToBottom();
  }

  void _resolveProposal(int msgIndex, {bool markResolved = true, String? outcomeText, bool? isError}) {
    final conv = _activeConversation;
    if (conv == null || msgIndex < 0 || msgIndex >= conv.messages.length) return;
    final msgs = List<_AiChatMsg>.from(conv.messages);
    if (markResolved) {
      msgs[msgIndex] = msgs[msgIndex].resolve(outcomeText: outcomeText, isError: isError);
    }
    final updated = conv.copyWith(messages: msgs);
    setState(() {
      _conversations = _conversations.map((c) => c.id == conv.id ? updated : c).toList();
    });
    unawaited(_persistConversations());
  }

  Future<void> _executeProposal(int msgIndex, AiToolProposal proposal) async {
    final settingsNotifier = ref.notifier(settingsProvider);
    final convId = _activeId;
    var outcome = '✅ ${ModStrings.aiActionConfirmed}';
    try {
      switch (proposal.name) {
        case 'change_setting':
          final key = proposal.args['key']?.toString() ?? '';
          final val = proposal.args['value'];
          if (key == 'theme' && val is String) {
            final mode = switch (val.toLowerCase()) {
              'light' => ThemeMode.light,
              'dark' => ThemeMode.dark,
              _ => ThemeMode.system,
            };
            await settingsNotifier.setTheme(mode);
          } else if (key == 'enableAnimations' && val is bool) {
            await settingsNotifier.setEnableAnimations(val);
          } else if (key == 'quickSave' && val is bool) {
            await settingsNotifier.setQuickSave(val);
          } else if (key == 'sortFilesByType' && val is bool) {
            await settingsNotifier.setSortFilesByType(val);
          } else if (key == 'stripExifMetadata' && val is bool) {
            await settingsNotifier.setStripExifMetadata(val);
          } else if (key == 'convertModernImagesToJpg' && val is bool) {
            await settingsNotifier.setConvertModernImagesToJpg(val);
          } else if (key == 'autoZipFolders' && val is bool) {
            await settingsNotifier.setAutoZipFolders(val);
          } else if (key == 'forceIpv4' && val is bool) {
            await settingsNotifier.setForceIpv4(val);
          } else if (key == 'enableHaptics' && val is bool) {
            await settingsNotifier.setEnableHaptics(val);
          }
          outcome = ModStrings.aiActionSettingUpdated(key.isNotEmpty ? key : proposal.summary);
        case 'send_message':
          final peerAlias = proposal.args['peer']?.toString().trim() ?? '';
          final text = proposal.args['text']?.toString().trim() ?? '';
          if (peerAlias.isEmpty || text.isEmpty) {
            throw StateError(ModStrings.aiActionFailed(proposal.summary));
          }
          final chatNotifier = ref.notifier(chatProvider);
          final peerKey = chatNotifier.resolvePeerKey(peerAlias: peerAlias);
          await chatNotifier.queueMessage(peerId: peerKey, peerAlias: peerAlias, text: text);
          outcome = ModStrings.aiActionSentTo(peerAlias);
        case 'translate_message':
          final text = proposal.args['text']?.toString() ?? '';
          final lang = proposal.args['targetLang']?.toString() ?? ref.read(persistenceProvider).getTranslateTargetLang();
          if (text.isNotEmpty) {
            final translated = await AiAssistantService.translateText(
              ref.read(persistenceProvider),
              text: text,
              targetLang: lang,
            );
            if (mounted && convId != null) {
              _appendAssistantMsg(convId, _AiChatMsg(isUser: false, text: translated));
            }
          }
        default:
          break;
      }
      if (mounted) {
        _resolveProposal(msgIndex, outcomeText: outcome, isError: false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(outcome)));
      }
    } catch (e) {
      final errMsg = ModStrings.aiActionFailed('$e');
      if (mounted) {
        _resolveProposal(msgIndex, outcomeText: errMsg, isError: true);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(errMsg)));
      }
    }
  }

  Future<String?> _readTextExcerpt(String path) async {
    try {
      const textExts = {'.txt', '.md', '.json', '.dart', '.py', '.js', '.ts', '.yaml', '.yml', '.xml', '.html', '.css', '.csv', '.log', '.rs'};
      final lower = path.toLowerCase();
      if (!textExts.any(lower.endsWith)) return null;
      final file = File(path);
      if (!await file.exists()) return null;
      final size = await file.length();
      if (size > 512 * 1024) return null;
      final content = await file.readAsString();
      return content.length > 4000 ? '${content.substring(0, 4000)}\n…' : content;
    } catch (_) {
      return null;
    }
  }

  Future<void> _pickFile() async {
    try {
      final result = await FilePicker.pickFiles();
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.first;
      final path = picked.path;
      final excerpt = path != null ? await _readTextExcerpt(path) : null;
      if (mounted) {
        setState(() {
          _pendingAttachmentName = picked.name;
          _pendingAttachmentExcerpt = excerpt;
        });
      }
    } catch (_) {}
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(source: source, imageQuality: 85);
      if (picked == null) return;
      if (mounted) {
        setState(() {
          _pendingAttachmentName = picked.name;
          _pendingAttachmentExcerpt = null;
        });
      }
    } catch (_) {}
  }

  Future<void> _openAttachAndToolsSheet() async {
    final colors = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ModStrings.aiAttachTitle,
                  style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _AttachCircleButton(
                      icon: Icons.insert_drive_file_rounded,
                      label: ModStrings.aiAttachFiles,
                      color: const Color(0xFF5E6AD2),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(_pickFile());
                      },
                    ),
                    _AttachCircleButton(
                      icon: Icons.photo_library_rounded,
                      label: ModStrings.aiAttachPhotos,
                      color: const Color(0xFF00B8D4),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(_pickImage(ImageSource.gallery));
                      },
                    ),
                    if (Platform.isAndroid || Platform.isIOS)
                      _AttachCircleButton(
                        icon: Icons.camera_alt_rounded,
                        label: ModStrings.aiAttachCamera,
                        color: const Color(0xFFFF7043),
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(_pickImage(ImageSource.camera));
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 18),
                Text(
                  ModStrings.aiQuickModeLabel,
                  style: Theme.of(sheetCtx).textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _AiQuickMode.values.map((m) {
                    final selected = _mode == m;
                    return ChoiceChip(
                      avatar: Icon(m.icon, size: 16),
                      label: Text(m.label),
                      selected: selected,
                      onSelected: (_) {
                        setState(() => _mode = m);
                        Navigator.of(sheetCtx).pop();
                      },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _openHistorySheet() async {
    var query = '';
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final q = query.toLowerCase();
            final filtered = q.isEmpty
                ? _conversations
                : _conversations.where((c) {
                    if (c.title.toLowerCase().contains(q)) return true;
                    return c.messages.any((m) => m.text.toLowerCase().contains(q));
                  }).toList();
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.78),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              ModStrings.aiChatHistory,
                              style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                            ),
                          ),
                          if (_conversations.isNotEmpty)
                            TextButton(
                              onPressed: () {
                                setState(() {
                                  _conversations = [];
                                  _activeId = null;
                                });
                                setSheetState(() {});
                                unawaited(_persistConversations());
                              },
                              child: Text(ModStrings.aiClearAllChats),
                            ),
                          FilledButton.tonalIcon(
                            onPressed: () {
                              _startNewChat();
                              Navigator.of(sheetCtx).pop();
                            },
                            icon: const Icon(Icons.add, size: 18),
                            label: Text(ModStrings.aiNewChat),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: TextField(
                        onChanged: (v) => setSheetState(() => query = v.trim()),
                        decoration: InputDecoration(
                          hintText: ModStrings.aiSearchHistoryHint,
                          prefixIcon: const Icon(Icons.search, size: 18),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    ListTile(
                      dense: true,
                      leading: Icon(Icons.data_usage_rounded, size: 18, color: Theme.of(ctx).colorScheme.primary),
                      title: Text(ModStrings.aiUsageTitle, style: const TextStyle(fontWeight: FontWeight.w600)),
                      trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                      onTap: () {
                        final kind = AiProviderKind.fromId(ref.read(persistenceProvider).getAiProvider());
                        Navigator.of(sheetCtx).pop();
                        unawaited(AiUsageCards.showSheet(context, kind));
                      },
                    ),
                    const Divider(height: 1),
                    if (filtered.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 16),
                        child: Text(
                          ModStrings.aiNoSavedChats,
                          style: TextStyle(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: filtered.length,
                          itemBuilder: (_, i) {
                            final conv = filtered[i];
                            final isActive = conv.id == _activeId;
                            return ListTile(
                              selected: isActive,
                              leading: const Icon(Icons.chat_bubble_outline_rounded, size: 18),
                              title: Text(
                                conv.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: IconButton(
                                icon: const Icon(Icons.delete_outline, size: 18),
                                tooltip: ModStrings.aiDeleteChat,
                                onPressed: () {
                                  setState(() {
                                    _conversations = _conversations.where((c) => c.id != conv.id).toList();
                                    if (_activeId == conv.id) {
                                      _activeId = _conversations.isNotEmpty ? _conversations.first.id : null;
                                    }
                                  });
                                  setSheetState(() {});
                                  unawaited(_persistConversations());
                                },
                              ),
                              onTap: () {
                                setState(() => _activeId = conv.id);
                                Navigator.of(sheetCtx).pop();
                                _scrollToBottom(force: true);
                              },
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildTopBar(BuildContext context, PersistenceService p, AiProviderKind kind) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colors = Theme.of(context).colorScheme;
    final activeModel = AiAssistantService.resolveModel(p, kind);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Row(
        children: [
          IconButton(
            onPressed: _openHistorySheet,
            tooltip: ModStrings.aiChatHistory,
            icon: const Icon(Icons.menu_rounded),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF12161D) : colors.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: isDark ? Colors.white.withValues(alpha: 0.12) : colors.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: kind.id,
                        isDense: true,
                        dropdownColor: isDark ? const Color(0xFF161B22) : colors.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(16),
                        elevation: 8,
                        icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
                        items: AiProviderKind.values
                            .map(
                              (k) => DropdownMenuItem(
                                value: k.id,
                                child: Text(
                                  k.label,
                                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (val) async {
                          if (val == null) return;
                          await p.setAiProvider(val);
                          if (mounted) setState(() {});
                        },
                      ),
                    ),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: Text(
                        activeModel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 10.5,
                          color: colors.primary.withValues(alpha: 0.85),
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: _startNewChat,
            tooltip: ModStrings.aiNewChat,
            icon: const Icon(Icons.edit_square, size: 20),
          ),
          PopupMenuButton<String>(
            tooltip: ModStrings.aiOpenSettings,
            icon: const Icon(Icons.more_vert_rounded, size: 20),
            onSelected: (value) {
              if (value == 'usage') {
                unawaited(AiUsageCards.showSheet(context, kind));
              } else if (value == 'export') {
                final conv = _activeConversation;
                if (conv != null && conv.messages.isNotEmpty) {
                  unawaited(_exportContent(_formatConversationExport(conv, markdown: true), conv.title));
                }
              } else if (value == 'settings') {
                _openAiSettings();
              }
            },
            itemBuilder: (_) => [
              if (_activeConversation != null && _activeConversation!.messages.isNotEmpty)
                PopupMenuItem(
                  value: 'export',
                  child: Row(
                    children: [
                      const Icon(Icons.ios_share_rounded, size: 18),
                      const SizedBox(width: 8),
                      Text(ModStrings.aiExportChat),
                    ],
                  ),
                ),
              PopupMenuItem(
                value: 'usage',
                child: Row(
                  children: [
                    const Icon(Icons.data_usage_rounded, size: 18),
                    const SizedBox(width: 8),
                    Text(ModStrings.aiUsageTitle),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'settings',
                child: Row(
                  children: [
                    const Icon(Icons.tune_rounded, size: 18),
                    const SizedBox(width: 8),
                    Text(ModStrings.aiOpenSettings),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context, bool configured) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final suggestions = <String>[
      ModStrings.aiSuggestExplain,
      ModStrings.aiSuggestTranslate,
      ModStrings.aiSuggestMessage,
      ModStrings.aiSuggestCode,
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const LinearGradient(
                  colors: [Color(0xFF00E5FF), Color(0xFF2979FF)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF00E5FF).withValues(alpha: 0.28),
                    blurRadius: 24,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: const Icon(Icons.auto_awesome, color: Colors.black, size: 32),
            ),
            const SizedBox(height: 18),
            Text(
              ModStrings.aiWhereToStart,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (!configured) ...[
              const SizedBox(height: 18),
              Container(
                constraints: const BoxConstraints(maxWidth: 420),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: isDark ? Colors.white.withValues(alpha: 0.05) : colors.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: colors.primary.withValues(alpha: 0.35)),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Icon(Icons.key_rounded, color: colors.primary, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ModStrings.aiSetupRequiredTitle,
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      ModStrings.aiSetupRequiredDesc,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      onPressed: _openAiSettings,
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: Text(ModStrings.aiOpenSettings),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 22),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: suggestions.map((label) {
                return ActionChip(
                  avatar: Icon(Icons.auto_awesome, size: 15, color: colors.primary),
                  label: Text(label),
                  onPressed: () {
                    _inputController.text = label;
                    unawaited(_sendPrompt(overrideText: label));
                  },
                );
              }).toList(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageItem(BuildContext context, int index, _AiChatMsg msg, bool isLast) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final maxBubbleWidth = (MediaQuery.of(context).size.width * 0.84).clamp(240.0, 680.0);

    if (msg.isUser) {
      return Align(
        alignment: AlignmentDirectional.centerEnd,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxBubbleWidth),
          child: Container(
            margin: const EdgeInsets.only(bottom: 14, left: 16, right: 4),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: isDark ? 0.18 : 0.14),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: colors.primary.withValues(alpha: 0.30),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (msg.attachmentName != null) ...[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.attach_file_rounded, size: 15, color: colors.primary),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          '${ModStrings.aiAttachedLabel} ${msg.attachmentName}',
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.primary, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                ],
                SelectableText(
                  msg.text,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
                const SizedBox(height: 2),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _loading ? null : () => unawaited(_editAndResend(index, msg.text)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      child: Icon(Icons.edit_outlined, size: 14, color: colors.onSurfaceVariant),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 18, left: 4, right: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 26,
                height: 26,
                margin: const EdgeInsets.only(top: 2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: msg.isError ? Colors.redAccent.withValues(alpha: 0.18) : colors.primary.withValues(alpha: 0.16),
                ),
                child: Icon(
                  msg.isError ? Icons.error_outline : Icons.auto_awesome,
                  size: 15,
                  color: msg.isError ? Colors.redAccent : colors.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (msg.text.isEmpty && _loading && isLast)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text(
                          _statusText ?? ModStrings.aiThinking,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: colors.primary,
                            fontStyle: FontStyle.italic,
                          ),
                        ),
                      )
                    else if (msg.text.isNotEmpty)
                      if (msg.isError)
                        SelectableText(
                          msg.text,
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            height: 1.5,
                            color: Colors.redAccent,
                          ),
                        )
                      else
                        AiRichMessage(
                          text: msg.text,
                          baseStyle: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.55),
                        )
                    else if (msg.proposal == null || msg.proposalResolved)
                      SelectableText(
                        ModStrings.aiEmptyReplyFallback,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          height: 1.5,
                          color: colors.onSurfaceVariant,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    if (msg.proposal != null && !msg.proposalResolved) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isDark ? Colors.white.withValues(alpha: 0.05) : colors.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: colors.primary.withValues(alpha: 0.45)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              ModStrings.aiConfirmAction,
                              style: TextStyle(color: colors.primary, fontSize: 12, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Text(msg.proposal!.summary, style: Theme.of(context).textTheme.bodySmall),
                            const SizedBox(height: 8),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                TextButton(
                                  onPressed: () {
                                    final cancelText = msg.proposal!.name == 'send_message'
                                        ? ModStrings.aiActionSendCancelled
                                        : ModStrings.aiActionCancelled;
                                    _resolveProposal(index, outcomeText: cancelText, isError: false);
                                  },
                                  child: Text(t.general.cancel),
                                ),
                                const SizedBox(width: 6),
                                FilledButton(
                                  onPressed: () => unawaited(_executeProposal(index, msg.proposal!)),
                                  child: Text(ModStrings.accept),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (msg.isError && msg.proposal != null && msg.proposalResolved) ...[
                      const SizedBox(height: 6),
                      TextButton.icon(
                        onPressed: () => unawaited(_executeProposal(index, msg.proposal!)),
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: Text(ModStrings.retry),
                      ),
                    ],
                    if (msg.text.isNotEmpty || (msg.proposal == null && !_loading)) ...[
                      const SizedBox(height: 4),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            iconSize: 16,
                            tooltip: ModStrings.aiCopy,
                            icon: Icon(Icons.copy_rounded, color: colors.onSurfaceVariant),
                            onPressed: () async {
                              await Clipboard.setData(ClipboardData(text: msg.text));
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(ModStrings.aiCopied), duration: const Duration(seconds: 1)),
                                );
                              }
                            },
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            iconSize: 16,
                            tooltip: ModStrings.aiExportChat,
                            icon: Icon(Icons.ios_share_rounded, color: colors.onSurfaceVariant),
                            onPressed: () => unawaited(_exportContent(msg.text, 'vesec_ai_reply')),
                          ),
                          if (isLast && index > 0)
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              iconSize: 16,
                              tooltip: ModStrings.aiRegenerate,
                              icon: Icon(Icons.refresh_rounded, color: colors.onSurfaceVariant),
                              onPressed: _loading
                                  ? null
                                  : () {
                                      final prev = _activeMessages[index - 1];
                                      if (prev.isUser) {
                                        unawaited(_sendPrompt(overrideText: prev.text, isRegenerate: true));
                                      }
                                    },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildComposer(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF0E1116) : colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(
            color: isDark ? Colors.white.withValues(alpha: 0.12) : colors.outlineVariant.withValues(alpha: 0.45),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.08),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_pendingAttachmentName != null || _mode != _AiQuickMode.standard)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (_pendingAttachmentName != null)
                      InputChip(
                        avatar: const Icon(Icons.attach_file_rounded, size: 15),
                        label: Text(_pendingAttachmentName!, overflow: TextOverflow.ellipsis),
                        onDeleted: () => setState(() {
                          _pendingAttachmentName = null;
                          _pendingAttachmentExcerpt = null;
                        }),
                      ),
                    if (_mode != _AiQuickMode.standard)
                      InputChip(
                        avatar: Icon(_mode.icon, size: 15, color: colors.primary),
                        label: Text(_mode.label),
                        onDeleted: () => setState(() => _mode = _AiQuickMode.standard),
                      ),
                  ],
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: ModStrings.aiAttachTitle,
                  onPressed: () => unawaited(_openAttachAndToolsSheet()),
                  icon: Icon(Icons.add_rounded, color: colors.onSurfaceVariant),
                ),
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    minLines: 1,
                    maxLines: 6,
                    keyboardType: TextInputType.multiline,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      hintText: _isListening ? 'جارٍ الاستماع (${_micLang.label})...' : ModStrings.aiComposerHint,
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _isListening
                      ? null
                      : () => setState(
                          () => _micLang = _micLang == TinyAsrOfflineLang.ar ? TinyAsrOfflineLang.en : TinyAsrOfflineLang.ar,
                        ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
                    child: Text(
                      _micLang == TinyAsrOfflineLang.ar ? 'ع' : 'EN',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: _isListening ? colors.primary : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: _isListening ? 'إيقاف الإملاء الصوتي' : 'إملاء صوتي محلي (TinyASR)',
                  onPressed: _isPreparingMic ? null : () => unawaited(_toggleMicDictation()),
                  icon: _isPreparingMic
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : AnimatedContainer(
                          duration: const Duration(milliseconds: 220),
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: _isListening ? colors.error.withValues(alpha: _micPulseOn ? 0.28 : 0.12) : Colors.transparent,
                          ),
                          child: Icon(
                            _isListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                            color: _isListening ? colors.error : colors.onSurfaceVariant,
                          ),
                        ),
                ),
                const SizedBox(width: 2),
                if (_loading)
                  IconButton.filled(
                    tooltip: ModStrings.aiStop,
                    style: IconButton.styleFrom(backgroundColor: colors.errorContainer, foregroundColor: colors.onErrorContainer),
                    icon: const Icon(Icons.stop_rounded, size: 20),
                    onPressed: _stopGeneration,
                  )
                else
                  IconButton.filled(
                    tooltip: t.sendTab.title,
                    icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                    onPressed: () => unawaited(_sendPrompt()),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = ref.read(persistenceProvider);
    final kind = AiProviderKind.fromId(p.getAiProvider());
    final configured = _isProviderConfigured(p, kind);
    final messages = _activeMessages;

    return SafeArea(
      child: Column(
        children: [
          _buildTopBar(context, p, kind),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: ClipRect(
              child: messages.isEmpty
                  ? _buildEmptyState(context, configured)
                  : ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                      itemCount: messages.length,
                      itemBuilder: (ctx, i) => _buildMessageItem(ctx, i, messages[i], i == messages.length - 1),
                    ),
            ),
          ),
          _buildComposer(context),
        ],
      ),
    );
  }
}

class _AttachCircleButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _AttachCircleButton({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 54,
              height: 54,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: color.withValues(alpha: 0.16),
                border: Border.all(color: color.withValues(alpha: 0.45)),
              ),
              child: Icon(icon, color: color, size: 25),
            ),
            const SizedBox(height: 6),
            Text(label, style: Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }
}
