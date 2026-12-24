// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:file_picker/file_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path/path.dart' as p;
import '../../../aip/aip_image_limit.dart';
import '../../../l10n/app_localizations.dart';
import '../../../utils/file_import_helper.dart';
import '../../../utils/image_compressor.dart';
import '../../../utils/platform_utils.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../core/models/chat_input_data.dart';
import '../../../core/models/image_edit_document.dart';
import '../../../core/utils/multimodal_input_utils.dart';
import '../../chat/pages/image_editor_page.dart';
import '../widgets/chat_input_bar.dart';

/// 文件选取和上传服务
///
/// 负责处理：
/// - 图片选择 (相册/相机)
/// - 文件选择
/// - 桌面拖放处理
/// - 文件复制到应用目录
class FileUploadService {
  FileUploadService({
    required this.getContext,
    required this.mediaController,
    required this.isImageCropperEnabled,
    required this.getImageCompressConfig,
    this.hasWorkspace,
    this.onNotice,
    this.onCameraLaunch,
    this.onCameraReturn,
  });

  /// 仅测试：在桌面上跑用例时当作 Android（找回丢失的拍照数据只有 Android 有）。
  @visibleForTesting
  static bool debugAssumeAndroid = false;

  /// AI Pilot（0.2.4）：打开系统相机之前 / 从相机回来之后（记下、清掉“拍照时在哪个对话”）。
  final Future<void> Function()? onCameraLaunch;
  final Future<void> Function()? onCameraReturn;

  /// AI Pilot：给用户的一句提示（图片到上限等）。不传时用应用的提示条；测试里用它收集提示。
  final void Function(String message)? onNotice;

  /// 媒体控制器，用于添加图片和文件到输入栏
  final ChatInputBarController mediaController;

  /// Context provider callback to avoid storing stale context
  final BuildContext Function() getContext;
  final bool Function() isImageCropperEnabled;
  final ImageCompressConfig Function() getImageCompressConfig;
  final bool Function()? hasWorkspace;

  static const supportedExtensions = [
    'png',
    'jpg',
    'jpeg',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
    'mp4',
    'avi',
    'mkv',
    'mov',
    'flv',
    'wmv',
    'mpeg',
    'mpg',
    'webm',
    '3gp',
    '3gpp',
    'wav',
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'oga',
    'opus',
    'aiff',
    'aif',
    'pcm',
    'pcm16',
    'txt',
    'md',
    'json',
    'js',
    'pdf',
    'docx',
    'html',
    'xml',
    'py',
    'java',
    'kt',
    'dart',
    'ts',
    'tsx',
    'markdown',
    'mdx',
    'yml',
    'yaml',
  ];

  /// 复制选中的文件到应用上传目录
  ///
  /// [files] 要复制的文件列表
  /// 返回复制后的文件路径列表
  Future<List<String>> copyPickedFiles(List<XFile> files) async {
    final saved = await _copyPickedFilesKeepingSlots(files);
    return saved.whereType<String>().toList(growable: false);
  }

  Future<List<String?>> _copyPickedFilesKeepingSlots(
    List<XFile> files, {
    ChatInputBarController? target,
  }) async {
    final dir = await (target ?? mediaController.capture()).uploadDirectory();
    final out = <String?>[];
    final context = getContext();
    if (!context.mounted) return out;
    final compressConfig = getImageCompressConfig();
    for (final f in files) {
      final sourceName = f.name.isNotEmpty ? f.name : f.path;
      final savedPath = isImageExtension(sourceName) && f.path.isNotEmpty
          ? (await ImageCompressor.compressToUploadDir(
              f.path,
              dir,
              compressConfig,
            ))?.path
          : await FileImportHelper.copyXFile(f, dir);
      out.add(savedPath);
    }
    return out;
  }

  /// AI Pilot：一条消息最多 [AipImageLimit.maxPerMessage] 张图。按输入栏里已有的张数
  /// 收下这次选的前几张，超出的不要，并提示一次。
  List<XFile> _withinImageLimit(List<XFile> files) {
    final picked = [
      for (final file in files)
        if (file.path.isNotEmpty) file,
    ];
    final keep = AipImageLimit.accepted(
      mediaController.draftImageCount,
      picked.length,
    );
    if (keep >= picked.length) return picked;
    _showImageLimitTip(
      keep == 0
          ? AipImageLimit.fullMessage
          : AipImageLimit.trimmedMessage(keep),
    );
    return picked.sublist(0, keep);
  }

  void _showImageLimitTip(String message) {
    if (onNotice case final notice?) {
      notice(message);
      return;
    }
    final context = getContext();
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: message,
      type: NotificationType.warning,
      duration: const Duration(seconds: 3),
    );
  }

  /// AI Pilot：让相册用 Android 自带的照片选择器（点一下勾一张，可连选多张，自带张数上限）。
  /// 插件默认用的是系统“文件”界面：点一下就直接返回一张，要长按才能多选——
  /// 这就是之前“相册只能选一张”的原因。
  static void useSystemPhotoPicker() {
    final picker = ImagePickerPlatform.instance;
    if (picker is ImagePickerAndroid) picker.useAndroidPhotoPicker = true;
  }

  void _enqueuePickedImages(
    Iterable<XFile> files,
    ChatInputBarController target,
  ) {
    final paths = [
      for (final file in _withinImageLimit(files.toList())) file.path,
    ];
    if (paths.isEmpty) return;
    target.enqueueImages(paths, getImageCompressConfig());
  }

  /// 从相册选取图片
  Future<void> onPickPhotos() async {
    if (mediaController.restoringDraft) return;
    final target = mediaController.capture();
    try {
      // On desktop, fall back to FilePicker as image_picker is not supported.
      if (PlatformUtils.isDesktopTarget) {
        final res = await FilePicker.platform.pickFiles(
          allowMultiple: true,
          withData: false,
          type: FileType.custom,
          allowedExtensions: const [
            'png',
            'jpg',
            'jpeg',
            'gif',
            'webp',
            'bmp',
            'heic',
            'heif',
          ],
        );
        if (res == null || res.files.isEmpty) return;
        final toCopy = <XFile>[];
        for (final f in res.files) {
          if (f.path != null && f.path!.isNotEmpty) {
            toCopy.add(XFile(f.path!));
          }
        }
        _enqueuePickedImages(toCopy, target);
        return;
      }

      // AI Pilot：相册多选，张数上限 = 这条消息还剩的位置
      final left = AipImageLimit.slotsLeft(mediaController.draftImageCount);
      if (left == 0) {
        _showImageLimitTip(AipImageLimit.fullMessage);
        return;
      }
      useSystemPhotoPicker();
      final picker = ImagePicker();
      // 插件规定多选的上限不能小于 2：只剩一个位置时按单张选
      final files = left == 1
          ? [
              if (await picker.pickImage(source: ImageSource.gallery)
                  case final one?)
                one,
            ]
          : await picker.pickMultiImage(limit: left);
      await _addCameraOrGalleryImages(files, target);
    } catch (_) {}
  }

  /// 从相机拍照
  ///
  /// [context] 用于显示权限提示和错误消息
  Future<void> onPickCamera(BuildContext context) async {
    if (mediaController.restoringDraft) return;
    final target = mediaController.capture();
    try {
      // AI Pilot：图片已到上限就不用打开相机了
      if (AipImageLimit.slotsLeft(mediaController.draftImageCount) == 0) {
        _showImageLimitTip(AipImageLimit.fullMessage);
        return;
      }
      // Android delegates capture to the system camera, without CAMERA permission.
      if (Platform.isIOS) {
        var status = await Permission.camera.status;
        // Request if not determined; otherwise guide user
        if (status.isDenied || status.isRestricted) {
          status = await Permission.camera.request();
        }
        if (!status.isGranted) {
          if (!context.mounted) return;
          final l10n = AppLocalizations.of(context)!;
          showAppSnackBar(
            context,
            message: l10n.cameraPermissionDeniedMessage,
            type: NotificationType.error,
            duration: const Duration(seconds: 4),
            actionLabel: l10n.openSystemSettings,
            onAction: () {
              try {
                openAppSettings();
              } catch (_) {}
            },
          );
          return;
        }
      }
      final picker = ImagePicker();
      final XFile? file;
      final launch = onCameraLaunch, back = onCameraReturn;
      try {
        if (launch != null) await launch();
        file = await picker.pickImage(source: ImageSource.camera);
      } finally {
        if (back != null) await back();
      }
      if (file == null || !context.mounted) return;
      await _addCameraOrGalleryImages([file], target);
    } catch (e) {
      try {
        if (!context.mounted) return;
        showAppSnackBar(
          context,
          message: cameraFailureMessage(e),
          type: NotificationType.error,
          duration: const Duration(seconds: 4),
        );
      } catch (_) {}
    }
  }

  /// AI Pilot（0.2.4）：拍照失败时说清楚是哪一种，不再一律说“图片加载失败”。
  @visibleForTesting
  static String cameraFailureMessage(Object error) {
    final code = error is PlatformException ? error.code : '';
    if (code == 'no_available_camera') {
      return '手机上没有可用的相机应用，请先在系统设置里启用相机';
    }
    if (code == 'camera_access_denied' || code.contains('permission')) {
      return '相机权限被关闭了，请在系统设置里允许“相机”后再试';
    }
    return '拍照没有成功，请再试一次';
  }

  /// AI Pilot（0.2.4）：拍照时系统相机在前台，手机内存紧时会把我们的进程杀掉；
  /// 回来时应用是重新启动的，拍好的照片只能从 image_picker 的“丢失数据”里取回。
  /// 启动后调一次：没有丢失的数据返回 null；放到哪个对话由调用方决定（见 [addRecoveredImages]）。
  Future<({List<XFile> files, bool failed})?> retrieveLostCapture() async {
    if (!Platform.isAndroid && !debugAssumeAndroid) return null;
    try {
      final lost = await ImagePicker().retrieveLostData();
      if (lost.isEmpty) return null;
      return (
        files: lost.files ?? const <XFile>[],
        failed: lost.exception != null,
      );
    } catch (_) {
      return null;
    }
  }

  /// 找回的照片该回哪个对话：拍照前记下了对话、记下的时间不太久、那个对话还在 → 它的 id；
  /// 否则 null（调用方要问用户，不能悄悄放进当前对话）。
  static String? lostCaptureConversation({
    required ({String conversationId, DateTime at})? pending,
    required bool Function(String conversationId) exists,
    DateTime? now,
  }) {
    if (pending == null) return null;
    final age = (now ?? DateTime.now()).difference(pending.at);
    if (age.isNegative || age > const Duration(hours: 12)) return null;
    return exists(pending.conversationId) ? pending.conversationId : null;
  }

  /// 把找回的照片放进当前输入框（照常走张数上限）。放进去了返回 true。
  bool addRecoveredImages(List<XFile> files) {
    if (files.isEmpty) return false;
    final target = mediaController.capture();
    if (!target.isValid) return false;
    _enqueuePickedImages(files, target);
    return true;
  }

  Future<void> _addCameraOrGalleryImages(
    List<XFile> files,
    ChatInputBarController target,
  ) async {
    if (files.isEmpty || !target.isValid) return;
    // AI Pilot：系统没有照片选择器时会退回“文件”界面，那里不管张数上限，这里再收一次
    files = _withinImageLimit(files);
    if (files.isEmpty) return;
    if (!PlatformUtils.isMobileTarget || !isImageCropperEnabled()) {
      _enqueuePickedImages(files, target);
      return;
    }
    final context = getContext();
    if (!context.mounted) return;
    final selected = {
      for (final (id, file) in files.indexed)
        if (file.path.isNotEmpty) id: EditorImage(id: id, path: file.path),
    };
    if (selected.isEmpty) return;
    var edits = <int, ImageEditDocument>{};
    final confirmed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ImageEditorPage(
          images: selected.values.toList(),
          startInCropMode: true,
          onRetry: (id) async => selected[id],
          onRemove: selected.remove,
          onSave: (documents) async {
            edits = documents;
          },
        ),
      ),
    );
    if (confirmed != true || selected.isEmpty || !target.isValid) return;
    target.enqueueImages(
      [for (final image in selected.values) image.path],
      getImageCompressConfig(),
      editsByIndex: {
        for (final (index, image) in selected.values.indexed)
          if (edits[image.id] case final document?) index: document,
      },
    );
  }

  /// 根据文件扩展名推断 MIME 类型
  String inferMimeByExtension(String name) {
    final mediaMime = inferMediaMimeFromSource(name);
    if (mediaMime.isNotEmpty) return mediaMime;
    final lower = name.toLowerCase();
    // Documents / text
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.doc')) return 'application/msword';
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.js')) return 'application/javascript';
    if (lower.endsWith('.txt') || lower.endsWith('.md')) return 'text/plain';
    return supportedExtensions.contains(
          p.extension(lower).replaceFirst('.', ''),
        )
        ? 'text/plain'
        : 'application/octet-stream';
  }

  /// 判断文件是否为图片（根据扩展名）
  bool isImageExtension(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.heif');
  }

  /// 选取文件（图片、视频、文档等）
  Future<void> onPickFiles() async {
    if (mediaController.restoringDraft) return;
    final target = mediaController.capture();
    try {
      final anyFile = hasWorkspace?.call() ?? false;
      final res = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: false,
        type: anyFile ? FileType.any : FileType.custom,
        allowedExtensions: anyFile ? null : supportedExtensions,
      );
      if (res == null || res.files.isEmpty) return;
      final docs = <DocumentAttachment>[];
      final images = <XFile>[];
      final documents = <XFile>[];
      for (final f in res.files) {
        final path = f.path;
        if (path != null && path.isNotEmpty) {
          final file = XFile(path);
          if (isImageExtension(f.name)) {
            images.add(file);
          } else {
            documents.add(file);
          }
        }
      }
      if (images.isEmpty && documents.isEmpty) return;
      _enqueuePickedImages(images, target);

      final saved = await _copyPickedFilesKeepingSlots(
        documents,
        target: target,
      );
      for (final savedPath in saved) {
        if (savedPath == null) continue;
        final savedName = p.basename(savedPath);
        final mime = inferMimeByExtension(savedName);
        docs.add(
          DocumentAttachment(path: savedPath, fileName: savedName, mime: mime),
        );
      }
      if (docs.isNotEmpty) {
        target.addFiles(docs);
      }
    } catch (_) {}
  }

  /// 处理桌面端拖放的文件 (macOS/Windows/Linux)
  Future<void> onFilesDroppedDesktop(List<XFile> files) async {
    if (mediaController.restoringDraft) return;
    final target = mediaController.capture();
    if (files.isEmpty) return;
    try {
      final docs = <DocumentAttachment>[];
      final images = <XFile>[];
      final documents = <XFile>[];
      for (final f in files) {
        final name = (f.name.isNotEmpty
            ? f.name
            : (f.path.split(Platform.pathSeparator).last));
        if (isImageExtension(name)) {
          images.add(f);
        } else {
          documents.add(f);
        }
      }
      _enqueuePickedImages(images, target);

      final saved = await _copyPickedFilesKeepingSlots(
        documents,
        target: target,
      );
      for (final savedPath in saved) {
        if (savedPath == null) continue;
        final savedName = p.basename(savedPath);
        final mime = inferMimeByExtension(savedName);
        docs.add(
          DocumentAttachment(path: savedPath, fileName: savedName, mime: mime),
        );
      }
      if (docs.isNotEmpty) target.addFiles(docs);
    } catch (_) {}
  }
}
