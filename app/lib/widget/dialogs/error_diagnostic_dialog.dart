import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/ai_assistant_service.dart';
import 'package:localsend_app/util/error_diagnostics.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Reusable Arabic-first RTL error diagnostic dialog with offline rule matching,
/// on-demand Gemini BYOK AI diagnosis (never automatic), strictly whitelisted
/// safe fix button, and redacted debug report copy. Zero haptic feedback.
class ErrorDiagnosticDialog extends StatefulWidget {
  final ErrorDiagnosticSnapshot snapshot;
  final OfflineErrorMatch? match;
  final PersistenceService? persistence;
  final Future<void> Function()? onRetryOperation;
  final Future<void> Function()? onRetryWithoutAudio;

  const ErrorDiagnosticDialog({
    required this.snapshot,
    this.match,
    this.persistence,
    this.onRetryOperation,
    this.onRetryWithoutAudio,
    super.key,
  });

  static Future<void> show(
    BuildContext context, {
    required ErrorDiagnosticSnapshot snapshot,
    OfflineErrorMatch? match,
    PersistenceService? persistence,
    Future<void> Function()? onRetryOperation,
    Future<void> Function()? onRetryWithoutAudio,
  }) async {
    final resolvedMatch = match ?? OfflineErrorMatcher.match(snapshot);
    await showDialog<void>(
      context: context,
      builder: (_) => ErrorDiagnosticDialog(
        snapshot: snapshot,
        match: resolvedMatch,
        persistence: persistence,
        onRetryOperation: onRetryOperation,
        onRetryWithoutAudio: onRetryWithoutAudio,
      ),
    );
  }

  /// Convenience helper that captures a redacted [ErrorDiagnosticSnapshot] and opens the dialog.
  static Future<void> captureAndShow(
    BuildContext context, {
    required DiagnosticFeature feature,
    required Object error,
    String? rawLogs,
    StackTrace? stackTrace,
    Map<String, String> extraState = const {},
    PersistenceService? persistence,
    Future<void> Function()? onRetryOperation,
    Future<void> Function()? onRetryWithoutAudio,
  }) async {
    final snapshot = await ErrorDiagnosticSnapshot.capture(
      feature: feature,
      error: error,
      rawLogs: rawLogs,
      stackTrace: stackTrace,
      extraState: extraState,
    );
    if (!context.mounted) return;
    await show(
      context,
      snapshot: snapshot,
      persistence: persistence,
      onRetryOperation: onRetryOperation,
      onRetryWithoutAudio: onRetryWithoutAudio,
    );
  }

  @override
  State<ErrorDiagnosticDialog> createState() => _ErrorDiagnosticDialogState();
}

class _ErrorDiagnosticDialogState extends State<ErrorDiagnosticDialog> {
  AiRequestHandle? _aiHandle;
  AiDiagnosticResult? _aiResult;
  String? _aiError;
  bool _aiLoading = false;

  @override
  void dispose() {
    _aiHandle?.cancel();
    super.dispose();
  }

  PersistenceService? _resolvePersistence() {
    if (widget.persistence != null) return widget.persistence;
    try {
      return context.ref.read(persistenceProvider);
    } catch (_) {
      return null;
    }
  }

  void _cancelAiDiagnosis() {
    _aiHandle?.cancel();
    _aiHandle = null;
    if (mounted) {
      setState(() {
        _aiLoading = false;
        _aiError = null;
      });
    }
  }

  Future<void> _runAiDiagnosis() async {
    if (_aiLoading) return;
    final persistence = _resolvePersistence();
    if (persistence == null || !AiAssistantService.hasGeminiApiKey(persistence)) {
      if (!mounted) return;
      setState(() {
        _aiError = 'لم يتم إعداد مفتاح Gemini API بعد. افتح تبويب الإعدادات ← مساعد الذكاء الاصطناعي لإضافة مفتاحك.';
      });
      return;
    }

    final handle = AiRequestHandle();
    _aiHandle = handle;
    final langCode = Localizations.maybeLocaleOf(context)?.languageCode ?? 'ar';

    setState(() {
      _aiLoading = true;
      _aiError = null;
    });

    try {
      final result = await AiAssistantService.diagnoseErrorWithGemini(
        persistence: persistence,
        snapshot: widget.snapshot,
        languageCode: langCode,
        handle: handle,
      );
      if (!mounted || handle.isCancelled) return;
      setState(() {
        _aiResult = result;
        _aiLoading = false;
      });
    } catch (e) {
      if (!mounted || handle.isCancelled) return;
      final msg = e.toString().replaceFirst('Bad state: ', '').trim();
      setState(() {
        _aiLoading = false;
        _aiError = msg == 'MISSING_GEMINI_KEY'
            ? 'لم يتم إعداد مفتاح Gemini API بعد. افتح تبويب الإعدادات ← مساعد الذكاء الاصطناعي لإضافة مفتاحك.'
            : 'تعذر إكمال التشخيص بالذكاء الاصطناعي: $msg';
      });
    } finally {
      if (identical(_aiHandle, handle)) {
        _aiHandle = null;
      }
    }
  }

  String _buildCopyReport() {
    final base = widget.snapshot.toRedactedReport();
    final ai = _aiResult;
    if (ai == null) return base;
    return '$base\n${ai.toReportSection()}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final match = widget.match;
    final aiResult = _aiResult;
    final fix = aiResult?.suggestedFix ?? match?.suggestedFix;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Row(
          children: [
            Icon(Icons.error_outline_rounded, color: colors.error, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                match?.titleAr ?? 'حدث خطأ غير متوقع',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  match?.explanationAr ??
                      'لم يتعرف الفحص المحلي على سبب الخطأ بدقة. يمكنك نسخ التقرير المُنَقّى أو استخدام التشخيص بالذكاء الاصطناعي عند الطلب.',
                  style: const TextStyle(fontSize: 13.5, height: 1.5),
                ),
                if (match != null) ...[
                  const SizedBox(height: 6),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: Text(
                      match.explanationEn,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.45)),
                  ),
                  child: Directionality(
                    textDirection: TextDirection.ltr,
                    child: SelectableText(
                      widget.snapshot.errorMessage,
                      maxLines: 5,
                      style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
                    ),
                  ),
                ),
                if (_aiLoading) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: colors.primaryContainer.withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: colors.primary.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Text(
                            'جاري تحليل التقرير المُنَقّى عبر Gemini...',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                        TextButton(
                          onPressed: _cancelAiDiagnosis,
                          child: const Text('إلغاء'),
                        ),
                      ],
                    ),
                  ),
                ],
                if (_aiError != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: colors.errorContainer.withValues(alpha: 0.28),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: colors.error.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline_rounded, size: 16, color: colors.error),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _aiError!,
                            style: TextStyle(fontSize: 12, height: 1.4, color: colors.onSurface),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (aiResult != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colors.primaryContainer.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: colors.primary.withValues(alpha: 0.4)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.auto_awesome_rounded, size: 16, color: colors.primary),
                            const SizedBox(width: 6),
                            Text(
                              'تشخيص بمساعدة الذكاء الاصطناعي (Gemini)',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: colors.primary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        SelectableText(
                          aiResult.reason,
                          style: const TextStyle(fontSize: 13, height: 1.45),
                        ),
                        if (aiResult.steps.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          for (var i = 0; i < aiResult.steps.length; i++)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 3),
                              child: Text(
                                '${i + 1}. ${aiResult.steps[i]}',
                                style: const TextStyle(fontSize: 12.5, height: 1.4),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  'ملاحظة: التقرير يخفي أسماء المستخدمين وعناوين IP المحلية ومفاتيح API تلقائياً.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11, color: colors.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _aiHandle?.cancel();
              Navigator.of(context).pop();
            },
            child: const Text('إغلاق'),
          ),
          TextButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('نسخ تقرير المشكلة'),
            onPressed: () async {
              final report = _buildCopyReport();
              await Clipboard.setData(ClipboardData(text: report));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('تم نسخ تقرير المشكلة المُنَقّى.')),
              );
            },
          ),
          if (!_aiLoading && aiResult == null)
            TextButton.icon(
              icon: const Icon(Icons.auto_awesome_rounded, size: 16),
              label: const Text('تشخيص بالذكاء الاصطناعي'),
              onPressed: () => unawaited(_runAiDiagnosis()),
            ),
          if (fix != null)
            FilledButton.icon(
              icon: const Icon(Icons.build_rounded, size: 16),
              label: Text('تطبيق الحل المقترح: ${fix.labelAr}'),
              onPressed: () async {
                Navigator.of(context).pop();
                final res = await SafeFixDispatcher.execute(
                  fix,
                  context: context,
                  onRetryOperation: widget.onRetryOperation,
                  onRetryWithoutAudio: widget.onRetryWithoutAudio,
                );
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(res.messageAr)),
                );
              },
            ),
        ],
      ),
    );
  }
}
