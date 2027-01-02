import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/util/error_diagnostics.dart';

/// Reusable Arabic-first RTL error diagnostic dialog with offline rule matching,
/// whitelisted safe fix button, redacted debug report copy, and an optional hook
/// for on-demand AI diagnosis. Zero haptic feedback.
class ErrorDiagnosticDialog extends StatelessWidget {
  final ErrorDiagnosticSnapshot snapshot;
  final OfflineErrorMatch? match;
  final Future<void> Function()? onRetryOperation;
  final Future<void> Function()? onRetryWithoutAudio;
  final Future<void> Function(ErrorDiagnosticSnapshot snapshot)? onDiagnoseWithAi;

  const ErrorDiagnosticDialog({
    required this.snapshot,
    this.match,
    this.onRetryOperation,
    this.onRetryWithoutAudio,
    this.onDiagnoseWithAi,
    super.key,
  });

  static Future<void> show(
    BuildContext context, {
    required ErrorDiagnosticSnapshot snapshot,
    OfflineErrorMatch? match,
    Future<void> Function()? onRetryOperation,
    Future<void> Function()? onRetryWithoutAudio,
    Future<void> Function(ErrorDiagnosticSnapshot snapshot)? onDiagnoseWithAi,
  }) async {
    final resolvedMatch = match ?? OfflineErrorMatcher.match(snapshot);
    await showDialog<void>(
      context: context,
      builder: (_) => ErrorDiagnosticDialog(
        snapshot: snapshot,
        match: resolvedMatch,
        onRetryOperation: onRetryOperation,
        onRetryWithoutAudio: onRetryWithoutAudio,
        onDiagnoseWithAi: onDiagnoseWithAi,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final fix = match?.suggestedFix;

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
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  match?.explanationAr ??
                      'لم يتعرف الفحص المحلي على سبب الخطأ بدقة. يمكنك نسخ التقرير المُنَقّى أو استخدام التشخيص بالذكاء الاصطناعي.',
                  style: const TextStyle(fontSize: 13.5, height: 1.5),
                ),
                if (match != null) ...[
                  const SizedBox(height: 6),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: Text(
                      match!.explanationEn,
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
                      snapshot.errorMessage,
                      maxLines: 5,
                      style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
                    ),
                  ),
                ),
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
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('إغلاق'),
          ),
          TextButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('نسخ تقرير المشكلة'),
            onPressed: () async {
              final report = snapshot.toRedactedReport();
              await Clipboard.setData(ClipboardData(text: report));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('تم نسخ تقرير المشكلة المُنَقّى.')),
              );
            },
          ),
          if (onDiagnoseWithAi != null)
            TextButton.icon(
              icon: const Icon(Icons.auto_awesome_rounded, size: 16),
              label: const Text('تشخيص بالذكاء الاصطناعي'),
              onPressed: () {
                Navigator.of(context).pop();
                unawaited(onDiagnoseWithAi!(snapshot));
              },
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
                  onRetryOperation: onRetryOperation,
                  onRetryWithoutAudio: onRetryWithoutAudio,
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
