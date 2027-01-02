import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/error_diagnostics.dart';
import 'package:localsend_app/util/images_to_pdf_helper.dart';
import 'package:localsend_app/util/mod_strings.dart';
import 'package:localsend_app/util/native/android_mod_channel.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/native/open_file.dart';
import 'package:localsend_app/util/native/open_folder.dart';
import 'package:localsend_app/util/native/windows_screen_recorder.dart';
import 'package:localsend_app/util/native/windows_screenshot_helper.dart';
import 'package:localsend_app/util/screenshot_helper.dart';
import 'package:localsend_app/util/vpn_detector_helper.dart';
import 'package:localsend_app/widget/dialogs/batch_rename_dialog.dart';
import 'package:localsend_app/widget/dialogs/batch_url_dialog.dart';
import 'package:localsend_app/widget/dialogs/bookmarks_dialog.dart';
import 'package:localsend_app/widget/dialogs/device_groups_dialog.dart';
import 'package:localsend_app/widget/dialogs/error_diagnostic_dialog.dart';
import 'package:localsend_app/widget/dialogs/favorites_qr_dialog.dart';
import 'package:localsend_app/widget/dialogs/hotspot_qr_dialog.dart';
import 'package:localsend_app/widget/dialogs/media_image_editor_dialog.dart';
import 'package:localsend_app/widget/dialogs/quick_connect_dialog.dart';
import 'package:localsend_app/widget/dialogs/scheduled_send_dialog.dart';
import 'package:localsend_app/widget/dialogs/scratchpad_dialog.dart';
import 'package:localsend_app/widget/dialogs/send_presets_dialog.dart';
import 'package:localsend_app/widget/dialogs/vcard_share_dialog.dart';
import 'package:localsend_app/widget/dialogs/video_trimmer_dialog.dart';
import 'package:localsend_app/widget/dialogs/windows_recording_dialog.dart';
import 'package:localsend_app/widget/quick_tip_banner.dart';
import 'package:localsend_isolates/model/file_type.dart' as ls_file_type;
import 'package:localsend_isolates/rust/api/model.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:localsend_isolates/util/rust.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Compact VeSec quick-action bar mounted inside the Send tab:
/// - VPN warning banner, Images-to-PDF merge, Extension count chips
/// - Last screenshot, Send presets, Batch URL Sender, Quick Connect, Batch Rename,
///   Schedule Send, Hotspot QR, Scratchpad, Camera Snap, vCard Share, Saved Links, Favorites QR
/// - Pinned Quick Files (up to 4), Device Groups manager, Pre-send Summary & ETA
class SendTabModBar extends StatefulWidget {
  const SendTabModBar({super.key});

  @override
  State<SendTabModBar> createState() => _SendTabModBarState();
}

class _SendTabModBarState extends State<SendTabModBar> with Refena {
  bool _vpnActive = false;
  bool _mergingPdf = false;
  bool _toolsExpanded = false;
  bool _capturingRegion = false;

  @override
  void initState() {
    super.initState();
    _toolsExpanded = ref.read(persistenceProvider).isQuickSendToolsExpanded();
    // ignore: discarded_futures
    VpnDetectorHelper.isVpnActive().then((active) {
      if (mounted && active) setState(() => _vpnActive = true);
    });
    if (Platform.isAndroid) {
      setFloatingCaptureResultHandler((path, type) {
        if (!mounted) return;
        // ignore: discarded_futures
        _handleFloatingCaptureResult(path, type);
      });
    }
    if (Platform.isWindows) {
      HardwareKeyboard.instance.addHandler(_handleWindowsRegionHotkey);
      WindowsScreenRecorder.instance.failure.addListener(_onRecorderFailure);
    }
  }

  void _onRecorderFailure() {
    final msg = WindowsScreenRecorder.instance.failure.value;
    if (msg == null || !mounted) return;
    unawaited(
      ErrorDiagnosticDialog.captureAndShow(
        context,
        feature: DiagnosticFeature.screenRecording,
        error: msg,
        rawLogs: WindowsScreenRecorder.instance.lastErrorLog,
        persistence: ref.read(persistenceProvider),
      ),
    );
  }

  String _formatElapsed(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = d.inHours;
    return h > 0 ? '${two(h)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}' : '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
  }

  void _showRecordingSavedActions(File file, String shortPath, {required bool offerShare}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text('تم حفظ الفيديو في: $shortPath'),
        duration: const Duration(seconds: 10),
        action: SnackBarAction(
          label: 'فتح المجلد',
          onPressed: () => unawaited(openFolder(folderPath: p.dirname(file.path), fileName: p.basename(file.path))),
        ),
      ),
    );
    if (offerShare) {
      unawaited(
        showDialog<void>(
          context: context,
          builder: (dialogCtx) => AlertDialog(
            title: const Text('تم حفظ التسجيل', textDirection: TextDirection.rtl),
            content: Text(shortPath, textDirection: TextDirection.ltr),
            actions: [
              TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: const Text('إغلاق')),
              TextButton(
                onPressed: () {
                  Navigator.of(dialogCtx).pop();
                  unawaited(openFolder(folderPath: p.dirname(file.path), fileName: p.basename(file.path)));
                },
                child: const Text('فتح المجلد'),
              ),
              FilledButton(
                onPressed: () async {
                  Navigator.of(dialogCtx).pop();
                  final cross = await CrossFileConverters.convertFile(file);
                  if (!mounted) return;
                  await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                },
                child: const Text('مشاركة عبر VeSec'),
              ),
            ],
          ),
        ),
      );
    }
  }

  @override
  void dispose() {
    if (Platform.isWindows) {
      HardwareKeyboard.instance.removeHandler(_handleWindowsRegionHotkey);
      WindowsScreenRecorder.instance.failure.removeListener(_onRecorderFailure);
    }
    super.dispose();
  }

  bool _handleWindowsRegionHotkey(KeyEvent event) {
    if (event is! KeyDownEvent || _capturingRegion) return false;
    final kb = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyS && kb.isControlPressed && kb.isShiftPressed && !kb.isAltPressed) {
      unawaited(_captureAndEditWindowsRegion());
      return true;
    }
    return false;
  }

  Future<void> _captureAndEditWindowsRegion() async {
    if (_capturingRegion) return;
    _capturingRegion = true;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 220));
      final shot = await WindowsScreenshotHelper.captureRegion();
      if (shot == null || !mounted) return;
      final edited = await MediaImageEditorDialog.open(context, shot);
      if (edited == null || !mounted) return;
      final cross = await CrossFileConverters.convertFile(edited);
      await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
      }
    } finally {
      _capturingRegion = false;
    }
  }

  Future<void> _editImageFromClipboard() async {
    final bytes = await Pasteboard.image;
    if (bytes == null || bytes.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.windowsClipboardEmpty)));
      }
      return;
    }
    final tempDir = await getTemporaryDirectory();
    final tempFile = File('${tempDir.path}${Platform.pathSeparator}vesec_clip_edit_${DateTime.now().millisecondsSinceEpoch}.png');
    await tempFile.writeAsBytes(bytes, flush: true);
    if (!mounted) return;
    final edited = await MediaImageEditorDialog.open(context, tempFile);
    if (edited == null || !mounted) return;
    final cross = await CrossFileConverters.convertFile(edited);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
    }
  }

  Future<void> _handleFloatingCaptureResult(String path, String type) async {
    final isContentUri = path.startsWith('content://');
    final file = File(path);
    if ((!isContentUri && !await file.exists()) || !mounted) return;
    if (type == 'video') {
      final sizeBytes = isContentUri ? 0 : await file.length();
      if (!mounted) return;
      final shortPath = VideoTrimmerDialog.formatShortPath(path);
      final subtitle = sizeBytes > 0 ? '$shortPath • ${sizeBytes.asReadableFileSize}' : shortPath;
      await showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        builder: (sheetCtx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'تم تسجيل الفيديو',
                  style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Text(
                    subtitle,
                    style: Theme.of(sheetCtx).textTheme.bodySmall?.copyWith(color: Colors.grey),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(height: 12),
                ListTile(
                  leading: const Icon(Icons.play_circle_outline_rounded, color: Color(0xFF00E5FF)),
                  title: const Text('فتح داخل VeSec'),
                  subtitle: const Text('معاينة أو قص الفيديو قبل الإرسال'),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    final result = await VideoTrimmerDialog.open(context, initialVideoFile: file);
                    if (result == null || !mounted) return;
                    await ref
                        .redux(selectedSendingFilesProvider)
                        .dispatchAsync(AddFilesAction(files: result.files, converter: CrossFileConverters.convertFile));
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result.message)));
                    }
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.open_in_new_rounded),
                  title: const Text('فتح بمشغّل خارجي'),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    if (!mounted) return;
                    await openFile(context, ls_file_type.FileType.video, path);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.send_rounded),
                  title: const Text('إرسال الفيديو الأصلي'),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    if (isContentUri) return;
                    final cross = await CrossFileConverters.convertFile(file);
                    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تمت إضافة الفيديو إلى قائمة الإرسال')));
                    }
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.check_circle_outline_rounded, color: Colors.green),
                  title: const Text('حفظ فقط'),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('تم حفظ الفيديو في: $shortPath')),
                      );
                    }
                  },
                ),
              ],
            ),
          ),
        ),
      );
      return;
    }
    final edited = await MediaImageEditorDialog.open(context, file);
    if (edited == null || !mounted) return;
    final cross = await CrossFileConverters.convertFile(edited);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
    }
  }

  void _toggleTools() {
    final next = !_toolsExpanded;
    setState(() => _toolsExpanded = next);
    // ignore: discarded_futures
    ref.read(persistenceProvider).setQuickSendToolsExpanded(next);
  }

  static const _imageExts = {'.jpg', '.jpeg', '.png', '.webp'};

  Future<void> _sendLastScreenshot() async {
    final shot = await ScreenshotHelper.findLastScreenshot();
    if (!mounted) return;
    if (shot == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.noScreenshotFound)));
      return;
    }
    final cross = await CrossFileConverters.convertFile(shot);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
  }

  Future<void> _mergeSelectedImagesToPdf(List files) async {
    setState(() => _mergingPdf = true);
    try {
      final imageFiles = <File>[];
      for (final f in files) {
        final fp = f.path as String?;
        if (fp != null && _imageExts.contains(p.extension(fp).toLowerCase())) {
          imageFiles.add(File(fp));
        }
      }
      final pdf = await ImagesToPdfHelper.mergeImagesToPdf(imageFiles);
      if (pdf != null && mounted) {
        final cross = await CrossFileConverters.convertFile(pdf);
        await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.pdfMergedReady)));
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.pdfMergeFailed)));
      }
    } finally {
      if (mounted) setState(() => _mergingPdf = false);
    }
  }

  String _formatEta(int bytes, int bps) {
    if (bps <= 0 || bytes <= 0) return '1s';
    final secs = (bytes / bps).ceil();
    if (secs < 60) return '${secs}s';
    final mins = secs ~/ 60;
    final rem = secs % 60;
    return '${mins}m ${rem}s';
  }

  Future<void> _openBatchUrls() async {
    final bundle = await BatchUrlDialog.open(context);
    if (bundle == null || !mounted) return;
    ref.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: bundle));
  }

  Future<void> _openScratchpad() async {
    final file = await ScratchpadDialog.open(context);
    if (file == null || !mounted) return;
    final cross = await CrossFileConverters.convertFile(file);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
  }

  Future<void> _snapCameraPhoto() async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      final picker = ImagePicker();
      final photo = await picker.pickImage(source: ImageSource.camera, imageQuality: 90);
      if (photo == null || !mounted) return;
      final cross = await CrossFileConverters.convertFile(File(photo.path));
      await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر فتح الكاميرا: $e')));
      }
    }
  }

  Future<void> _shareVcard() async {
    final file = await VcardShareDialog.open(context);
    if (file == null || !mounted) return;
    final cross = await CrossFileConverters.convertFile(file);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
  }

  Future<void> _pinNewFile() async {
    final persistence = ref.read(persistenceProvider);
    final result = await FilePicker.pickFiles();
    if (result == null || result.files.isEmpty) return;
    final filePath = result.files.first.path;
    if (filePath == null) return;
    final current = List<String>.from(persistence.getPinnedQuickFiles());
    if (current.contains(filePath)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('هذا الملف مثبّت بالفعل')));
      }
      return;
    }
    if (current.length >= 4) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('وصلت للحد الأقصى (4 ملفات مثبّتة)')));
      }
      return;
    }
    current.add(filePath);
    await persistence.setPinnedQuickFiles(current);
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تم تثبيت الملف: ${p.basename(filePath)}')));
    }
  }

  Future<void> _quickConnect() async {
    final persistence = ref.read(persistenceProvider);
    final res = await QuickConnectDialog.open(context, persistence);
    if (res == null || !mounted) return;
    final https = ref.read(settingsProvider).https;
    final payload = ref.read(deviceFullInfoProvider).toRegisterDto();
    try {
      final response = await ref
          .read(httpProvider)
          .discovery
          .register(
            protocol: https ? ProtocolType.https : ProtocolType.http,
            ip: res.ip,
            port: res.port,
            payload: payload,
          );
      final device = response.toDevice(res.ip, res.port, https);
      await ref.redux(nearbyDevicesProvider).dispatchAsync(RegisterDeviceAction(device));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تم الاتصال بالجهاز: ${device.alias}')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر الاتصال بـ ${res.ip}:${res.port} — تأكد من فتح VeSec والجدار الناري')),
        );
      }
    }
  }

  Future<void> _openFloatingCaptureSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  ModStrings.mediaCaptureSheetTitle,
                  style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                if (Platform.isAndroid) ...[
                  ListTile(
                    leading: const Icon(Icons.bubble_chart_outlined, color: Color(0xFF00E5FF)),
                    title: Text(ModStrings.startFloatingBubble),
                    onTap: () async {
                      Navigator.of(sheetCtx).pop();
                      final allowed = await canDrawOverlays();
                      if (!allowed) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.overlayPermissionNeeded)));
                        }
                        await requestOverlayPermission();
                        return;
                      }
                      final started = await startFloatingCaptureBubble();
                      if (mounted && started) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.floatingBubbleStarted)));
                      }
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.close_rounded, color: Colors.redAccent),
                    title: Text(ModStrings.stopFloatingBubble),
                    onTap: () async {
                      Navigator.of(sheetCtx).pop();
                      await stopFloatingCaptureBubble();
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.floatingBubbleStopped)));
                      }
                    },
                  ),
                  const Divider(height: 12),
                ],
                if (Platform.isWindows) ...[
                  ListTile(
                    leading: const Icon(Icons.screenshot_monitor_rounded, color: Color(0xFF00E5FF)),
                    title: Text(ModStrings.windowsCaptureFullScreen),
                    onTap: () async {
                      Navigator.of(sheetCtx).pop();
                      await Future<void>.delayed(const Duration(milliseconds: 280));
                      final shot = await WindowsScreenshotHelper.captureFullScreen();
                      if (shot == null || !mounted) return;
                      final edited = await MediaImageEditorDialog.open(context, shot);
                      if (edited == null || !mounted) return;
                      final cross = await CrossFileConverters.convertFile(edited);
                      await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
                      }
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.crop_rounded, color: Color(0xFF00E5FF)),
                    title: Text(ModStrings.windowsCaptureRegion),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(_captureAndEditWindowsRegion());
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.content_paste_go_rounded, color: Color(0xFF00E5FF)),
                    title: Text(ModStrings.windowsEditClipboardImage),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(_editImageFromClipboard());
                    },
                  ),
                  ValueListenableBuilder<bool>(
                    valueListenable: WindowsScreenRecorder.instance.isRecording,
                    builder: (_, recording, _) => ListTile(
                      leading: Icon(
                        recording ? Icons.stop_circle_rounded : Icons.videocam_rounded,
                        color: recording ? Colors.redAccent : const Color(0xFF00E5FF),
                      ),
                      title: Text(recording ? 'إيقاف تسجيل الشاشة' : 'تسجيل الشاشة (Windows)'),
                      subtitle: recording
                          ? ValueListenableBuilder<Duration>(
                              valueListenable: WindowsScreenRecorder.instance.elapsed,
                              builder: (_, d, _) => Text('● ${_formatElapsed(d)}  —  اضغط لحفظ الفيديو وإنهاء التسجيل'),
                            )
                          : const Text('إعدادات الصوت والدقة والإخفاء التلقائي'),
                      onTap: () async {
                        Navigator.of(sheetCtx).pop();
                        if (recording) {
                          final stopResult = await WindowsScreenRecorder.instance.stopRecording();
                          if (!mounted) return;
                          final file = stopResult.file;
                          if (file == null) {
                            await ErrorDiagnosticDialog.captureAndShow(
                              context,
                              feature: DiagnosticFeature.screenRecording,
                              error: stopResult.error ?? 'تعذر حفظ التسجيل',
                              rawLogs: WindowsScreenRecorder.instance.lastErrorLog,
                              persistence: ref.read(persistenceProvider),
                            );
                            return;
                          }
                          final shortPath = VideoTrimmerDialog.formatShortPath(file.path);
                          switch (stopResult.postAction) {
                            case WindowsRecPostAction.openVesec:
                              final trimRes = await VideoTrimmerDialog.open(context, initialVideoFile: file);
                              if (trimRes == null || !mounted) return;
                              await ref
                                  .redux(selectedSendingFilesProvider)
                                  .dispatchAsync(AddFilesAction(files: trimRes.files, converter: CrossFileConverters.convertFile));
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trimRes.message)));
                              }
                            case WindowsRecPostAction.openExternal:
                              await openFile(context, ls_file_type.FileType.video, file.path);
                              _showRecordingSavedActions(file, shortPath, offerShare: false);
                            case WindowsRecPostAction.saveOnly:
                              _showRecordingSavedActions(file, shortPath, offerShare: true);
                          }
                        } else {
                          final startResult = await WindowsRecordingDialog.open(context);
                          if (startResult == null || !mounted) return;
                          if (!startResult.started) {
                            await ErrorDiagnosticDialog.captureAndShow(
                              context,
                              feature: DiagnosticFeature.screenRecording,
                              error: startResult.error ?? 'تعذر بدء تسجيل الشاشة',
                              rawLogs: WindowsScreenRecorder.instance.lastErrorLog,
                              persistence: ref.read(persistenceProvider),
                            );
                          } else if (startResult.warning != null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(startResult.warning!)),
                            );
                          } else {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'بدأ تسجيل الشاشة (${WindowsScreenRecorder.instance.encoderDisplayName(startResult.encoder ?? "libx264")})',
                                ),
                              ),
                            );
                          }
                        }
                      },
                    ),
                  ),
                  const Divider(height: 12),
                ],
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(ModStrings.pickImageToEdit),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    final res = await FilePicker.pickFiles(type: FileType.image);
                    final path = res?.files.firstOrNull?.path;
                    if (path == null || !mounted) return;
                    final edited = await MediaImageEditorDialog.open(context, File(path));
                    if (edited == null || !mounted) return;
                    final cross = await CrossFileConverters.convertFile(edited);
                    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
                    }
                  },
                ),
                if (Platform.isAndroid || Platform.isIOS)
                  ListTile(
                    leading: const Icon(Icons.camera_alt_outlined),
                    title: Text(ModStrings.captureImageToEdit),
                    onTap: () async {
                      Navigator.of(sheetCtx).pop();
                      try {
                        final photo = await ImagePicker().pickImage(source: ImageSource.camera, imageQuality: 90);
                        if (photo == null || !mounted) return;
                        final edited = await MediaImageEditorDialog.open(context, File(photo.path));
                        if (edited == null || !mounted) return;
                        final cross = await CrossFileConverters.convertFile(edited);
                        await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.editorQueuedSuccess)));
                        }
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر فتح الكاميرا: $e')));
                        }
                      }
                    },
                  ),
                ListTile(
                  leading: const Icon(Icons.content_cut_rounded),
                  title: Text(ModStrings.trimVideoOption),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    final result = await VideoTrimmerDialog.open(context);
                    if (result == null || !mounted) return;
                    await ref
                        .redux(selectedSendingFilesProvider)
                        .dispatchAsync(AddFilesAction(files: result.files, converter: CrossFileConverters.convertFile));
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result.message)));
                    }
                  },
                ),
                if (Platform.isWindows) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
                    ),
                    child: Text(
                      ModStrings.overlayFallbackNote,
                      style: Theme.of(sheetCtx).textTheme.bodySmall?.copyWith(color: Colors.amber),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final persistence = ref.read(persistenceProvider);
    final favorites = context.watch(favoritesProvider);
    final selectedFiles = context.watch(selectedSendingFilesProvider);
    final pinned = persistence.getPinnedQuickFiles();
    final totalBytes = selectedFiles.fold<int>(0, (sum, f) => sum + f.size);
    final etaStr = _formatEta(totalBytes, persistence.getRecentAvgSpeedBps());
    final selectedImageCount = selectedFiles.where((f) => f.path != null && _imageExts.contains(p.extension(f.path!).toLowerCase())).length;

    final extCounts = <String, int>{};
    for (final f in selectedFiles) {
      final ext = p.extension(f.name).toLowerCase();
      if (ext.isNotEmpty) extCounts[ext] = (extCounts[ext] ?? 0) + 1;
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          QuickTipBanner(tipKey: 'send', message: ModStrings.tipSend),
          if (_vpnActive)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amber.withValues(alpha: 0.5)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.vpn_lock, size: 16, color: Colors.amber),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(ModStrings.vpnWarningTitle, style: const TextStyle(fontSize: 12, color: Colors.amber)),
                  ),
                ],
              ),
            ),
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  onTap: _toggleTools,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(
                      children: [
                        Icon(Icons.bolt_rounded, size: 18, color: Theme.of(context).colorScheme.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ModStrings.quickSendTools,
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        AnimatedRotation(
                          turns: _toolsExpanded ? 0.5 : 0.0,
                          duration: const Duration(milliseconds: 200),
                          child: const Icon(Icons.keyboard_arrow_down, size: 20),
                        ),
                      ],
                    ),
                  ),
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: _toolsExpanded
                      ? Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              ActionChip(
                                avatar: const Icon(Icons.screenshot_outlined, size: 16),
                                label: Text(ModStrings.sendLastScreenshot),
                                onPressed: _sendLastScreenshot,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.picture_in_picture_alt_rounded, size: 16),
                                label: Text(ModStrings.floatingCapture),
                                onPressed: _openFloatingCaptureSheet,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.tune, size: 16),
                                label: Text(ModStrings.sendPresets),
                                onPressed: () async => SendPresetsDialog.open(context, persistence),
                              ),
                              if (selectedImageCount >= 2)
                                ActionChip(
                                  avatar: _mergingPdf
                                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                      : const Icon(Icons.picture_as_pdf_outlined, size: 16),
                                  label: Text('${ModStrings.mergeAsPdf} ($selectedImageCount)'),
                                  onPressed: _mergingPdf ? null : () async => _mergeSelectedImagesToPdf(selectedFiles),
                                ),
                              if (Platform.isAndroid || Platform.isIOS)
                                ActionChip(
                                  avatar: const Icon(Icons.camera_alt_outlined, size: 16),
                                  label: Text(ModStrings.directCameraSnap),
                                  onPressed: _snapCameraPhoto,
                                ),
                              ActionChip(
                                avatar: const Icon(Icons.wifi_tethering, size: 16),
                                label: Text(ModStrings.createLocalNetwork),
                                onPressed: () async => HotspotQrDialog.open(context, persistence),
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.edit_note, size: 16),
                                label: Text(ModStrings.scratchpadTitle),
                                onPressed: _openScratchpad,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.contact_page_outlined, size: 16),
                                label: Text(ModStrings.shareVcard),
                                onPressed: _shareVcard,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.bookmarks_outlined, size: 16),
                                label: Text(ModStrings.savedLinks),
                                onPressed: () async => BookmarksDialog.open(context, persistence),
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.qr_code_2, size: 16),
                                label: Text(ModStrings.favoritesQrTitle),
                                onPressed: () async => FavoritesQrDialog.open(context, favorites),
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.link, size: 16),
                                label: Text(ModStrings.batchUrlSender),
                                onPressed: _openBatchUrls,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.lan_outlined, size: 16),
                                label: Text(ModStrings.quickConnect),
                                onPressed: _quickConnect,
                              ),
                              ActionChip(
                                avatar: const Icon(Icons.schedule_send_outlined, size: 16),
                                label: Text(ModStrings.scheduleSend),
                                onPressed: () async => ScheduledSendDialog.open(context),
                              ),
                              if (selectedFiles.length > 1)
                                ActionChip(
                                  avatar: const Icon(Icons.drive_file_rename_outline, size: 16),
                                  label: Text(ModStrings.batchRename),
                                  onPressed: () async {
                                    final prefix = await BatchRenameDialog.open(context, selectedFiles);
                                    if (prefix != null && context.mounted) {
                                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ModStrings.renameApplied)));
                                    }
                                  },
                                ),
                              ActionChip(
                                avatar: const Icon(Icons.group_outlined, size: 16),
                                label: Text(ModStrings.deviceGroups),
                                onPressed: () async {
                                  await DeviceGroupsDialog.open(context, persistence: persistence, favorites: favorites);
                                },
                              ),
                              if (pinned.length < 4)
                                ActionChip(
                                  avatar: const Icon(Icons.push_pin_outlined, size: 16),
                                  label: Text(ModStrings.pinFile),
                                  onPressed: _pinNewFile,
                                ),
                            ],
                          ),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ],
            ),
          ),
          if (pinned.isNotEmpty) ...[
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: pinned.map((filePath) {
                  return Padding(
                    padding: const EdgeInsetsDirectional.only(end: 6),
                    child: InputChip(
                      avatar: const Icon(Icons.push_pin, size: 14),
                      label: Text(p.basename(filePath), maxLines: 1, overflow: TextOverflow.ellipsis),
                      onPressed: () async {
                        final f = File(filePath);
                        if (await f.exists()) {
                          final cross = await CrossFileConverters.convertFile(f);
                          await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [cross], converter: (x) async => x));
                        } else if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('الملف المثبّت غير موجود: ${p.basename(filePath)}')),
                          );
                        }
                      },
                      onDeleted: () async {
                        final updated = List<String>.from(pinned)..remove(filePath);
                        await persistence.setPinnedQuickFiles(updated);
                        if (mounted) setState(() {});
                      },
                    ),
                  );
                }).toList(),
              ),
            ),
          ],
          if (selectedFiles.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              ModStrings.preSendSummary(selectedFiles.length, totalBytes.asReadableFileSize, etaStr),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
            if (extCounts.length > 1) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: extCounts.entries.map((entry) {
                  return Chip(
                    label: Text('${entry.key} (${entry.value})', style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                    onDeleted: () {
                      final indicesToRemove = <int>[];
                      for (var i = selectedFiles.length - 1; i >= 0; i--) {
                        if (p.extension(selectedFiles[i].name).toLowerCase() == entry.key) {
                          indicesToRemove.add(i);
                        }
                      }
                      for (final idx in indicesToRemove) {
                        ref.redux(selectedSendingFilesProvider).dispatch(RemoveSelectedFileAction(idx));
                      }
                    },
                  );
                }).toList(),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
