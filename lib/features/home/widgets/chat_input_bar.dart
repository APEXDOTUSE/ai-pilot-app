// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import '../../../shared/utils/attachment_read_labels.dart';
import '../../../core/models/image_edit_document.dart';
import '../../chat/pages/image_viewer_page.dart';
import '../../chat/pages/image_editor_page.dart';
import '../../chat/models/image_viewer_draft_mode.dart';
import '../../chat/utils/image_edit_renderer.dart';
import '../../../core/models/compression_config.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../chat/controllers/quote_editing_controller.dart';
import '../../intelligent_ui/models/ui_context_attachment.dart';
import '../../intelligent_ui/host/ui_composer_context_chip.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../../../theme/app_semantic_colors.dart';
import 'package:Kelivo/features/chat/widgets/tool_permission_widgets.dart';
import 'package:Kelivo/features/chat/widgets/chat_surface.dart';
import '../services/composer_clipboard.dart';
import 'package:Kelivo/shared/text_input/message_editing_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, defaultTargetPlatform, listEquals;
import 'package:flutter/rendering.dart';
import '../../../core/services/incoming_share_service.dart';
import 'composer_attachment_card.dart';
import 'dart:collection';
import 'dart:ui' as ui;
import 'dart:math' as math;
import '../../../theme/design_tokens.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../icons/reasoning_icons.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../../l10n/app_localizations.dart';
import 'package:image_picker/image_picker.dart';
import '../../../utils/file_import_helper.dart';
import '../../../utils/image_compressor.dart';
import '../../../utils/upload_dedupe.dart';
import 'package:flutter/gestures.dart'
    show LongPressGestureRecognizer, TapGestureRecognizer;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../../shared/responsive/breakpoints.dart';
import 'dart:async';
import 'dart:io';
import '../../../core/models/chat_input_data.dart';
import '../../../core/models/quote_ref.dart';
import '../../../core/models/model_spec.dart';
import '../../../core/models/reasoning_request.dart';
import '../../../core/services/api/reasoning/reasoning_level_options.dart';
import '../../chat/widgets/reasoning_level_sheet.dart';
import '../../../utils/clipboard_images.dart';
import '../../../core/providers/asr_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/services/search/search_service.dart';
import '../../../core/services/api/builtin_tools.dart';
import '../../../core/services/api/chat_api_service.dart';
import '../../../core/services/api/native_input_attachments.dart';
import '../../../core/services/asr/asr_service_options.dart';
import '../../../core/utils/multimodal_input_utils.dart';
import '../../../utils/brand_assets.dart';
import '../../../utils/sandbox_path_resolver.dart';
import '../../../shared/widgets/interactive_drawer.dart';
import '../../../shared/widgets/ios_tactile.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../../aip/aip_asr.dart';
import '../../../aip/aip_bt_mic.dart';
import '../../../aip/aip_config.dart';
import '../../../aip/aip_image_limit.dart';
import '../../../aip/aip_precapture.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../utils/app_directories.dart';
import '../../../utils/platform_utils.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:re_editor/re_editor.dart' show CodeEditorTapRegion;
import '../../../desktop/desktop_context_menu.dart';
import '../../../shared/widgets/context_usage_ring.dart';
import '../../../shared/widgets/long_message_editor.dart';
import '../../../shared/widgets/app_text_selection_toolbar.dart';
import '../services/context_usage_service.dart';
import '../services/composer_document_route.dart';
import '../../../core/services/chat/document_text_extractor.dart';
import 'package:Kelivo/theme/app_font_weights.dart';
import '../../../core/models/composer_draft.dart';
import '../../../core/database/composer_draft_store.dart';

/// AI Pilot：仅测试用——代替系统的录音权限查询 / 申请。
@visibleForTesting
Future<PermissionStatus> Function()? debugAipMicrophonePermission;

class ChatInputBarController {
  ChatInputBarController();
  late final DocumentExtractionCache documentCache = DocumentExtractionCache();
  ChatInputBarController._captured(
    this._origin,
    this._owner,
    this._edit,
    this._inputEpoch, {
    this.persistent = true,
  });
  ChatInputBarController? _origin;
  String? _owner;
  String? _edit;
  int? _inputEpoch;
  ChatInputBarController get _root => _origin ?? this;
  bool persistent = false;
  int _localInputEpoch = 0;
  bool get isValid {
    if (_origin == null) return true;
    if (!persistent) {
      return _root._localInputEpoch == _inputEpoch &&
          _root.draftOwnerId == _owner;
    }
    return _root.draftStore?.isInputCurrent(
          _owner!,
          _inputEpoch!,
          editMessageId: _edit,
        ) ??
        false;
  }

  bool get _currentTarget =>
      isValid &&
      _root.isAttached &&
      !_root.restoringDraft &&
      (_origin == null ||
          (_root.draftOwnerId == _owner &&
              (!persistent ||
                  _root.draftStore?.peek(_owner!)?.editMessageId == _edit)));
  ChatInputBarController capture() {
    final owner = _root.draftOwnerId;
    if (owner == null || _root.draftStore?.peek(owner) == null) {
      return ChatInputBarController._captured(
        _root,
        owner,
        null,
        _root._localInputEpoch,
        persistent: false,
      );
    }
    final edit = _root.draftStore?.peek(owner)?.editMessageId;
    return ChatInputBarController._captured(
      _root,
      owner,
      edit,
      _root.draftStore?.inputEpoch(owner, editMessageId: edit) ?? 0,
    );
  }

  void _mutate(ComposerDraftInput Function(ComposerDraftInput) change) {
    final owner = _owner ?? draftOwnerId;
    if (!isValid) return;
    if (owner == null ||
        (_origin != null && !persistent) ||
        _root.draftStore?.peek(owner) == null) {
      final root = _root;
      final next = change(
        root.snapshotDraft(
          root._state?._controller.text ?? root._pendingDraft?.text ?? '',
        ),
      );
      root.restoreDraft(next, resetHistory: false);
      root.onDraftChanged?.call();
      return;
    }
    final edit = _origin == null
        ? _root.draftStore?.peek(owner)?.editMessageId
        : _edit;
    _root.draftStore?.mutateCaptured(
      owner,
      _inputEpoch ?? _root.draftStore!.inputEpoch(owner, editMessageId: edit),
      edit,
      change,
    );
    if (_root._state == null &&
        _root.draftOwnerId == owner &&
        _root.draftStore?.peek(owner)?.editMessageId == edit) {
      _root._pendingDraft = _root.draftStore?.peek(owner)?.active;
    }
  }

  ComposerDraftStore? draftStore;
  String? draftOwnerId;
  bool _restoringDraft = false;
  // An overwrite pauses editing independently of an in-progress/failed load.
  // Releasing that pause must not change the draft restoration state.
  bool get restoringDraft => _restoringDraft || draftStore?.suspended == true;
  set restoringDraft(bool value) => _restoringDraft = value;
  VoidCallback? onDraftChanged;
  VoidCallback? onRecoverDraft;
  VoidCallback? onDiscardRecoveredDraft;
  VoidCallback? onRetrySave;
  Future<DraftSubmission?> Function(ComposerDraftInput)? onBeginSubmission;
  ComposerDraftInput snapshotDraft(String text) =>
      _state?._snapshotDraft(text) ??
      _pendingDraft?.copyWith(text: text) ??
      ComposerDraftInput(text: text);
  ComposerDraftInput? _pendingDraft;
  void restoreDraft(ComposerDraftInput input, {bool resetHistory = true}) {
    if (resetHistory) _localInputEpoch++;
    if (_state == null) {
      _pendingDraft = input;
    } else {
      _state!._restoreDraft(input, resetHistory: resetHistory);
    }
  }

  Future<Directory> uploadDirectory() =>
      _root.draftStore != null && (_owner ?? _root.draftOwnerId) != null
      ? _root.draftStore!.directoryFor((_owner ?? _root.draftOwnerId)!)
      : AppDirectories.getUploadDirectory();
  final shareImport = ValueNotifier<ShareImportProgress?>(null);
  final sharedDraftAction = ValueNotifier<VoidCallback?>(null);
  VoidCallback? cancelShareImport;

  _ChatInputBarState? _state;
  void _bind(_ChatInputBarState s) {
    _state = s;
    final pending = _pendingDraft;
    _pendingDraft = null;
    if (pending != null) s._restoreDraft(pending);
  }

  void _unbind(_ChatInputBarState s) {
    if (!identical(_state, s)) return;
    _pendingDraft = s._snapshotDraft(s._controller.text);
    _state = null;
  }

  bool get allowImagesApiRouting =>
      _state?._allowImagesApiRouting ??
      _pendingDraft?.allowImagesApiRouting ??
      true;
  bool get isAttached => _state != null;
  bool get hasDraftMedia =>
      _state?._hasDraftMedia ??
      ((_pendingDraft?.images.isNotEmpty ?? false) ||
          (_pendingDraft?.documents.isNotEmpty ?? false));
  void finishInputSession() {
    final state = _root._state;
    state?._nativeOwner?.detachView();
    state?._abandonVoiceSession();
  }

  bool get hasUnreadyImages =>
      _state?._hasUnreadyImages ??
      (_pendingDraft?.images.any((image) => image.processing || image.failed) ??
          false);

  /// AI Pilot：输入栏里现在有几张图（含还在压缩的），用来算“一条消息最多几张图”还剩几个位置。
  int get draftImageCount =>
      _root._state?._images.length ?? _root._pendingDraft?.images.length ?? 0;

  /// Snapshot for comparing media across an asynchronous draft handoff.
  /// Unlike snapshotInput, this includes unready images and pending pastes.
  /// Image identities stay stable when compression updates their paths.
  List<Object> get draftMediaIdentity {
    final state = _state;
    if (state == null) return const [];
    return [
      state,
      ...state._images,
      ...state._docs,
      for (final id in state._pendingImagePasteIds) ('imagePaste', id),
      for (final id in state._pendingTextPasteIds) ('textPaste', id),
    ];
  }

  /// AI Pilot：图片到上限（一条消息最多 [AipImageLimit.maxPerMessage] 张）时给用户的提示。
  /// 不设时用输入栏所在页面的提示条；测试里用它收集提示。
  void Function(String message)? onImageLimitNotice;

  void _noticeImageLimit(int kept) {
    final message = kept == 0
        ? AipImageLimit.fullMessage
        : AipImageLimit.trimmedMessage(kept);
    final notice = _root.onImageLimitNotice;
    if (notice != null) {
      notice(message);
      return;
    }
    _root._state?._showImageLimitNotice(message);
  }

  /// AI Pilot：所有往输入栏加图片的入口（相册、拍照、文件、粘贴、键盘插图、
  /// 从别的应用分享进来）最后都走 [addImages] / [enqueueImages]，上限统一在这两处收。
  void addImages(List<String> paths) {
    if (_currentTarget) {
      _root._state?._addImages(paths);
    } else {
      var kept = paths.length;
      _mutate((input) {
        kept = AipImageLimit.accepted(input.images.length, paths.length);
        return input.copyWith(
          images: [
            ...input.images,
            for (final path in paths.take(kept))
              DraftImage(path: path, sourcePath: path),
          ],
        );
      });
      if (kept < paths.length) _noticeImageLimit(kept);
    }
  }

  void enqueueImages(
    List<String> paths,
    ImageCompressConfig config, {
    bool deleteSourcesAfterProcessing = false,
    Map<int, ImageEditDocument> editsByIndex = const {},
  }) {
    if (_currentTarget) {
      _root._state?._enqueueImages(
        paths,
        config,
        deleteSourcesAfterProcessing: deleteSourcesAfterProcessing,
        editsByIndex: editsByIndex,
      );
    } else {
      var kept = paths.length;
      _mutate((input) {
        kept = AipImageLimit.accepted(input.images.length, paths.length);
        return input.copyWith(
          images: [
            ...input.images,
            for (final (index, path) in paths.take(kept).indexed)
              DraftImage(
                path: path,
                sourcePath: path,
                edits: editsByIndex[index] ?? const ImageEditDocument(),
                processing: true,
              ),
          ],
        );
      });
      if (kept < paths.length) {
        _noticeImageLimit(kept);
        if (deleteSourcesAfterProcessing) {
          AipImageLimit.discardTemporary(paths.skip(kept));
        }
      }
      if (kept == 0) return;
      unawaited(
        _processCapturedImages(
          paths.sublist(0, kept),
          config,
          deleteSourcesAfterProcessing,
          editsByIndex,
        ),
      );
    }
  }

  Future<void> _processCapturedImages(
    List<String> paths,
    ImageCompressConfig config,
    bool deleteSources,
    Map<int, ImageEditDocument> editsByIndex,
  ) async {
    for (final (index, path) in paths.indexed) {
      final edits = editsByIndex[index] ?? const ImageEditDocument();
      UploadWrite? saved;
      String? original;
      UploadWrite? sourceCopy;
      try {
        final prepared = await ImageEditRenderer.prepareDraft(
          path,
          await uploadDirectory(),
          config,
          edits,
          ownsSource: deleteSources,
          reuseSourceInPlace: persistent,
        );
        sourceCopy = prepared?.source;
        original = sourceCopy?.path;
        saved = prepared?.image;
      } catch (_) {}
      _replaceProcessedImage(path, saved?.path, edits, originalPath: original);
      if (persistent) {
        await _root.draftStore!.releaseReplacedFiles(_owner!, [
          path,
          for (final write in [sourceCopy, saved].whereType<UploadWrite>())
            if (!write.reused) write.path,
        ]);
      } else if (!isValid) {
        for (final write in [sourceCopy, saved].whereType<UploadWrite>()) {
          if (!write.reused) {
            await UploadDedupe.deleteIfUnshared(write.path);
          }
        }
      }
      // Private source copies are reclaimed after a later durable snapshot.
      if (deleteSources &&
          original != path &&
          _root.draftStore == null &&
          saved?.path != path &&
          saved != null) {
        await UploadDedupe.deleteIfUnshared(path);
      }
    }
  }

  void _replaceProcessedImage(
    String source,
    String? result,
    ImageEditDocument edits, {
    String? originalPath,
  }) {
    _mutate(
      (input) => input.copyWith(
        images: [
          for (final image in input.images)
            if ((image.path == source ||
                    (_owner != null &&
                        (_root.draftStore?.sameOwnedFile(
                              _owner!,
                              image.path,
                              source,
                            ) ??
                            false))) &&
                image.processing &&
                image.edits.sameValue(edits))
              image.copyWith(
                path: result ?? source,
                sourcePath: originalPath ?? image.sourcePath ?? source,
                processing: false,
                failed: result == null,
              )
            else
              image,
        ],
      ),
    );
  }

  void clearImages() => _state?._clearImages();
  void addFiles(List<DocumentAttachment> docs) {
    if (_currentTarget) {
      _root._state?._addFiles(docs);
    } else {
      _mutate(
        (input) => input.copyWith(documents: [...input.documents, ...docs]),
      );
    }
  }

  void insertText(String text) {
    text = text.replaceAll(quotePlaceholder, '');
    if (_currentTarget) {
      _root._state?._insertPastedText(text);
    } else {
      _mutate(
        (input) => input.copyWith(
          text: input.text + text,
          selectionBase: input.text.length + text.length,
          selectionExtent: input.text.length + text.length,
        ),
      );
    }
  }

  void clearFiles() => _state?._clearFiles();
  void restoreInput(ChatInputData input) => _state?._restoreInput(input);
  ChatInputData snapshotInput(String text) {
    if (_state != null) return _state!._snapshotInput(text);
    final draft = snapshotDraft(text);
    return ChatInputData(
      text: text.trim(),
      imagePaths: [
        for (final image in draft.images)
          if (!image.processing && !image.failed) image.path,
      ],
      documents: draft.documents,
      allowImagesApiRouting: draft.allowImagesApiRouting,
      uiContext: draft.uiContext,
      quotes: draft.quotes,
    );
  }

  bool get hasUiContext =>
      (_state?._uiContext ?? _pendingDraft?.uiContext) != null;

  bool get isComposing =>
      !(_root._state?._controller.value.composing.isCollapsed ?? true);

  bool get _canStageDraft {
    final state = _root._state;
    return _currentTarget &&
        state != null &&
        !state._composerLocked &&
        !state._isSubmitting &&
        !state._ownsVoiceSession &&
        !state._finishingVoice &&
        (state._nativeOwner?.pending ?? 0) == 0 &&
        !(state._controller is MessageEditingController &&
            (state._controller as MessageEditingController).isInputPaused);
  }

  /// Flush accepted native work before a preview. A captured controller can
  /// only stage into the still-visible owner/edit/input epoch.
  Future<ComposerDraftInput?> prepareExternalDraft() async {
    if (!_canStageDraft) return null;
    final state = _root._state!;
    final value = await state._controller.flushMessageInput();
    if (!_canStageDraft ||
        !identical(state, _root._state) ||
        !value.composing.isCollapsed) {
      return null;
    }
    return state._snapshotDraft(value.text);
  }

  bool applyExternalDraft(
    ComposerDraftInput expected,
    ComposerDraftInput next,
  ) {
    if (!_canStageDraft) return false;
    final state = _root._state!;
    if (!state._controller.value.composing.isCollapsed ||
        !state._snapshotDraft(state._controller.text).sameValue(expected)) {
      return false;
    }
    state.setState(() {
      state._uiContext = next.uiContext;
      state._controller.value = TextEditingValue(
        text: next.text,
        selection: TextSelection.collapsed(offset: next.text.length),
      );
    });
    _root.onDraftChanged?.call();
    // A draft can be prepared from an expanded UI route. Keep that route's
    // keyboard focus until it closes; a covered composer must not steal Esc.
    if (ModalRoute.of(state.context)?.isCurrent != false) {
      state.widget.focusNode?.requestFocus();
    }
    return true;
  }

  void clearDraft() {
    _localInputEpoch++;
    final owner = draftOwnerId;
    if (owner != null) {
      draftStore?.invalidateInputOperations(
        owner,
        editMessageId: draftStore?.peek(owner)?.editMessageId,
      );
    }
    _state?._clearDraft();
  }
}

/// Keeps accepted clipboard/content work alive without retaining a renderer's
/// context. View-only commands are detached when their composer goes away;
/// the untouched document is then saved by its owner instead of sent elsewhere.
class _NativeComposerOwner extends ChangeNotifier {
  _NativeComposerOwner(this.document, this.media, this.conversationId);
  final MessageEditingController document;
  final ChatInputBarController media;
  final String? conversationId;
  late ImageCompressConfig config;
  bool longPasteAsFile = false;
  int longPasteThreshold = 0;
  int pending = 0;
  ValueChanged<TextEditingValue>? submit;
  VoidCallback? escape;

  void detachView() {
    submit = null;
    escape = null;
  }

  Future<void> command(String command, TextEditingValue snapshot) async {
    switch (command) {
      case 'submit':
        if (pending == 0) submit?.call(snapshot);
      case 'escape':
        if (snapshot.composing.isCollapsed) escape?.call();
      case 'paste':
        final target = media.capture();
        final compression = config;
        final asFile = longPasteAsFile;
        final threshold = longPasteThreshold;
        pending++;
        notifyListeners();
        try {
          final data = await ComposerClipboard.read();
          if (!target.isValid) return;
          if (data.bytes != null) {
            await _registerImage(
              target,
              compression,
              data.format!,
              data.bytes!,
            );
          } else if (data.paths.isNotEmpty) {
            target.enqueueImages(
              data.paths,
              compression,
              deleteSourcesAfterProcessing: true,
            );
          } else if (data.text case final text? when text.isNotEmpty) {
            await _registerText(target, text, asFile, threshold);
          }
        } on PlatformException catch (error) {
          debugPrint('Clipboard paste failed: $error');
        } on FileSystemException catch (error) {
          debugPrint('Clipboard attachment failed: $error');
        } finally {
          pending--;
          notifyListeners();
        }
    }
  }

  Future<void> insertContent(KeyboardInsertedContent content) async {
    final format = switch (content.mimeType.toLowerCase()) {
      'image/png' => 'png',
      'image/jpeg' || 'image/jpg' => 'jpg',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      _ => null,
    };
    final bytes = content.data;
    if (format == null || bytes == null || bytes.isEmpty) return;
    final target = media.capture();
    final compression = config;
    pending++;
    notifyListeners();
    try {
      await _registerImage(target, compression, format, bytes);
    } on FileSystemException catch (error) {
      debugPrint('Keyboard attachment failed: $error');
    } finally {
      pending--;
      notifyListeners();
    }
  }

  Future<void> _registerImage(
    ChatInputBarController target,
    ImageCompressConfig compression,
    String format,
    Uint8List bytes,
  ) async {
    final file = await ComposerClipboard.reserve(
      await target.uploadDirectory(),
      'paste',
      format == 'jpeg' ? 'jpg' : format,
    );
    var registered = false;
    try {
      await file.writeAsBytes(bytes, flush: true);
      if (!target.isValid) return;
      target.enqueueImages(
        [file.path],
        compression,
        deleteSourcesAfterProcessing: true,
      );
      registered = true;
    } finally {
      if (!registered) await ComposerClipboard.discard(file);
    }
  }

  Future<void> _registerText(
    ChatInputBarController target,
    String text,
    bool asFile,
    int threshold,
  ) async {
    if (asFile && text.characters.take(threshold + 1).length > threshold) {
      File? file;
      var registered = false;
      try {
        file = await ComposerClipboard.reserve(
          await target.uploadDirectory(),
          'pasted',
          'txt',
        );
        await file.writeAsString(text, flush: true);
        if (!target.isValid) return;
        target.addFiles([
          DocumentAttachment(
            path: file.path,
            fileName: p.basename(file.path),
            mime: 'text/plain',
          ),
        ]);
        registered = true;
        return;
      } on FileSystemException {
        // Preserve text if creating a text attachment fails.
      } finally {
        if (!registered && file != null) await ComposerClipboard.discard(file);
      }
    }
    if (!target.isValid) return;
    final range = document.selection.isValid
        ? document.selection
        : TextSelection.collapsed(offset: document.text.length);
    document.value = document.value
        .replaced(range, text)
        .copyWith(composing: TextRange.empty);
  }
}

class _DraftImage {
  _DraftImage({
    required this.id,
    required this.path,
    this.sourcePath,
    bool? sourceIsOriginal,
    this.edits = const ImageEditDocument(),
    this.quality,
    this.customQuality,
  }) : sourceIsOriginal = sourceIsOriginal ?? (sourcePath != null);

  final int id;
  String path;
  String? sourcePath;
  final bool sourceIsOriginal;
  final ownedFiles = <String>{};
  bool changingQuality = false;
  ImageEditDocument edits;
  ImageUploadQuality? quality;
  int? customQuality;
  int qualityRevision = 0;
}

class _ImageProcessingTask {
  const _ImageProcessingTask({
    required this.id,
    required this.sourcePath,
    required this.config,
    required this.edits,
    required this.deleteSourceAfterProcessing,
    this.target,
  });

  final int id;
  final String sourcePath;
  final ImageCompressConfig config;
  final ImageEditDocument edits;
  final ChatInputBarController? target;

  /// Only ever true for app-owned temp sources (clipboard paste temps);
  /// user-picked files must never be flagged for deletion.
  final bool deleteSourceAfterProcessing;
}

class _DocumentCheck {
  _DocumentCheck(this.file);
  final DocumentAttachment file;
  bool pending = true;
  AttachmentReadError? error;
  int? truncatedCount;
}

class ChatInputBar extends StatefulWidget {
  // 真机集成测试用：临时放慢碎裂动画 / “已发送 / 已转成文字”的停留，好让宿主机的 adb 截图拍得到；
  // 平时等于默认时长 [defaultHoldShatter] / [defaultHoldDoneShow]，界面行为不变。
  @visibleForTesting
  static const Duration defaultHoldShatter = _ChatInputBarState.holdShatter;
  @visibleForTesting
  static const Duration defaultHoldDoneShow = _ChatInputBarState.holdDoneShow;
  @visibleForTesting
  static Duration debugHoldShatter = defaultHoldShatter;
  @visibleForTesting
  static Duration debugHoldDoneShow = defaultHoldDoneShow;

  const ChatInputBar({
    super.key,
    this.chatModelProviderKey,
    this.chatModelId,
    this.onSend,
    this.onLongPressSend,
    this.onStop,
    this.onSelectModel,
    this.onLongPressSelectModel,
    this.onOpenTools,
    this.onLongPressTools,
    this.onOpenWorkspace,
    this.showWorkspaceButton = false,
    this.workspaceActive = false,
    this.documentRoute = regularDocumentRoute,
    this.onOpenSkills,
    this.skillsActive = false,
    this.onOpenSearch,
    this.onMore,
    this.onConfigureReasoning,
    this.reasoningButtonKey,
    this.onOpenContextUsage,
    this.moreOpen = false,
    this.focusNode,
    this.modelIcon,
    this.controller,
    this.mediaController,
    this.asrProvider,
    this.loading = false,
    this.hasQueuedInput = false,
    this.queuedPreviewText,
    this.queuedStatusLabel,
    this.queuedSubtitle,
    this.queuedPaused = false,
    this.onCancelQueuedInput,
    this.onExpandedChanged,
    this.reasoningActive = false,
    this.reasoning,
    this.reasoningCustomBudget = false,
    this.supportsReasoning = true,
    this.showResponseSpeedAction = false,
    this.showToolsButton = false,
    this.toolsActive = false,
    this.toolsConnectionIssue = false,
    this.showMiniMapButton = false,
    this.onOpenMiniMap,
    this.onPickCamera,
    this.onPickPhotos,
    this.onUploadFiles,
    this.onOpenBrowser,
    this.onToggleLearningMode,
    this.onOpenWorldBook,
    this.onClearContext,
    this.onCompressContext,
    this.onContextOperations,
    this.onLongPressLearning,
    this.learningModeActive = false,
    this.worldBookActive = false,
    this.showMoreButton = true,
    this.showQuickPhraseButton = false,
    this.onQuickPhrase,
    this.onLongPressQuickPhrase,
    this.showOcrButton = false,
    this.ocrActive = false,
    this.onToggleOcr,
    this.conversationId,
    this.sendButtonTooltip,
    this.backgroundImageActive = false,
    this.inputBackgroundOpacityLight =
        SettingsProvider.defaultChatInputBackgroundOpacityLight,
    this.inputBackgroundOpacityDark =
        SettingsProvider.defaultChatInputBackgroundOpacityDark,
  });

  final Future<ChatInputSubmissionResult> Function(ChatInputData)? onSend;

  /// AI Pilot（同时问两个模型）：长按发送键——问“这一句同时问谁”。返回 true 就接着照常发送。
  final Future<bool> Function()? onLongPressSend;
  final VoidCallback? onStop;
  final VoidCallback? onSelectModel;
  final VoidCallback? onLongPressSelectModel;
  final VoidCallback? onOpenTools;
  final VoidCallback? onLongPressTools;
  final VoidCallback? onOpenWorkspace;
  final bool showWorkspaceButton;
  final bool workspaceActive;
  final ComposerDocumentRoute documentRoute;
  final VoidCallback? onOpenSkills;
  final bool skillsActive;
  final VoidCallback? onOpenSearch;
  final VoidCallback? onMore;
  final VoidCallback? onConfigureReasoning;
  final GlobalKey? reasoningButtonKey;
  final VoidCallback? onOpenContextUsage;
  final bool moreOpen;
  final FocusNode? focusNode;
  final Widget? modelIcon;
  final TextEditingController? controller;
  final ChatInputBarController? mediaController;
  final AsrProvider? asrProvider;
  final bool loading;
  final bool hasQueuedInput;
  final String? queuedPreviewText;
  final String? queuedStatusLabel;
  final String? queuedSubtitle;
  final bool queuedPaused;
  final VoidCallback? onCancelQueuedInput;

  /// Reports when the composer starts filling the chat area and when it has
  /// finished shrinking back, so the host can ignore its transient heights.
  final ValueChanged<bool>? onExpandedChanged;
  final bool reasoningActive;
  final ReasoningRequest? reasoning;
  final bool reasoningCustomBudget;
  final bool supportsReasoning;
  final bool showResponseSpeedAction;
  final bool showToolsButton;
  final bool toolsActive;
  final bool toolsConnectionIssue;
  final bool showMiniMapButton;
  final VoidCallback? onOpenMiniMap;
  final VoidCallback? onPickCamera;
  final VoidCallback? onPickPhotos;
  final VoidCallback? onUploadFiles;
  final VoidCallback? onOpenBrowser;
  final VoidCallback? onToggleLearningMode;
  final VoidCallback? onOpenWorldBook;
  final VoidCallback? onClearContext;
  final VoidCallback? onCompressContext;
  final VoidCallback? onContextOperations;
  final VoidCallback? onLongPressLearning;
  final bool learningModeActive;
  final bool worldBookActive;
  final bool showMoreButton;
  final bool showQuickPhraseButton;
  final VoidCallback? onQuickPhrase;
  final VoidCallback? onLongPressQuickPhrase;
  final bool showOcrButton;
  final bool ocrActive;
  final VoidCallback? onToggleOcr;
  final String? conversationId;

  /// The model this conversation sends with, already resolved through
  /// conversation override -> assistant -> global default.
  final String? chatModelProviderKey;
  final String? chatModelId;
  final String? sendButtonTooltip;
  final bool backgroundImageActive;
  final double inputBackgroundOpacityLight;
  final double inputBackgroundOpacityDark;

  @override
  State<ChatInputBar> createState() => _ChatInputBarState();
}

class _ChatInputBarState extends State<ChatInputBar>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    widget.mediaController?.onDraftChanged?.call();
  }

  late TextEditingController _controller;

  // Expanding grows the whole composer to fill the height its host allows,
  // so attachments, tools and send stay in reach while editing long text.
  static const int _collapsedMaxLines = 5;
  static const double _expandButtonExtent = 28; // 16 glyph + 2 × 6 padding
  bool _isExpanded = false;
  bool _canExpand = false;
  bool _expandCheckScheduled = false;
  double _expandFromHeight = 0;
  // Text area height around the editable line box (padding + decoration),
  // measured while collapsed so the collapse can aim at an exact height.
  double _textAreaChrome = 0;
  InteractiveDrawerController? _hostDrawer;
  final GlobalKey _composerKey = GlobalKey();
  final GlobalKey _textAreaKey = GlobalKey();
  var _longEditorKey = GlobalKey<LongMessageEditorState>();

  void _resetInputHistory() {
    final controller = _controller;
    if (controller is MessageEditingController && controller.history != null) {
      controller.resetHistory();
    } else {
      // The stock backend owns history in its widget tree. Replace that tree
      // together with its render bindings, as before the Android transport.
      _longEditorKey = GlobalKey<LongMessageEditorState>();
    }
  }

  final _ownedNativeMedia = ChatInputBarController();
  _NativeComposerOwner? _nativeOwner;
  ChatInputBarController get _nativeMedia =>
      widget.mediaController ?? _ownedNativeMedia;
  late final AnimationController _expandController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 320),
  )..addStatusListener(_handleExpandStatus);
  late final CurvedAnimation _expandProgress = CurvedAnimation(
    parent: _expandController,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );
  // The ASR provider owns microphone capture. This widget only owns the
  // composer presentation and an exact snapshot used by Cancel.
  final List<double> _voiceLevels = <double>[];
  final ValueNotifier<int> _voiceLevelsVersion = ValueNotifier<int>(0);
  static const int _maxVoiceLevels = 400;
  Timer? _voiceLevelTimer;
  TextEditingValue? _voiceBaseValue;
  bool _ownsVoiceSession = false;
  bool _finishingVoice = false;
  // 按住说话松手收尾时底部条上的字（“正在发送…” / “正在转文字…”）
  String? _voiceFinishingLabel;
  // Fixed when a recording starts: whether it runs a recognizer (otherwise it
  // only records), and whether it can end as an audio attachment.
  bool _voiceTranscribes = true;
  bool _voiceCanSaveAudio = false;
  bool _savingVoiceAudio = false;
  // Bumped when a recording starts or is cancelled, so a finish that resolves
  // late can tell its recording is gone and must not touch the draft.
  int _voiceSessionSerial = 0;
  int? _voicePress;
  double? _voiceHoldY;
  // AI Pilot（0.2.4）：按住说话（微信式）。按住输入框（空的时候）或麦克风开始录音，
  // 松手发送；上滑到左边“取消”松手 = 不要了；上滑到右边“转文字”松手 = 文字留在输入框不发送。
  _HoldZone _holdZone = _HoldZone.none;
  double? _voiceHoldX;
  // 按住满 [holdMinDuration] 才算数（用计时器，不看墙上时钟）
  Timer? _holdTimer;
  bool _holdLongEnough = false;
  OverlayEntry? _holdPanel;
  final ValueNotifier<int> _holdUi = ValueNotifier<int>(0);
  // AI Pilot（0.2.9）：松手后的过渡（参考微信）。松手时面板不马上消失：先“正在发送…”，
  // 发出去后变成“已发送”停一下，再淡出——用户能看清松手后的状态变化。
  _HoldDone _holdDone = _HoldDone.none;
  bool _holdDoneToText = false;
  bool _holdFading = false;
  String _holdDoneText = '';
  Timer? _holdDoneTimer;
  static const Duration holdDoneShow = Duration(milliseconds: 650);
  static const Duration holdDoneFade = Duration(milliseconds: 180);
  // 取消 / 太短：面板快速淡出（≤100ms）再收掉，不硬切
  static const Duration holdCancelFade = Duration(milliseconds: 90);
  int _holdFadeMs = 180;
  Timer? _holdFadeTimer;
  // AI Pilot（0.2.11）：取消松手时气泡里的字“碎掉”飘散淡出的时长（参考用户想要的微信式取消反馈）
  static const Duration holdShatter = Duration(milliseconds: 380);
  // 取消 / 太短收尾期间把当前显示的文字和所在区域“冻住”：录音会话一取消 asr 就清空文字、
  // _holdZone 也归零，如果面板照常重建，气泡会闪成“说话中…”、标签会跳回“松手 发送”——
  // 看起来就像文字被拆碎/跳变。冻结后碎裂和淡出期间画面只按动画走，不跳字。
  bool _holdShatter = false;
  String _holdShatterText = '';
  String? _holdFrozenText;
  _HoldZone? _holdFrozenZone;
  // AI Pilot（0.2.13）：这次按住的新识别会话已经开始（asr.start 已经调用、旧文字已清掉），
  // 浮层才可以显示 asr.transcript。按住刚开始、会话还没起来的那一下不能显示上一次的识别结果。
  bool _holdTranscriptLive = false;
  // 录音中显示已说时长（秒）；快到上限时显示倒计时，到上限自动按“松手发送”处理
  final ValueNotifier<int> _holdSeconds = ValueNotifier<int>(0);
  Timer? _holdSecondsTimer;
  static const int holdMaxSeconds = 60;
  static const int holdAutoSendSeconds = 59;
  // 麦克风按钮长按 = 按住说话：和按住空输入框同一个 300ms 阈值
  Timer? _micHoldTimer;
  static const Duration micLongPress = Duration(milliseconds: 300);
  OverlayEntry? _holdToast;
  Timer? _holdToastTimer;
  static const Duration holdToastShow = Duration(milliseconds: 1000);
  static const Duration holdToastFade = Duration(milliseconds: 180);

  /// 从手指按下算，按住不到这么久就松手：算“太短”，不发（微信约 1 秒）。
  static const Duration holdMinDuration = Duration(milliseconds: 1000);

  /// 手指按下（输入框这一层或麦克风）：记下是哪根手指，从这一刻开始算按住多久。
  void _notePress(PointerDownEvent event) {
    if (_voicePress != null) return;
    _voicePress = event.pointer;
    if (_voiceHoldY != null) return;
    _holdLongEnough = false;
    _holdTimer?.cancel();
    _holdTimer = Timer(holdMinDuration, () => _holdLongEnough = true);
    _maybePrecapture(event.pointer);
  }

  // AI Pilot（0.2.5）：手指一按下就开始录（微信的做法），录到的先存在本机（[AsrPrecapture]）。
  // 只是点了一下 / 滑走了 / 取消：整段丢掉，不上传；确认按住：交给识别，从按下那一刻起的话都在。
  Future<AsrPrecapture?>? _precapture;
  // 最近一次丢掉的那段：麦克风真正关好（点麦克风开始录之前等它关好，免得两路录音同时开）
  Future<void> _precaptureClosing = Future<void>.value();
  int? _precapturePointer;
  int _precaptureSerial = 0;
  Timer? _precaptureExpiry;
  // 这次录音是从按下就开始录的那段（连上之前面板照常显示“松开 发送”和波形）
  AsrPrecapture? _voiceEarly;
  // 这次录音的 asr.start（松手时还没连上就等它）
  Future<void>? _voiceStarting;
  // 按住说话时连不上（飞行模式等）：手指还按着，本机继续录，松手后再给“重试”
  bool _holdNetFailed = false;
  // 这台手机给过录音权限（安卓上收回权限会重启 App，所以这次运行里一直有效）
  static bool _micGranted = false;

  /// 按下后这么久还没确认是按住：提前录的那段丢掉（兜底；正常松手 / 滑走时已经丢了）。
  static const Duration precaptureExpiry = Duration(milliseconds: 1200);

  /// 松手后再录这么久再结束（最后一个字的尾音）。
  static const Duration holdTail = Duration(milliseconds: 250);

  void _maybePrecapture(int pointer) {
    // 这里只是手指刚碰到输入框 / 麦克风（可能只是点一下想打字）：不取消进行中的“重试”。
    // 确认要开始新的一次语音输入时（[_startVoiceInput]）才让重试让路。
    _discardPrecapture();
    if (!AipFeatures.voiceInput || AipFeatures.voice) return;
    final asr = widget.asrProvider;
    if (asr == null || asr.isActive || _ownsVoiceSession) return;
    if (_composerLocked || widget.loading) return;
    final AsrServiceOptions? selected;
    try {
      selected = context.read<SettingsProvider>().selectedAsrService;
    } catch (_) {
      return;
    }
    if (selected is! AipAsrOptions || !asr.canUse(selected)) return;
    if (!AipAsrSession.hasCredential()) return;
    final serial = ++_precaptureSerial;
    _precapturePointer = pointer;
    _precapture = _openPrecapture(asr, selected, serial);
    _precaptureExpiry = Timer(precaptureExpiry, () {
      if (serial == _precaptureSerial && _voiceHoldY == null) {
        _discardPrecapture();
      }
    });
  }

  Future<AsrPrecapture?> _openPrecapture(
    AsrProvider asr,
    AipAsrOptions options,
    int serial,
  ) async {
    // 上一路（刚丢掉的）先关好再开新的，免得两路录音同时开
    await _precaptureClosing.timeout(
      const Duration(seconds: 1),
      onTimeout: () {},
    );
    if (!mounted || serial != _precaptureSerial) return null;
    // 等的时候已经开了一次语音输入（比如刚点了麦克风）：不再另开一路录
    if (asr.isActive || _ownsVoiceSession) return null;
    // 只在已经给过录音权限时提前录：这里不弹权限对话框（第一次按住时照旧先问权限）
    if (!_micGranted || debugAipMicrophonePermission != null) {
      try {
        final checker = debugAipMicrophonePermission;
        final status = checker != null
            ? await checker()
            : await Permission.microphone.status;
        if (!status.isGranted) return null;
        if (checker == null) _micGranted = true;
      } catch (_) {
        return null;
      }
      if (!mounted || serial != _precaptureSerial) return null;
      if (asr.isActive || _ownsVoiceSession) return null;
    }
    return _newPrecapture(asr, options);
  }

  AsrPrecapture _newPrecapture(AsrProvider asr, AipAsrOptions options) {
    final capture = asr.newAudioCapture();
    // 按住说话时手机就在手里：用手机麦克风，不等蓝牙耳机的通话通道（要等 0.5～2.5 秒）
    if (capture is AipAsrAudioCapture) capture.phoneMicOnly = true;
    return AsrPrecapture(
      capture,
      sampleRate: AsrProvider.sampleRateFor(options),
      // 识别没成功时可以“重试”（只在内存里，用户取消 / 点一下时一起丢）
      keepForRetry: true,
    );
  }

  /// 这次录音结束了：麦克风关掉，留着重试的那份也清掉（要给重试的地方先 takeRecording 拿走）。
  void _dropVoiceEarly() {
    final early = _voiceEarly;
    _voiceEarly = null;
    if (early != null) {
      early.keepAliveOnCancel = false;
      unawaited(early.discard());
    }
  }

  // ---- 没识别出来时的“重试”：用留着的那段录音再识别一次，文字放进输入框（不自动发送） ----
  Uint8List? _retryAudio;
  Timer? _retryExpiry;
  int _retrySerial = 0;
  AsrRecordingRetry? _retryToken;
  bool _retryRunning = false;

  /// 0.2.12：上次没等到最后一句时，输入框里已经有的那半句是怎么来的——
  /// 原来的字 [String] + 半句 [String]。重试成功后用整段重新识别的结果换掉那半句
  /// （只有输入框还是原样时才换；用户改过就接在后面，不冲掉用户写的字）。
  String? _retryBase;
  String? _retryPartial;

  /// 网络不好等原因没识别出文字时给用户的提示。
  static const String holdNetworkFailed = '网络不好，未发送';

  /// 0.2.12：网络太慢，松手后最后一句一直没定稿——已经出来的半句留在输入框，这次不发。
  static const String holdFinalSlow = '网络太慢，最后一句没确认，未发送';

  /// 重试的录音在内存里留这么久（和提示条显示时间一样）。
  static const Duration retryKeep = Duration(seconds: 10);

  /// 识别出错的原因是不是网络（连不上、超时、断线）。
  static bool _isNetworkFailure(Object? error) =>
      error is AipAsrException &&
      const {
        'network',
        'timeout',
        'disconnected',
        'start_timeout',
      }.contains(error.code);

  void _clearRetry() {
    _retryExpiry?.cancel();
    _retryExpiry = null;
    _retryAudio = null;
    _retryBase = null;
    _retryPartial = null;
  }

  /// 不要重试了：进行中的也停掉（中转那边关连接），留着的录音清掉。
  void _cancelRetry() {
    _clearRetry();
    _retrySerial++;
    _retryRunning = false;
    final token = _retryToken;
    _retryToken = null;
    token?.cancel();
  }

  /// 说明这次为什么没发；有录音留着就带一个“重试”（[retryKeep] 内有效，只在内存里）。
  /// [base] / [partial]：输入框里已经留着的“原来的字 + 半句”，重试成功后整段换掉（见 [_retryBase]）。
  void _offerRetry(
    Uint8List? audio,
    String message, {
    String? base,
    String? partial,
  }) {
    _clearRetry();
    if (!mounted) return;
    // 这次已经说明过了：开始失败的兜底提示不再重复弹
    _lastReportedVoiceError = message;
    if (audio == null || audio.isEmpty) {
      _holdNotice(message);
      return;
    }
    _retryAudio = audio;
    _retryBase = base;
    _retryPartial = partial?.trim();
    _retryExpiry = Timer(retryKeep, _clearRetry);
    showAppSnackBar(
      context,
      message: message,
      type: NotificationType.warning,
      duration: retryKeep,
      actionLabel: '重试',
      onAction: () => unawaited(_retryRecognition()),
    );
  }

  Future<void> _retryRecognition() async {
    final audio = _retryAudio;
    final retryBase = _retryBase;
    final retryPartial = _retryPartial;
    final asr = widget.asrProvider;
    _clearRetry();
    if (audio == null || asr == null || !mounted || _retryRunning) return;
    final AsrServiceOptions? options;
    try {
      options = context.read<SettingsProvider>().selectedAsrService;
    } catch (_) {
      return;
    }
    if (options is! AipAsrOptions) return;
    final serial = ++_retrySerial;
    final token = AsrRecordingRetry();
    _retryToken = token;
    _retryRunning = true;
    showAppSnackBar(
      context,
      message: '正在重新识别…',
      type: NotificationType.info,
      duration: const Duration(seconds: 2),
    );
    var text = '';
    Object? failure;
    for (var attempt = 1; ; attempt++) {
      failure = null;
      try {
        text = await asr.recognizeRecording(options, audio, cancel: token);
      } catch (error) {
        failure = error;
      }
      // 上一次语音输入还没结束（中转每把密钥只让同时 1 路）：等一会儿自动再试一次
      if (failure is AipAsrException &&
          failure.code == 'already_active' &&
          attempt == 1 &&
          !token.cancelled &&
          mounted &&
          serial == _retrySerial) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        if (!mounted || serial != _retrySerial || token.cancelled) break;
        continue;
      }
      break;
    }
    if (serial == _retrySerial) {
      _retryRunning = false;
      _retryToken = null;
    }
    // 被取消（开始了新的按住 / 换了对话 / 销毁）：结果不要了
    if (!mounted || serial != _retrySerial || token.cancelled) return;
    if (failure != null) {
      if (_isNetworkFailure(failure) ||
          (failure is AipAsrException && failure.code == 'already_active')) {
        // 网络又断了 / 还占着：录音留着，还能再点“重试”
        _offerRetry(
          audio,
          holdNetworkFailed,
          base: retryBase,
          partial: retryPartial,
        );
      } else {
        // 别的原因如实显示（额度、频率、密钥……），录音也留着
        _offerRetry(
          audio,
          failure is AipAsrException ? failure.message : '重试失败，未发送',
          base: retryBase,
          partial: retryPartial,
        );
      }
      return;
    }
    if (text.isEmpty) {
      _offerRetry(
        audio,
        '还是没识别出文字，未发送',
        base: retryBase,
        partial: retryPartial,
      );
      return;
    }
    if (_ownsVoiceSession || asr.isActive) {
      // 正在用语音输入（正常走不到：开始新的按住时会取消重试）：不冲掉这次会话
      _offerRetry(
        audio,
        '已识别，等这次说完再试',
        base: retryBase,
        partial: retryPartial,
      );
      return;
    }
    final current = _controller.text;
    final String joined;
    if (retryBase != null &&
        retryPartial != null &&
        retryPartial.isNotEmpty &&
        current == _joinVoiceText(retryBase, retryPartial)) {
      // 0.2.12：上次只出了半句（网络太慢没等到定稿，没发出去）。这次是同一段话的整段重识别，
      // 换掉那半句，而不是把整句接在半句后面变成重复
      joined = _joinVoiceText(retryBase, text);
    } else {
      joined = _joinVoiceText(current, text);
    }
    _controller.value = TextEditingValue(
      text: joined,
      selection: TextSelection.collapsed(offset: joined.length),
    );
    setState(() {});
    _ensureCaretVisible();
    showAppSnackBar(
      context,
      message: '已识别，确认后发送',
      type: NotificationType.info,
      duration: const Duration(seconds: 3),
    );
  }

  /// 提前录的那段不要了：麦克风关掉，存着的音频丢掉。
  void _discardPrecapture() {
    _precaptureExpiry?.cancel();
    _precaptureExpiry = null;
    final pending = _precapture;
    _precapture = null;
    _precapturePointer = null;
    _precaptureSerial++;
    if (pending == null) return;
    final closing = pending
        .then((early) => early?.discard())
        .catchError((Object _) {});
    _precaptureClosing = closing;
    unawaited(closing);
  }

  /// 确认按住了：把 [pointer] 这根手指按下时开始录的那段拿走（交给识别）。
  Future<AsrPrecapture?>? _takePrecapture(int pointer) {
    final pending = _precapture;
    if (pending == null || _precapturePointer != pointer) {
      _discardPrecapture();
      return null;
    }
    _precaptureExpiry?.cancel();
    _precaptureExpiry = null;
    _precapture = null;
    _precapturePointer = null;
    return pending.catchError((Object _) => null);
  }

  /// 松手时最后一句还没定稿：最多再等这么久。
  /// 0.2.12：从 0.9 秒放回 7 秒。中转收到 stop 后会等识别后端把最后一句定稿（最多 5 秒 + 1 秒余量），
  /// 网络不好时还要再加往返延迟；0.9 秒就放弃，会把还没定稿的半句当结果发出去
  /// （手机上出现的「你」「你是试」、错词就是这样来的）。等不到也不发半句：留在输入框，
  /// 带“重试”用整段录音重新识别（见 [_finishVoiceInput]）。
  static const Duration holdFinalWait = Duration(seconds: 7);

  /// 底部弧形区域宽：手机占满屏宽；宽屏（平板 / 桌面两行布局）居中最多 [holdDomeMaxWidth]，
  /// 弧带 / 白色大圆 / 两个胶囊按钮跟着走，不会一个在最左、一个在最右。
  static const double holdDomeMaxWidth = 560;
  static double holdDomeWidth(double width) => math.min(width, holdDomeMaxWidth);

  /// 底部白色大圆（露出屏幕底部的圆弧高度）。0.2.12 评审后从 125 收到 118（sag 115–125）。
  static const double holdDomeSag = 118;

  /// 0.2.12「两枚胶囊就是弧带」（评审后参数）：
  /// 不再画一条整弧带再往上叠两枚直胶囊，而是只画两枚**和白色大圆同心的弧形胶囊**
  /// （左右各一枚，正好占据原来弧带的位置，像微信一样嵌在底部弧形区域里）：
  ///   - 内沿离白色大圆 [holdPillInnerGap]（24 → 12：贴着大圆，大圆的暗影自然形成一道窄暗缝，
  ///     不再是 24dp 的宽暗沟 + 沟里两圈细弧）；
  ///   - 厚度 [holdBandThickness]（56 → 52 = 圆头直径）；
  ///   - 两枚胶囊的圆头之间留 [holdPillCenterGap]（28 → 36，约屏宽 10%）的空隙（在屏幕正中）；
  ///   - 外端到白色大圆的左右边缘（圆头，宽屏上能看到完整的圆头；手机屏宽正好被屏幕边裁掉圆头一半）。
  static const double holdPillInnerGap = 12;
  static const double holdBandThickness = 52;
  static const double holdPillCenterGap = 36;

  /// 底部弧形区域（白色大圆 + 两枚弧形胶囊）的高度：外沿 = 半径 + 12 + 52 = R + 64，
  /// 容器顶到外沿留 16dp，给选中时的柔光晕（blur 12）留位置。
  static const double holdBottomHeight = 198;

  /// 白色大圆的半径：由底边弦宽 [holdDomeWidth] 和露出高度 [holdDomeSag] 决定（圆心在屏幕下方）。
  static double holdDomeRadius(double width) {
    final half = holdDomeWidth(width) / 2;
    return (half * half + holdDomeSag * holdDomeSag) / (2 * holdDomeSag);
  }

  /// 弧形胶囊中线的半径：内沿 R + [holdPillInnerGap]，中线再加半个厚度。
  static double holdPillMidRadius(double width) =>
      holdDomeRadius(width) + holdPillInnerGap + holdBandThickness / 2;

  /// 胶囊圆头半径（= 厚度的一半）。
  static double get holdPillCapRadius => holdBandThickness / 2;

  /// 圆头圆心离屏幕中线的横向距离：半个中缝 + 圆头半径。
  static double get holdPillCapOffset =>
      holdPillCenterGap / 2 + holdPillCapRadius;

  /// 靠中间那个圆头圆心所在的角（从中线向下量）：asin(42 / 中线半径)，360dp 宽约 9.9°。
  static double holdPillStartAngle(double width) =>
      math.asin(holdPillCapOffset / holdPillMidRadius(width));

  /// 外端圆头圆心所在的角：白色大圆左右边缘处，asin(半个大圆宽 / 中线半径)，约 47.5°。
  static double holdPillEndAngle(double width) =>
      math.asin(holdDomeWidth(width) / 2 / holdPillMidRadius(width));

  /// 文字放在胶囊弧段的正中（角度取两端的平均）。
  static double holdPillLabelAngle(double width) =>
      (holdPillStartAngle(width) + holdPillEndAngle(width)) / 2;

  /// 白色大圆圆心（屏幕坐标）：在屏幕底边下方 [holdDomeRadius] - [holdDomeSag] 处。
  /// [insetBottom] 是键盘还占着的高度（0.2.12）：整个底部弧形区域上抬这么多。
  static double holdDomeCenterY(
    double width,
    double height, {
    double insetBottom = 0,
  }) => height - insetBottom - holdDomeSag + holdDomeRadius(width);

  /// 弧形胶囊上文字的正中（屏幕坐标）：左 =「取消」，右 =「编辑」。
  /// 位置固定，只跟屏幕大小和键盘高度有关，不跟手指走；两枚左右对称。
  static Offset holdPillLabelCenter(
    double width,
    double height, {
    required bool left,
    double insetBottom = 0,
  }) {
    final r = holdPillMidRadius(width);
    final angle = holdPillLabelAngle(width);
    final cy = holdDomeCenterY(width, height, insetBottom: insetBottom);
    return Offset(
      width / 2 + (left ? -1 : 1) * r * math.sin(angle),
      cy - r * math.cos(angle),
    );
  }

  static Offset holdCancelCenter(
    double width,
    double height, {
    double insetBottom = 0,
  }) => holdPillLabelCenter(
    width,
    height,
    left: true,
    insetBottom: insetBottom,
  );

  static Offset holdToTextCenter(
    double width,
    double height, {
    double insetBottom = 0,
  }) => holdPillLabelCenter(
    width,
    height,
    left: false,
    insetBottom: insetBottom,
  );

  /// 胶囊上文字的锚点尺寸（宽 × 高）：文字居中放在里面。真正的命中区是整枚弧形胶囊的形状
  /// （见 [holdZoneAt]）。
  static const double holdTargetWidth = 148;
  static const double holdTargetHeight = 64;

  /// 手指离胶囊边缘多少以内仍算命中（手指比圆头粗，给一点容差）。
  static const double holdPillSlop = 10;

  /// 手指在 [global] → 落在哪个区：按画出来的弧形胶囊的形状判定（同心圆环的一段 + 两端圆头，
  /// 各自向外放宽 [holdPillSlop]）；左半 =「取消」，右半 =「编辑」，其余（两枚之间的中缝、
  /// 圆环内侧 / 外侧、胶囊外端以外）都不算。跟按下点无关，按下点在屏幕任何地方结果都一样。
  /// 0.2.12：键盘还没收完（viewInsets > 0）时弧带 / 胶囊整体上抬，命中区跟着抬同样的高度。
  static _HoldZone holdZoneAt(
    Offset global,
    double width,
    double height, {
    double insetBottom = 0,
  }) {
    final cx = width / 2;
    final cy = holdDomeCenterY(width, height, insetBottom: insetBottom);
    final dx = global.dx - cx;
    // 圆心在屏幕下方：向上为正，手指在圆心以下（屏幕外）不可能命中。
    final up = cy - global.dy;
    if (up <= 0) return _HoldZone.none;
    final side = dx < 0 ? _HoldZone.cancel : _HoldZone.toText;
    final mid = holdPillMidRadius(width);
    final phi = math.atan2(dx.abs(), up);
    final a0 = holdPillStartAngle(width);
    final a1 = holdPillEndAngle(width);
    final slop = holdPillSlop;
    // 弧段：半径在 [中线 - 半厚 - 容差, 中线 + 半厚 + 容差]，角度在两端之间（再放宽一点）。
    final r = math.sqrt(dx * dx + up * up);
    if ((r - mid).abs() <= holdPillCapRadius + slop &&
        phi >= a0 - slop / mid &&
        phi <= a1 + slop / mid) {
      return side;
    }
    // 两端圆头：到圆头圆心的距离不超过 半径 + 容差。
    final cap = holdPillCapRadius + slop;
    for (final angle in [a0, a1]) {
      final capX = cx + (dx < 0 ? -1 : 1) * mid * math.sin(angle);
      final capY = cy - mid * math.cos(angle);
      final ex = global.dx - capX;
      final ey = global.dy - capY;
      if (ex * ex + ey * ey <= cap * cap) return side;
    }
    return _HoldZone.none;
  }
  String? _lastReportedVoiceError;
  final List<_DraftImage> _images = <_DraftImage>[];
  final Queue<_ImageProcessingTask> _imageProcessingQueue =
      Queue<_ImageProcessingTask>();
  final Set<int> _processingImageIds = <int>{};
  final Set<int> _failedImageIds = <int>{};
  final Set<int> _pendingImagePasteIds = <int>{};
  final Set<int> _pendingTextPasteIds = <int>{};
  static const int _maxConcurrentImageTasks = 2;
  int _activeImageTasks = 0;
  int _nextImageId = 0;
  int _nextImagePasteId = 0;
  int _nextTextPasteId = 0;
  int _draftReplacementRevision = 0;
  Future<void> _textPasteWriteTail = Future<void>.value();
  final List<DocumentAttachment> _docs =
      <DocumentAttachment>[]; // files to upload
  final _documentChecks = <String, _DocumentCheck>{};
  bool _checkingDocuments = false;
  final Map<LogicalKeyboardKey, Timer?> _repeatTimers = {};
  static const Duration _repeatInitialDelay = Duration(milliseconds: 300);
  static const Duration _repeatPeriod = Duration(milliseconds: 35);
  // Anchor for the responsive overflow menu on the left action bar
  final GlobalKey _leftOverflowAnchorKey = GlobalKey(
    debugLabel: 'left-overflow-anchor',
  );
  final GlobalKey _contextMgmtAnchorKey = GlobalKey(
    debugLabel: 'context-mgmt-anchor',
  );
  bool _contextManagementMenuOpen = false;
  bool _savingAutoCompression = false;
  static const double _imageRemoveButtonSize = 18;
  // Suppress context menu briefly after app resume to avoid flickering
  bool _suppressContextMenu = false;
  UiContextAttachment? _uiContext;
  bool _isSubmitting = false;
  int _submitSerial = 0;
  String? _imageModeModelKey;
  String? _lastImageModeModelKey;
  String? _dismissedImageModeModelKey;
  bool? _restoredRoutingChoice;
  final Set<String> _missingDocumentPaths = {};

  bool get _composerLocked =>
      widget.hasQueuedInput ||
      (widget.mediaController?.restoringDraft ?? false);

  Color _inputFillColor({
    required ThemeData theme,
    required bool backgroundImageActive,
    required double lightOpacity,
    required double darkOpacity,
  }) {
    final isDark = theme.brightness == Brightness.dark;
    final configuredOpacity = (isDark ? darkOpacity : lightOpacity)
        .clamp(0.0, 1.0)
        .toDouble();
    final backgroundRatio = isDark
        ? 0.545 / SettingsProvider.defaultChatInputBackgroundOpacityDark
        : 0.5296 / SettingsProvider.defaultChatInputBackgroundOpacityLight;
    final targetOpacity = backgroundImageActive
        ? configuredOpacity * backgroundRatio
        : configuredOpacity;
    final overlayAlpha = isDark ? (backgroundImageActive ? 0.09 : 0.07) : 0.02;
    final overlayTint = isDark
        ? theme.colorScheme.onSurface.withValues(alpha: overlayAlpha)
        : theme.colorScheme.primary.withValues(alpha: overlayAlpha);
    final baseAlpha = ((targetOpacity - overlayAlpha) / (1.0 - overlayAlpha))
        .clamp(0.0, 1.0)
        .toDouble();
    final base = theme.colorScheme.surface.withValues(alpha: baseAlpha);
    return Color.alphaBlend(overlayTint, base).withValues(alpha: targetOpacity);
  }

  bool _supportsImagesApiRouting(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final providerKey = widget.chatModelProviderKey;
    final modelId = widget.chatModelId;
    if (providerKey == null || modelId == null) {
      _imageModeModelKey = null;
      return false;
    }
    final cfg = settings.getProviderConfig(providerKey);
    final supported = ChatApiService.supportsOpenAIImagesApiRouting(
      cfg,
      modelId,
    );
    final nextKey = supported
        ? '${widget.conversationId ?? ''}::$providerKey::$modelId'
        : null;
    if (nextKey != _lastImageModeModelKey) {
      _dismissedImageModeModelKey = null;
      _lastImageModeModelKey = nextKey;
    }
    _imageModeModelKey = nextKey;
    if (_restoredRoutingChoice != null) {
      _dismissedImageModeModelKey = _restoredRoutingChoice! ? null : nextKey;
      _restoredRoutingChoice = null;
    }
    return supported;
  }

  bool get _imageModeActive {
    final key = _imageModeModelKey;
    return key != null && key != _dismissedImageModeModelKey;
  }

  bool get _allowImagesApiRouting {
    if (_restoredRoutingChoice != null) return _restoredRoutingChoice!;
    final key = _imageModeModelKey;
    return key == null || key != _dismissedImageModeModelKey;
  }

  bool get _hasDraftMedia => _images.isNotEmpty || _docs.isNotEmpty;
  bool get _hasUnreadyImages =>
      _images.any((image) => image.changingQuality) ||
      _processingImageIds.isNotEmpty ||
      _failedImageIds.isNotEmpty ||
      _pendingImagePasteIds.isNotEmpty ||
      _pendingTextPasteIds.isNotEmpty ||
      (_nativeOwner?.pending ?? 0) != 0;

  bool get _hasUnreadyAttachments =>
      _hasUnreadyImages ||
      _documentChecks.values.any(
        (check) => check.pending || check.error != null,
      );

  void _onNativeOwnerChanged() {
    if (mounted) setState(() {});
  }

  void _configureNativeOwner(BuildContext context) {
    final controller = _controller;
    if (controller is! MessageEditingController ||
        !controller.nativeInputEnabled) {
      return;
    }
    if (controller.isInputPaused) return;
    final settings = context.read<SettingsProvider>();
    var owner = _nativeOwner;
    if (owner == null ||
        owner.conversationId != widget.conversationId ||
        !identical(owner.document, controller)) {
      owner?.detachView();
      owner?.removeListener(_onNativeOwnerChanged);
      owner = _NativeComposerOwner(
        controller,
        _nativeMedia,
        widget.conversationId,
      );
      _nativeOwner = owner;
      owner.addListener(_onNativeOwnerChanged);
    }
    owner.config = settings.resolveImageCompressConfig();
    owner.longPasteAsFile = settings.longPasteAsFile;
    owner.longPasteThreshold = settings.longPasteAsFileThreshold;
    owner.submit = (snapshot) {
      unawaited(_handleSend(orderedValue: snapshot));
    };
    owner.escape = () {
      if (mounted && _isExpanded && _controller.value.composing.isCollapsed) {
        _setExpanded(false);
      }
    };
    final wide = MediaQuery.sizeOf(context).width >= AppBreakpoints.tablet;
    controller.configureOwner(
      onCommand: owner.command,
      onContent: owner.insertContent,
      enter: wide
          ? (settings.desktopSendShortcut == DesktopSendShortcut.ctrlEnter
                ? 'controlSend'
                : 'send')
          : 'newline',
      commands: const ['undo', 'redo', 'paste', 'escape', 'submit'],
    );
  }

  // Instance method for onChanged to avoid recreating the callback on every build
  void _onTextChanged(String _) => setState(() {});

  AppLocalizations? _usageLocalizations;
  String? _usageDraftConversationId;
  String? _usageDraftText;
  List<QuoteRef> _observedQuotes = const [];

  void _onQuoteEdits() {
    if (_controller is! QuoteEditingController) return;
    final next = (_controller as QuoteEditingController).quotes;
    if (listEquals(next, _observedQuotes)) return;
    _observedQuotes = next;
    if (mounted) setState(() {});
  }

  void _syncUsageDraft() {
    final l10n = _usageLocalizations;
    // A pending draft can restore from _bind during initState, before the
    // inherited locale is available. didChangeDependencies publishes it next.
    if (!mounted || l10n == null) return;
    final id = widget.conversationId;
    if (id == null || id.isEmpty) return;
    final text = _controller is QuoteEditingController
        ? formatQuotedMessage(
            _controller.text,
            (_controller as QuoteEditingController).quotes,
            quoteMarker: l10n.selectionQuoteMarker,
          )
        : _controller.text;
    if (_usageDraftConversationId == id && _usageDraftText == text) return;
    _usageDraftConversationId = id;
    _usageDraftText = text;
    context.read<ContextUsageService?>()?.updateDraft(id, text);
  }

  void _showImageLimitNotice(String message) {
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: message,
      type: NotificationType.warning,
      duration: const Duration(seconds: 3),
    );
  }

  /// AI Pilot：按“一条消息最多几张图”收下 [paths] 的前几张；超出时提示一次。
  List<String> _withinImageLimit(List<String> paths, {bool temporary = false}) {
    final kept = AipImageLimit.accepted(_images.length, paths.length);
    if (kept >= paths.length) return paths;
    final controller = widget.mediaController;
    if (controller != null) {
      controller._noticeImageLimit(kept);
    } else {
      _showImageLimitNotice(
        kept == 0
            ? AipImageLimit.fullMessage
            : AipImageLimit.trimmedMessage(kept),
      );
    }
    if (temporary) AipImageLimit.discardTemporary(paths.skip(kept));
    return paths.sublist(0, kept);
  }

  void _addImages(List<String> paths) {
    paths = _withinImageLimit(paths);
    if (paths.isEmpty) return;
    setState(() {
      _images.addAll(
        paths.map(
          (path) =>
              _DraftImage(id: _nextImageId++, path: path, sourcePath: path),
        ),
      );
    });
  }

  void _enqueueImages(
    List<String> paths,
    ImageCompressConfig config, {
    required bool deleteSourcesAfterProcessing,
    Map<int, ImageEditDocument> editsByIndex = const {},
  }) {
    paths = _withinImageLimit(paths, temporary: deleteSourcesAfterProcessing);
    if (paths.isEmpty) return;
    setState(() {
      for (final (index, path) in paths.indexed) {
        final image = _DraftImage(
          id: _nextImageId++,
          path: path,
          sourcePath: path,
          edits: editsByIndex[index] ?? const ImageEditDocument(),
        );
        if (deleteSourcesAfterProcessing) image.ownedFiles.add(path);
        _images.add(image);
        _processingImageIds.add(image.id);
        _imageProcessingQueue.add(
          _ImageProcessingTask(
            id: image.id,
            sourcePath: path,
            config: config,
            edits: image.edits,
            deleteSourceAfterProcessing: deleteSourcesAfterProcessing,
            target: widget.mediaController?.capture(),
          ),
        );
      }
    });
    _pumpImageProcessingQueue();
  }

  void _pumpImageProcessingQueue() {
    while (mounted &&
        _activeImageTasks < _maxConcurrentImageTasks &&
        _imageProcessingQueue.isNotEmpty) {
      final task = _imageProcessingQueue.removeFirst();
      if (!_processingImageIds.contains(task.id)) continue;
      _activeImageTasks++;
      unawaited(_processImage(task));
    }
  }

  Future<void> _processImage(_ImageProcessingTask task) async {
    UploadWrite? saved;
    String? originalPath;
    UploadWrite? sourceCopy;
    try {
      final dir =
          await (task.target?.uploadDirectory() ??
              AppDirectories.getUploadDirectory());
      final prepared = await ImageEditRenderer.prepareDraft(
        task.sourcePath,
        dir,
        task.config,
        task.edits,
        ownsSource: task.deleteSourceAfterProcessing,
        reuseSourceInPlace: task.target?.persistent ?? false,
      );
      sourceCopy = prepared?.source;
      originalPath = sourceCopy?.path;
      saved = prepared?.image;
    } catch (_) {
      saved = null;
    } finally {
      if (task.deleteSourceAfterProcessing &&
          originalPath != null &&
          originalPath != task.sourcePath &&
          widget.mediaController?.draftStore == null &&
          (saved == null ||
              !p.equals(
                p.normalize(p.absolute(task.sourcePath)),
                p.normalize(p.absolute(saved.path)),
              ))) {
        await _deleteTemporaryImageSource(task.sourcePath);
      }
      _activeImageTasks--;
    }
    final savedPath = saved?.path;

    final index = mounted
        ? _images.indexWhere((image) => image.id == task.id)
        : -1;
    final taskIsActive =
        index >= 0 &&
        _processingImageIds.contains(task.id) &&
        (task.target?._currentTarget ?? true);
    if (!taskIsActive) {
      final target = task.target;
      final files = [sourceCopy, saved].whereType<UploadWrite>();
      if (target != null && target.persistent) {
        target._replaceProcessedImage(
          task.sourcePath,
          savedPath,
          task.edits,
          originalPath: originalPath,
        );
        await _releaseReplacedImageFiles(target, [
          task.sourcePath,
          for (final write in files)
            if (!write.reused) write.path,
        ]);
      } else {
        for (final write in files) {
          if (!write.reused) await UploadDedupe.deleteIfUnshared(write.path);
        }
      }
      if (mounted) _pumpImageProcessingQueue();
      return;
    }

    setState(() {
      _processingImageIds.remove(task.id);
      for (final write in [sourceCopy, saved].whereType<UploadWrite>()) {
        if (!write.reused) {
          _images[index].ownedFiles.add(write.path);
        }
      }
      if (originalPath != null) _images[index].sourcePath = originalPath;
      if (savedPath == null) {
        if (originalPath != null) _images[index].path = originalPath;
        _failedImageIds.add(task.id);
      } else {
        _images[index].path = savedPath;
        _images[index].sourcePath = originalPath;
      }
    });
    if (task.target?.persistent == true && task.sourcePath != originalPath) {
      unawaited(_releaseReplacedImageFiles(task.target!, [task.sourcePath]));
    }
    _pumpImageProcessingQueue();
  }

  void _discardImageState(Iterable<int> ids) {
    final discarded = ids.toSet();
    final discardedQueuedTasks = _imageProcessingQueue
        .where((task) => discarded.contains(task.id))
        .toList(growable: false);
    _processingImageIds.removeAll(discarded);
    _failedImageIds.removeAll(discarded);
    _imageProcessingQueue.removeWhere((task) => discarded.contains(task.id));
    for (final task in discardedQueuedTasks) {
      if (task.deleteSourceAfterProcessing &&
          widget.mediaController?.draftStore == null) {
        unawaited(_deleteTemporaryImageSource(task.sourcePath));
      }
    }
  }

  void _clearImages() {
    final target = (widget.mediaController ?? _ownedNativeMedia).capture();
    final retired = _ownedImagePaths(target, _images);
    setState(() {
      _pendingImagePasteIds.clear();
      _discardImageState(_images.map((image) => image.id));
      _images.clear();
    });
    unawaited(_releaseReplacedImageFiles(target, retired));
  }

  /// Reconcile by file identity. Results from removed files, another draft or
  /// a different model/workspace route must never update the current cards.
  void _syncDocumentChecks({bool reset = false}) {
    if (reset) _documentChecks.clear();
    final needed = {
      for (final doc in _docs)
        if (widget.documentRoute.needsLocalText(doc)) doc.path: doc,
    };
    _documentChecks.removeWhere(
      (path, check) =>
          !needed.containsKey(path) ||
          needed[path]!.mime != check.file.mime ||
          needed[path]!.fileName != check.file.fileName,
    );
    for (final doc in needed.values) {
      _documentChecks.putIfAbsent(doc.path, () => _DocumentCheck(doc));
    }
    if (!_checkingDocuments && _documentChecks.isNotEmpty) {
      unawaited(_checkDocuments());
    }
  }

  Future<void> _checkDocuments() async {
    _checkingDocuments = true;
    try {
      while (mounted) {
        final check = _documentChecks.values
            .where((c) => c.pending)
            .firstOrNull;
        if (check == null) return;
        int? count;
        AttachmentReadError? error;
        try {
          final result = await (widget.mediaController ?? _ownedNativeMedia)
              .documentCache
              .read(check.file);
          if (result.truncated) count = result.count;
        } on AttachmentReadError catch (e) {
          error = e;
        }
        if (!mounted) return;
        if (!identical(_documentChecks[check.file.path], check)) continue;
        // Analysis is transient; don't schedule a draft write on completion.
        super.setState(() {
          check.pending = false;
          check.error = error;
          check.truncatedCount = count;
        });
      }
    } finally {
      _checkingDocuments = false;
    }
  }

  ComposerAttachmentNotice? _documentNotice(DocumentAttachment file) {
    final check = _documentChecks[file.path];
    final l = AppLocalizations.of(context)!;
    final error = check?.error;
    if (error != null) {
      return (
        label: error.shortMessage(l),
        detail: error.message(
          l,
          workspaceUnavailable:
              widget.documentRoute.workspaceBound &&
              !widget.documentRoute.workspaceFiles,
        ),
        failed: true,
      );
    }
    final count = check?.truncatedCount;
    return count == null
        ? null
        : (
            label: l.attachmentTruncatedCard,
            detail: l.attachmentTruncatedNotice(count),
            failed: false,
          );
  }

  void _addFiles(List<DocumentAttachment> docs) {
    if (docs.isEmpty) return;
    setState(() {
      _docs.addAll(docs);
      _syncDocumentChecks();
    });
  }

  void _clearFiles() {
    setState(() {
      _pendingTextPasteIds.clear();
      _docs.clear();
      _documentChecks.clear();
    });
  }

  void _restoreInput(ChatInputData input) {
    setState(() {
      _draftReplacementRevision++;
      _uiContext = input.uiContext;
      _abandonVoiceSession();
      _pendingImagePasteIds.clear();
      _pendingTextPasteIds.clear();
      _discardImageState(_images.map((image) => image.id));
      _images
        ..clear()
        ..addAll(
          input.imagePaths.map(
            (path) => _DraftImage(
              id: _nextImageId++,
              path: isRemoteOrDataUri(path)
                  ? path
                  : SandboxPathResolver.fix(path),
            ),
          ),
        );
      _docs
        ..clear()
        ..addAll(input.documents);
      _syncDocumentChecks(reset: true);
    });
  }

  ChatInputData _snapshotInput(String text) {
    return ChatInputData(
      text: text.trim(),
      imagePaths: [
        for (final image in _images)
          if (!_processingImageIds.contains(image.id) &&
              !_failedImageIds.contains(image.id))
            image.path,
      ],
      documents: List<DocumentAttachment>.of(_docs),
      allowImagesApiRouting: _allowImagesApiRouting,
      uiContext: _uiContext,
      quotes: _controller is QuoteEditingController
          ? (_controller as QuoteEditingController).quotes
          : const [],
    );
  }

  ComposerDraftInput _snapshotDraft(String text) => ComposerDraftInput(
    text: text,
    quotes: _controller is QuoteEditingController
        ? (_controller as QuoteEditingController).quotes
        : const [],
    selectionBase: _controller.selection.baseOffset,
    selectionExtent: _controller.selection.extentOffset,
    images: [
      for (final image in _images)
        DraftImage(
          path: image.path,
          sourcePath: image.sourcePath,
          sourceIsOriginal: image.sourceIsOriginal,
          edits: image.edits,
          quality: image.quality,
          customQuality: image.customQuality,
          processing: _processingImageIds.contains(image.id),
          failed: _failedImageIds.contains(image.id),
        ),
    ],
    documents: List.of(_docs),
    allowImagesApiRouting: _allowImagesApiRouting,
    uiContext: _uiContext,
  );

  void _restoreDraft(ComposerDraftInput input, {bool resetHistory = true}) {
    if (_controller case final QuoteEditingController quotes) {
      quotes.restore(
        TextEditingValue(
          text: input.text,
          selection: TextSelection(
            baseOffset: input.selectionBase < 0
                ? input.text.length
                : input.selectionBase.clamp(0, input.text.length),
            extentOffset: input.selectionExtent < 0
                ? input.text.length
                : input.selectionExtent.clamp(0, input.text.length),
          ),
        ),
        input.quotes,
      );
    }
    if (resetHistory) _resetInputHistory();
    final config = context
        .read<SettingsProvider>()
        .resolveImageCompressConfig();
    final documents = [
      for (final doc in input.documents)
        DocumentAttachment(
          path: isRemoteOrDataUri(doc.path)
              ? doc.path
              : SandboxPathResolver.resolveForIo(doc.path) ?? doc.path,
          fileName: doc.fileName,
          mime: doc.mime,
        ),
    ];
    _missingDocumentPaths
      ..clear()
      ..addAll(
        documents
            .where(
              (doc) =>
                  !isRemoteOrDataUri(doc.path) &&
                  !SandboxPathResolver.localFileExists(doc.path),
            )
            .map((doc) => doc.path),
      );
    setState(() {
      _draftReplacementRevision++;
      _uiContext = input.uiContext;
      if (resetHistory) {
        _abandonVoiceSession();
        _pendingImagePasteIds.clear();
        _pendingTextPasteIds.clear();
      }
      _discardImageState(_images.map((image) => image.id));
      _images.clear();
      for (final saved in input.images) {
        final path = SandboxPathResolver.fix(saved.path);
        final source = saved.sourcePath == null
            ? null
            : SandboxPathResolver.fix(saved.sourcePath!);
        final sourceAvailable = source != null && File(source).existsSync();
        final currentAvailable =
            isRemoteOrDataUri(path) || File(path).existsSync();
        final keepSource =
            source != null && (sourceAvailable || !currentAvailable);
        final image = _DraftImage(
          id: _nextImageId++,
          path: path,
          sourcePath: keepSource ? source : path,
          sourceIsOriginal: keepSource && saved.sourceIsOriginal,
          edits: keepSource ? saved.edits : const ImageEditDocument(),
          quality: saved.quality,
          customQuality: saved.customQuality,
        );
        _images.add(image);
        if (saved.failed || !currentAvailable) {
          _failedImageIds.add(image.id);
        } else if (saved.processing) {
          _processingImageIds.add(image.id);
          _imageProcessingQueue.add(
            _ImageProcessingTask(
              id: image.id,
              sourcePath: image.sourcePath ?? path,
              config: config,
              edits: image.edits,
              deleteSourceAfterProcessing: false,
              target: widget.mediaController?.capture(),
            ),
          );
        }
      }
      _docs
        ..clear()
        ..addAll(documents);
      _syncDocumentChecks(reset: resetHistory);
      _restoredRoutingChoice = input.allowImagesApiRouting;
    });
    _pumpImageProcessingQueue();
  }

  void _clearDraft() {
    final target = (widget.mediaController ?? _ownedNativeMedia).capture();
    final retired = _ownedImagePaths(target, _images);
    widget.mediaController?.sharedDraftAction.value = null;
    setState(() {
      _draftReplacementRevision++;
      _abandonVoiceSession();
      _uiContext = null;
      _controller.clear();
      _pendingImagePasteIds.clear();
      _pendingTextPasteIds.clear();
      _discardImageState(_images.map((image) => image.id));
      _images.clear();
      _docs.clear();
      _documentChecks.clear();
    });
    unawaited(_releaseReplacedImageFiles(target, retired));
  }

  void _removeImageAt(int index) {
    final target = (widget.mediaController ?? _ownedNativeMedia).capture();
    final retired = _ownedImagePaths(target, [_images[index]]);
    setState(() {
      final image = _images.removeAt(index);
      _discardImageState([image.id]);
    });
    unawaited(_releaseReplacedImageFiles(target, retired));
  }

  void _removeDocumentAt(int index) {
    setState(() {
      _docs.removeAt(index);
      _syncDocumentChecks();
    });
  }

  @override
  void initState() {
    super.initState();
    _controller = widget.controller ?? QuoteEditingController();
    _controller.addListener(_syncUsageDraft);
    _controller.addListener(_onQuoteEdits);
    widget.mediaController?._bind(this);
    if (widget.mediaController == null) _ownedNativeMedia._bind(this);
    widget.asrProvider?.addListener(_handleAsrChanged);
    // AI Pilot（0.2.4）：按住说话那一层只在“没在打字”时有，键盘收起 / 弹出要重画
    widget.focusNode?.addListener(_onHoldFocusChanged);
    WidgetsBinding.instance.addObserver(this);
    // AI Pilot：蓝牙耳机麦克风切不过去 / 途中断开时的提示（只有正在录音的这个输入栏显示）
    _aipBtMicNotices = AipAsrAudioCapture.notices.listen((notice) {
      if (!mounted || !_ownsVoiceSession) return;
      showAppSnackBar(
        context,
        message: notice.message,
        type: NotificationType.info,
        duration: const Duration(seconds: 4),
      );
    });
  }

  StreamSubscription<AipBtMicNotice>? _aipBtMicNotices;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l10n = AppLocalizations.of(context)!;
    if (identical(_usageLocalizations, l10n)) return;
    _usageLocalizations = l10n;
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncUsageDraft());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // When app resumes from background, suppress context menu briefly to avoid flickering
    if (state == AppLifecycleState.resumed) {
      _suppressContextMenu = true;
      // Only iOS needs this toolbar reset. Desktop must retain the focus
      // restored by Flutter after switching windows (for example, Alt+Tab).
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        widget.focusNode?.unfocus();
      }
      // Re-enable context menu after a short delay
      Future.delayed(const Duration(milliseconds: 300), () {
        if (mounted) {
          setState(() => _suppressContextMenu = false);
        }
      });
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      // When going to background, hide any open toolbar
      _suppressContextMenu = true;
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        widget.focusNode?.unfocus();
      }
      // AI Pilot：只在真的退到后台（paused）时停掉语音输入并提示；inactive 只是暂时失去焦点
      //（下拉通知栏、权限对话框、来电提示条），那时候不打断。
      if (state == AppLifecycleState.paused) {
        // 退到后台：进行中的“重试”也停掉（不在后台继续上传录音），提前录的那段丢掉
        _cancelRetry();
        _discardPrecapture();
      }
      if (_ownsVoiceSession &&
          (AipFeatures.voice || state == AppLifecycleState.paused)) {
        final hadSession = !AipFeatures.voice;
        _abandonVoiceSession();
        if (hadSession && mounted) {
          setState(() {});
          showAppSnackBar(
            context,
            message: AipAsrText.interrupted,
            type: NotificationType.info,
          );
        }
      }
    }
  }

  @override
  void dispose() {
    // Multi-selection temporarily removes the widget. Retain its complete
    // draft before clearing processing/failure state for disposed image tasks.
    widget.mediaController?._unbind(this);
    if (widget.mediaController == null) _ownedNativeMedia._unbind(this);
    _nativeOwner?.detachView();
    _nativeOwner?.removeListener(_onNativeOwnerChanged);
    _controller.removeListener(_syncUsageDraft);
    _controller.removeListener(_onQuoteEdits);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_aipBtMicNotices?.cancel());
    _stopVoiceLevelSampling();
    final asr = widget.asrProvider;
    asr?.removeListener(_handleAsrChanged);
    widget.focusNode?.removeListener(_onHoldFocusChanged);
    // 按住说话时 keepAliveOnCancel 开着：识别那边取消只放手、不关麦，这里得自己关
    //（输入栏被移除 / 换页时没人再能关它）
    _dropVoiceEarly();
    if (_ownsVoiceSession && asr != null) unawaited(asr.cancel());
    for (final timer in _repeatTimers.values) {
      try {
        timer?.cancel();
      } catch (_) {}
    }
    _repeatTimers.clear();
    _pendingImagePasteIds.clear();
    _pendingTextPasteIds.clear();
    _discardImageState(_images.map((image) => image.id));
    _imageProcessingQueue.clear();
    _processingImageIds.clear();
    _failedImageIds.clear();
    // A host told the composer is expanded must hear it ended, or it keeps
    // ignoring the input bar's height after this one is replaced.
    if (!_expandController.isDismissed) widget.onExpandedChanged?.call(false);
    _expandProgress.dispose();
    _expandController.dispose();
    if (widget.controller == null) {
      _controller.dispose();
    }
    _voiceLevelsVersion.dispose();
    _holdTimer?.cancel();
    _holdDoneTimer?.cancel();
    _holdFadeTimer?.cancel();
    _holdSecondsTimer?.cancel();
    _micHoldTimer?.cancel();
    _holdToastTimer?.cancel();
    _discardPrecapture();
    _cancelRetry();
    _hideHoldToast();
    _hideHoldPanel();
    _holdSeconds.dispose();
    _holdUi.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ChatInputBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.documentRoute != widget.documentRoute ||
        oldWidget.conversationId != widget.conversationId) {
      _syncDocumentChecks(reset: true);
    }
    final previousConversationId = oldWidget.conversationId;
    final nextConversationId = widget.conversationId;
    if (previousConversationId != nextConversationId) {
      _nativeOwner?.detachView();
      if (widget.mediaController == null) _ownedNativeMedia._localInputEpoch++;
    }
    if (previousConversationId != nextConversationId) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncUsageDraft());
    }
    if (previousConversationId != null &&
        nextConversationId != null &&
        previousConversationId != nextConversationId) {
      // The composer is reused across conversations (stable GlobalKey). A
      // submit that is still awaiting onSend must not lock the next chat.
      _submitSerial++;
      _isSubmitting = false;
      _draftReplacementRevision++;
      _abandonVoiceSession();
    }
    if (!identical(oldWidget.focusNode, widget.focusNode)) {
      oldWidget.focusNode?.removeListener(_onHoldFocusChanged);
      widget.focusNode?.addListener(_onHoldFocusChanged);
    }
    if (!identical(oldWidget.asrProvider, widget.asrProvider)) {
      _stopVoiceLevelSampling();
      oldWidget.asrProvider?.removeListener(_handleAsrChanged);
      if (_ownsVoiceSession && oldWidget.asrProvider != null) {
        unawaited(oldWidget.asrProvider!.cancel());
        final original = _voiceBaseValue;
        if (original != null) _controller.value = original;
        _voiceBaseValue = null;
        _ownsVoiceSession = false;
        _dropVoiceEarly();
        _finishingVoice = false;
        _voiceLevels.clear();
      }
      widget.asrProvider?.addListener(_handleAsrChanged);
    }
  }

  String _hint(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    // AI Pilot（0.2.4）：能按住说话、还没用过时，输入框里先给一句引导
    if (_holdHintActive) return holdTalkHint;
    // AI Pilot（0.2.10）：手机单行胶囊的占位文案
    if (AipFeatures.voiceInput && !AipFeatures.voice && _isCapsuleLayout(context)) {
      return capsuleHint;
    }
    return l10n.chatInputBarHint;
  }

  static const String holdTalkHint = '按住 说话，松开 发送，上滑 取消';
  static const String capsuleHint = '发消息或按住说话…';
  bool _holdHintActive = false;

  // ---------------------------------------------------------------------------
  // Expanded editing
  // ---------------------------------------------------------------------------

  /// True from the moment expansion starts until the collapse animation ends.
  bool get _expandedLayout => _isExpanded || !_expandController.isDismissed;

  RenderEditable? _findRenderEditable() {
    RenderEditable? found;
    void visit(RenderObject node) {
      if (found != null) return;
      if (node is RenderEditable) {
        found = node;
        return;
      }
      node.visitChildren(visit);
    }

    final root = _textAreaKey.currentContext?.findRenderObject();
    if (root != null) visit(root);
    return found;
  }

  /// AI Pilot（0.2.10）：手机上的单行胶囊布局（桌面平台即使窗口窄也沿用原来的两行布局）。
  bool _isCapsuleLayout(BuildContext context) =>
      !PlatformUtils.isDesktopTarget &&
      MediaQuery.sizeOf(context).width < AppBreakpoints.tablet;

  /// Offers expansion once the collapsed field wraps onto a third line.
  void _scheduleExpandCheck() {
    if (_expandCheckScheduled) return;
    _expandCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _expandCheckScheduled = false;
      if (!mounted || _expandedLayout) return;
      if (_longEditorKey.currentState?.usesLineEditor ?? false) {
        if (!_canExpand) setState(() => _canExpand = true);
        return;
      }
      final editable = _findRenderEditable();
      if (editable == null || !editable.hasSize) return;
      // Judge the text at the width it has while the button is shown. The
      // button narrows the field, and a long unbreakable word can then wrap
      // onto fewer lines, so measuring the current width would let the
      // button toggle itself on and off every frame.
      // 折叠时右侧留白：胶囊是 4，原来的布局是 AppSpacing.md
      final collapsedRight =
          mounted && _isCapsuleLayout(context) ? 4.0 : AppSpacing.md;
      final buttonWidth = _canExpand
          ? editable.size.width
          : editable.size.width -
                (_expandButtonExtent + AppSpacing.xs - collapsedRight);
      // With the button already present, the field has exactly buttonWidth.
      // Reuse its completed layout instead of shaping the whole draft again.
      // Only the initial probe needs to measure the hypothetical narrower field.
      final height = _canExpand
          ? editable.size.height + editable.maxScrollExtent
          : editable.getMaxIntrinsicHeight(buttonWidth);
      final canExpand = height > editable.preferredLineHeight * 2.5;
      if (canExpand != _canExpand) setState(() => _canExpand = canExpand);
    });
  }

  void _setExpanded(bool expanded) {
    if (expanded == _isExpanded) return;
    // The field keeps focus across the toggle, so a context menu would stay
    // open while the text under it jumps.
    ContextMenuController.removeAny();
    _longEditorKey.currentState?.hideToolbar();
    final composer = _composerKey.currentContext?.findRenderObject();
    final textArea = _textAreaKey.currentContext?.findRenderObject();
    final editable = _findRenderEditable();
    if (composer is RenderBox &&
        composer.hasSize &&
        textArea is RenderBox &&
        textArea.hasSize &&
        editable != null &&
        editable.hasSize) {
      if (!expanded) {
        // Animate back to exactly the height the collapsed field will take
        // for the current text, which may differ from where expansion began.
        final line = editable.preferredLineHeight;
        final collapsedText = editable
            .getMaxIntrinsicHeight(editable.size.width)
            .clamp(line, line * _collapsedMaxLines);
        _expandFromHeight =
            composer.size.height -
            textArea.size.height +
            _textAreaChrome +
            collapsedText;
      } else if (_expandController.isDismissed) {
        _expandFromHeight = composer.size.height;
        _textAreaChrome = textArea.size.height - editable.size.height;
      }
    } else if (composer is RenderBox &&
        composer.hasSize &&
        textArea is RenderBox &&
        textArea.hasSize &&
        (_longEditorKey.currentState?.usesLineEditor ?? false)) {
      final collapsedText =
          _longEditorKey.currentState!.preferredLineHeight * _collapsedMaxLines;
      if (!expanded) {
        _expandFromHeight =
            composer.size.height -
            textArea.size.height +
            _textAreaChrome +
            collapsedText;
      } else if (_expandController.isDismissed) {
        _expandFromHeight = composer.size.height;
        _textAreaChrome = textArea.size.height - collapsedText;
      }
    }
    if (expanded && _expandController.isDismissed) {
      widget.onExpandedChanged?.call(true);
    }
    setState(() => _isExpanded = expanded);
    if (expanded) {
      _expandController.forward();
      widget.focusNode?.requestFocus();
    } else {
      _expandController.reverse();
    }
  }

  void _handleExpandStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed) {
      _ensureCaretVisible();
    } else if (status == AnimationStatus.dismissed) {
      setState(() {});
      widget.onExpandedChanged?.call(false);
    }
  }

  void _handleExpandedPop(bool didPop, Object? _) {
    // An open drawer's own PopScope takes this back press; Flutter notifies
    // every PopScope, so collapsing too would spend one press on two things.
    if (didPop || !(_hostDrawer?.isClosed ?? true)) return;
    _setExpanded(false);
  }

  // ---------------------------------------------------------------------------
  // Voice input
  // ---------------------------------------------------------------------------

  bool _modelAcceptsAudio(SettingsProvider settings) {
    // AI Pilot：录音只用来转文字，不当音频附件发给模型
    if (!AipFeatures.voiceAsAudio) return false;
    final providerKey = widget.chatModelProviderKey;
    final modelId = widget.chatModelId;
    if (providerKey == null || modelId == null) return false;
    return acceptsNativeAudioInput(
      settings.getProviderConfig(providerKey),
      modelId,
    );
  }

  /// 按住时手指的位置 → 落在哪个区：按画出来的弧形胶囊的形状判定（见 [holdZoneAt]）。
  /// 两枚胶囊的位置固定（[holdCancelCenter] / [holdToTextCenter]），跟手指按下的位置无关。
  /// 0.2.12：键盘还没收完（viewInsets > 0）时浮层的弧带 / 胶囊整体上抬，命中区跟着抬同样的高度。
  _HoldZone _zoneFor(Offset global) {
    if (_voiceHoldY == null || _voiceHoldX == null) return _HoldZone.none;
    final size = MediaQuery.sizeOf(context);
    // 键盘高度从根 View 取：Scaffold 会把 body 里 MediaQuery 的 viewInsets 扣掉，
    // 而浮层在根 Overlay 里（看到的是完整键盘高度），两边的命中区 / 画出来的位置要对得上。
    final view = View.of(context);
    final inset = view.viewInsets.bottom / view.devicePixelRatio;
    // 0.2.12（复评 P2-4）：浮层底部按 max(键盘高度, 系统导航条高度) 抬，命中区跟画出来的胶囊一致。
    final systemInset = view.viewPadding.bottom / view.devicePixelRatio;
    return holdZoneAt(
      global,
      size.width,
      size.height,
      insetBottom: math.max(inset, systemInset),
    );
  }

  void _voiceMove(PointerMoveEvent event) {
    if (event.pointer != _voicePress || _voiceHoldY == null) return;
    final zone = _zoneFor(event.position);
    if (_holdZone == zone) return;
    _holdZone = zone;
    // 触感：进“取消”区重一点，进“转文字”区轻一点
    if (zone == _HoldZone.cancel) {
      unawaited(HapticFeedback.mediumImpact());
    } else if (zone == _HoldZone.toText) {
      unawaited(HapticFeedback.selectionClick());
    }
    _holdUi.value++;
    setState(() {});
  }

  /// 0.2.12：进入按住说话时立刻把键盘收起来。
  /// 输入框空着但键盘开着（刚点过输入框在打字）时也能长按进入按住说话：先拿掉焦点，
  /// 再明确让系统收一次输入法（有的安卓输入法在焦点刚变化 / 手势中不会跟着收）。
  /// 松手发送 / 取消不会再把焦点要回来；只有滑到「编辑」才回焦继续改字（见 [_finishVoiceInput]）。
  void _dismissKeyboardForHold() {
    final focus = widget.focusNode;
    if (focus != null && focus.hasFocus) focus.unfocus();
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary.hasFocus && primary is! FocusScopeNode) {
      primary.unfocus();
    }
    unawaited(
      SystemChannels.textInput
          .invokeMethod<void>('TextInput.hide')
          .catchError((Object _) {}),
    );
  }

  /// 长按识别出来了：开始录音、弹出大面板。[_voicePress] 是按下的那根手指。
  void _beginHold(Offset global) {
    final pointer = _voicePress;
    if (pointer == null || _ownsVoiceSession || _voiceHoldY != null) return;
    _dismissKeyboardForHold();
    // 0.2.13：上一次的收尾（“已发送 / 已转成文字”停留、取消碎裂 / 淡出）还没走完就又按住：
    // 先把旧面板和它的定时器收掉，免得旧状态留在新浮层上、或者旧定时器把新浮层收掉。
    _endHoldTransition();
    _voiceHoldY = global.dy;
    _voiceHoldX = global.dx;
    _holdZone = _HoldZone.none;
    _holdShatter = false;
    _holdShatterText = '';
    _holdFrozenText = null;
    _holdFrozenZone = null;
    // 0.2.13：新一次按住：识别服务里上一次定稿的文字先清掉，浮层刚出现时显示空态“说话中…”，
    // 不能先闪一下上一次的识别结果（新会话真正开始后 [_holdTranscriptLive] 才放行实时文字）。
    _holdTranscriptLive = false;
    widget.asrProvider?.clearTranscript();
    // 计时从手指按下就开始了（[_notePress]）；没经过按下的入口时从这里补算
    if (_holdTimer == null && !_holdLongEnough) {
      _holdTimer = Timer(holdMinDuration, () => _holdLongEnough = true);
    }
    unawaited(HapticFeedback.mediumImpact());
    try {
      unawaited(context.read<SettingsProvider>().markAipHoldTalkHintSeen());
    } catch (_) {}
    _holdSecondsTimer?.cancel();
    _holdSeconds.value = 0;
    _holdSecondsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _voiceHoldY == null) return;
      _holdSeconds.value++;
      if (_holdSeconds.value >= holdAutoSendSeconds) _autoReleaseHold();
    });
    _showHoldPanel();
    setState(() {});
    unawaited(
      _startVoiceInput(heldPointer: pointer).whenComplete(() {
        // 没开始成（没密钥、没权限、正在回复……）而手指还按着：面板收起来
        if (mounted && !_ownsVoiceSession && _voiceHoldY != null) {
          _endHoldUi();
        }
      }),
    );
  }

  bool? _holdFocus;
  void _onHoldFocusChanged() {
    final focused = widget.focusNode?.hasFocus;
    if (focused == _holdFocus || !mounted) return;
    _holdFocus = focused;
    setState(() {});
  }

  void _endHoldUi({bool keepPanel = false}) {
    _voiceHoldY = null;
    _voiceHoldX = null;
    _holdZone = _HoldZone.none;
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdSecondsTimer?.cancel();
    _holdSecondsTimer = null;
    _holdSeconds.value = 0;
    if (!keepPanel) _endHoldTransition();
    if (mounted) setState(() {});
  }

  /// 取消 / 太短：面板快速淡出（[holdCancelFade]）再收掉，收掉之后才做 [after]（比如弹“说话时间太短”）。
  void _beginHoldCancelFade({VoidCallback? after}) {
    _holdFadeTimer?.cancel();
    if (_holdPanel == null) {
      _endHoldTransition();
      after?.call();
      return;
    }
    _holdFadeMs = holdCancelFade.inMilliseconds;
    _holdFading = true;
    _holdUi.value++;
    _holdFadeTimer = Timer(holdCancelFade, () {
      _holdFadeTimer = null;
      _endHoldTransition();
      after?.call();
    });
  }

  /// 太短：面板先收起，再弹微信式居中提示（两者不同时出现）。
  void _holdTooShort() {
    unawaited(HapticFeedback.lightImpact());
    // 手指已经松了：按住状态先清掉（不然下一次按住会被当成“还按着”），面板留着走淡出
    _holdFrozenZone = _holdZone;
    _holdFrozenText = (widget.asrProvider?.transcript ?? '').trim();
    _endHoldUi(keepPanel: true);
    unawaited(_cancelVoiceInput(keepPanel: true));
    _beginHoldCancelFade(after: () => _showHoldToast('说话时间太短'));
  }

  /// 上滑取消：面板收掉，不提示、不发送。
  /// 0.2.11：气泡里有文字时先播“文字碎裂飘散”（[holdShatter]，约 380ms），气泡同步收起；
  /// 没有文字就按原来的快速淡出（[holdCancelFade]）。文字和区域在收尾期间冻结，
  /// 不会因为识别会话被取消而闪成“说话中…”或跳回“松手 发送”。
  void _holdCancelled() {
    unawaited(HapticFeedback.selectionClick());
    final text = (widget.asrProvider?.transcript ?? '').trim();
    _holdFrozenZone = _HoldZone.cancel;
    _holdFrozenText = text;
    _endHoldUi(keepPanel: true);
    if (_holdPanel != null && text.isNotEmpty) {
      _holdShatterText = text;
      _holdShatter = true;
      _holdFading = false;
      _holdFadeMs = ChatInputBar.debugHoldShatter.inMilliseconds;
      _holdUi.value++;
      _holdFadeTimer?.cancel();
      _holdFadeTimer = Timer(
        ChatInputBar.debugHoldShatter + const Duration(milliseconds: 40),
        () {
          _holdFadeTimer = null;
          _endHoldTransition();
        },
      );
      unawaited(_cancelVoiceInput(keepPanel: true));
      return;
    }
    _beginHoldCancelFade();
    unawaited(_cancelVoiceInput(keepPanel: true));
  }

  /// 说到 60 秒上限（[holdAutoSendSeconds] 秒时触发）：自动按“松手”处理，后面手指抬起不再算数。
  void _autoReleaseHold() {
    if (_voiceHoldY == null) return;
    _voicePress = null;
    final zone = _holdZone;
    final longEnough = _holdLongEnough;
    _holdLongEnough = false;
    if (!_ownsVoiceSession) {
      _endHoldUi();
      return;
    }
    if (zone == _HoldZone.cancel) {
      _endHoldUi();
      unawaited(_cancelVoiceInput());
      return;
    }
    if (!longEnough ||
        (widget.asrProvider?.isListening != true && _voiceEarly == null)) {
      _endHoldUi();
      unawaited(_cancelVoiceInput());
      return;
    }
    unawaited(HapticFeedback.lightImpact());
    _beginHoldRelease(
      sendAfter: zone == _HoldZone.none,
      editAfter: zone == _HoldZone.toText,
    );
  }

  /// 松手后进入过渡：面板留着，先显示“正在发送…”。
  void _beginHoldRelease({required bool sendAfter, required bool editAfter}) {
    _holdDoneToText = editAfter;
    // 松手那一刻已经出来的字先留着，等最后一句定稿再换
    _holdDoneText = (widget.asrProvider?.transcript ?? '').trim();
    _holdShatter = false;
    _holdShatterText = '';
    _holdFrozenText = null;
    _holdFrozenZone = null;
    _holdFading = false;
    _holdFadeMs = holdDoneFade.inMilliseconds;
    _holdDone = _HoldDone.sending;
    _holdUi.value++;
    _endHoldUi(keepPanel: true);
    unawaited(_finishHold(sendAfter: sendAfter, editAfter: editAfter));
  }

  /// 过渡到“已发送 / 已转成文字”：停 [holdDoneShow] 让用户看清，再淡出收掉面板。
  void _markHoldDone(_HoldDone value) {
    if (_holdDone != _HoldDone.sending) return;
    _holdDone = value;
    _holdFading = false;
    _holdFadeMs = holdDoneFade.inMilliseconds;
    _holdUi.value++;
    _holdDoneTimer?.cancel();
    _holdDoneTimer = Timer(ChatInputBar.debugHoldDoneShow, () {
      if (!mounted) {
        _endHoldTransition();
        return;
      }
      _holdFadeMs = holdDoneFade.inMilliseconds;
      _holdFading = true;
      _holdUi.value++;
      _holdDoneTimer = Timer(holdDoneFade, _endHoldTransition);
    });
  }

  /// 收掉松手过渡（正常淡出结束、取消、出错都走这里）。
  void _endHoldTransition() {
    _holdDoneTimer?.cancel();
    _holdDoneTimer = null;
    _holdFadeTimer?.cancel();
    _holdFadeTimer = null;
    _holdFadeMs = holdDoneFade.inMilliseconds;
    final had = _holdDone != _HoldDone.none || _holdPanel != null;
    _holdDone = _HoldDone.none;
    _holdDoneToText = false;
    _holdFading = false;
    _holdDoneText = '';
    _holdShatter = false;
    _holdShatterText = '';
    _holdFrozenText = null;
    _holdFrozenZone = null;
    _holdTranscriptLive = false;
    _hideHoldPanel();
    if (had && mounted) setState(() {});
  }

  /// 微信式的居中深色小提示（如“说话时间太短”），淡入、停一会儿、淡出。
  void _showHoldToast(String message) {
    if (!mounted) return;
    _hideHoldToast();
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) {
      showAppSnackBar(
        context,
        message: message,
        type: NotificationType.warning,
        duration: const Duration(seconds: 2),
      );
      return;
    }
    final entry = OverlayEntry(
      builder: (_) => _HoldToast(
        message: message,
        show: holdToastShow,
        fade: holdToastFade,
      ),
    );
    _holdToast = entry;
    overlay.insert(entry);
    _holdToastTimer = Timer(
      holdToastShow + holdToastFade + const Duration(milliseconds: 40),
      _hideHoldToast,
    );
  }

  void _hideHoldToast() {
    _holdToastTimer?.cancel();
    _holdToastTimer = null;
    final entry = _holdToast;
    _holdToast = null;
    if (entry == null) return;
    try {
      entry.remove();
    } catch (_) {}
    entry.dispose();
  }

  void _voiceRelease(PointerEvent event) {
    if (event.pointer != _voicePress) return;
    _voicePress = null;
    if (_voiceHoldY == null) {
      // 只是点了一下（没按到开始录音）：计时作废，提前录的那段整段丢掉（不上传）
      _holdTimer?.cancel();
      _holdTimer = null;
      _holdLongEnough = false;
      _discardPrecapture();
      return;
    }
    final zone = event is PointerCancelEvent
        ? _HoldZone.cancel
        : _zoneFor(event.position);
    final longEnough = _holdLongEnough;
    _holdLongEnough = false;
    if (_finishingVoice) {
      _endHoldUi();
      return;
    }
    if (_holdNetFailed) {
      // 按着的时候就连不上（飞行模式等）：本机录到松手 + 尾音，再用完整录音给“重试”
      if (zone == _HoldZone.cancel) {
        _endHoldUi();
        _holdCancelled();
        return;
      }
      if (!longEnough) {
        _endHoldUi();
        _holdTooShort();
        return;
      }
      _endHoldUi();
      unawaited(HapticFeedback.lightImpact());
      unawaited(_finishHoldOffline());
      return;
    }
    if (!_ownsVoiceSession) {
      _endHoldUi();
      // 按着的时候识别已经被结束了（服务那边停了、额度 / 时长到了）：说清楚为什么没发
      if (zone != _HoldZone.cancel && _controller.text.trim().isNotEmpty) {
        _holdNotice('识别已结束，文字留在输入框，未发送');
      }
      return;
    }
    if (zone == _HoldZone.cancel) {
      _holdCancelled();
      return;
    }
    if (!longEnough) {
      _holdTooShort();
      return;
    }
    if (widget.asrProvider?.isListening != true && _voiceEarly == null) {
      // 还没连上就松手了，而且是连上才开始录的：什么都没录到
      _endHoldUi();
      unawaited(_cancelVoiceInput());
      _reportNoSpeech();
      return;
    }
    // 松手发送 / 转文字：轻触感 + 面板留在原地显示“正在发送… / 正在转文字…”
    unawaited(HapticFeedback.lightImpact());
    _beginHoldRelease(
      sendAfter: zone == _HoldZone.none,
      editAfter: zone == _HoldZone.toText,
    );
  }

  /// 按住说话松手（发送 / 转文字）：再录 [holdTail]（尾音），还没连上就等连上
  /// （这段时间说的话都在本机存着），然后结束，最多再等 [holdFinalWait] 拿最后一句。
  Future<void> _finishHold({
    required bool sendAfter,
    required bool editAfter,
  }) async {
    final serial = _voiceSessionSerial;
    bool gone() =>
        !mounted || serial != _voiceSessionSerial || !_ownsVoiceSession;
    // 这段时间按钮都不能点（和“正在结束”一样）
    _finishingVoice = true;
    _voiceFinishingLabel = sendAfter ? '正在发送…' : '正在转文字…';
    setState(() {});
    await Future<void>.delayed(holdTail);
    final early = _voiceEarly;
    if (early != null) {
      // 松手 + 尾音：麦克风就停，之后不再录；只等连接、把已录的送完
      early.keepAliveOnCancel = false;
      await early.endInput();
    }
    final starting = _voiceStarting;
    if (!gone() && starting != null) {
      await starting
          .timeout(const Duration(seconds: 4), onTimeout: () {})
          .catchError((Object _) {});
    }
    if (gone()) return;
    _finishingVoice = false;
    _voiceFinishingLabel = null;
    final asr = widget.asrProvider;
    if (asr?.isListening != true) {
      _endHoldTransition();
      if (asr != null && !asr.isActive) {
        // 识别自己结束了（服务那边停了）：和平常一样处理（文字留着、给提示）
        _handleAsrChanged();
      } else {
        // 一直没连上：这次不发，录音留着给“重试”
        final audio = _voiceEarly?.takeRecording();
        unawaited(_cancelVoiceInput());
        _offerRetry(audio, holdNetworkFailed);
      }
      return;
    }
    await _finishVoiceInput(
      sendAfter: sendAfter,
      finalWait: holdFinalWait,
      editAfter: editAfter,
    );
  }

  /// 按着的时候连不上：松手 + 尾音后停麦克风，用完整录音给“重试”。
  Future<void> _finishHoldOffline() async {
    final serial = _voiceSessionSerial;
    bool gone() =>
        !mounted || serial != _voiceSessionSerial || !_ownsVoiceSession;
    _finishingVoice = true;
    _voiceFinishingLabel = '正在发送…';
    setState(() {});
    await Future<void>.delayed(holdTail);
    final early = _voiceEarly;
    if (early != null) {
      early.keepAliveOnCancel = false;
      await early.endInput();
    }
    if (gone()) return;
    _finishingVoice = false;
    _voiceFinishingLabel = null;
    _holdNetFailed = false;
    final audio = early?.takeRecording();
    // 0.2.12：断线前已经出来的半句留在输入框里；重试成功后整段换掉它（不接在后面重复）
    final base = _voiceBaseValue?.text;
    final partial = widget.asrProvider?.transcript.trim() ?? '';
    _stopVoiceLevelSampling();
    _voiceBaseValue = null;
    _ownsVoiceSession = false;
    _dropVoiceEarly();
    _voiceLevels.clear();
    setState(() {});
    _offerRetry(audio, holdNetworkFailed, base: base, partial: partial);
  }

  void _showHoldPanel() {
    if (_holdPanel != null) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final asr = widget.asrProvider;
    final entry = OverlayEntry(
      builder: (_) => IgnorePointer(
        child: ListenableBuilder(
          listenable: Listenable.merge([
            _holdUi,
            _holdSeconds,
            ?asr,
          ]),
          builder: (context, _) => _HoldToTalkPanel(
            zone: _holdFrozenZone ?? _holdZone,
            transcript: _holdShatter
                ? _holdShatterText
                : _holdFrozenText ??
                      (_holdDone == _HoldDone.none
                          ? (_holdTranscriptLive ? asr?.transcript ?? '' : '')
                          : _holdDoneText),
            shatter: _holdShatter,
            levels: _voiceLevels,
            levelsVersion: _voiceLevelsVersion,
            done: _holdDone,
            toText: _holdDoneToText,
            fading: _holdFading,
            fadeMs: _holdFadeMs,
            seconds: _holdSeconds.value,
          ),
        ),
      ),
    );
    _holdPanel = entry;
    overlay.insert(entry);
  }

  void _hideHoldPanel() {
    final entry = _holdPanel;
    _holdPanel = null;
    if (entry == null) return;
    try {
      entry.remove();
    } catch (_) {}
    entry.dispose();
  }

  /// 空输入框上的一层：短按照常把光标放进输入框（弹键盘 / 保持键盘），按住开始说话。
  /// 0.2.12：输入框空着时，键盘开着（聚焦在打字）也保留这一层——用户点了输入框弹出键盘后
  /// 想按住说话，长按照样进入按住说话，并在 [_beginHold] 里立刻收起键盘（之前聚焦就拆层，
  /// 长按落到输入框的选字 / 粘贴手势上，键盘收不回去）。输入框有字时仍不加层，长按照旧是选字 / 粘贴。
  /// 读屏打开时两行布局不加这一层（读屏用麦克风按钮：点一下开始、点“完成”）。
  bool _holdLayerWanted(bool showVoiceInput) {
    if (_voiceHoldY != null) return true; // 按着的时候不能拆掉，否则这次手势就丢了
    if (!AipFeatures.voiceInput || AipFeatures.voice) return false;
    // AI Pilot（0.2.10）：AI 正在思考 / 输出时也能按住说话（发送走排队逻辑）。
    if (!showVoiceInput || _composerLocked) return false;
    if (_ownsVoiceSession || _controller.text.isNotEmpty) return false;
    // 没传 focusNode（判断不了是不是在打字）就不加这一层，免得盖住长按粘贴
    final focus = widget.focusNode;
    if (focus == null) return false;
    // 0.2.11：读屏打开时，两行布局（平板 / 桌面）用麦克风按钮，不加按住说话层；
    // 手机胶囊已经删掉了麦克风按钮，读屏用户改用长按输入区（双击并按住）——这一层照样保留。
    if (MediaQuery.maybeAccessibleNavigationOf(context) == true &&
        !_isCapsuleLayout(context)) {
      return false;
    }
    return true;
  }

  Widget _buildHoldLayer() {
    return Listener(
      key: const ValueKey('aip-hold-layer'),
      behavior: HitTestBehavior.opaque,
      onPointerDown: _notePress,
      onPointerMove: _voiceMove,
      onPointerUp: _voiceRelease,
      onPointerCancel: _voiceRelease,
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: <Type, GestureRecognizerFactory>{
          TapGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                () => TapGestureRecognizer(debugOwner: this),
                (t) => t.onTap = () {
                  final editor = _longEditorKey.currentState;
                  if (editor != null) {
                    editor.requestFocus();
                  } else {
                    widget.focusNode?.requestFocus();
                  }
                },
              ),
          LongPressGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(
                  duration: const Duration(milliseconds: 300),
                  debugOwner: this,
                ),
                (t) => t.onLongPressStart = (d) => _beginHold(d.globalPosition),
              ),
        },
      ),
    );
  }

  /// AI Pilot（0.2.10）：手机上的单行圆角胶囊输入栏（豆包式）：
  /// 左：+（加图 / 附件 / 更多工具）；中间：文本输入（空着时整块可长按按住说话）；
  /// 右：发送（生成中没有输入时变停止；有输入时还是发送，走排队）。
  /// 0.2.11：发送箭头左边原来的麦克风按钮删掉了（用户反馈没用）——按住说话仍在输入区上，
  /// 点按式语音输入只在平板 / 桌面的两行布局保留（见 [_voiceButton]）。
  Widget _buildCapsuleRow(
    BuildContext context,
    ThemeData theme, {
    required Widget editor,
    bool dense = false,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final hasInput =
        _controller.text.trim().isNotEmpty ||
        _images.isNotEmpty ||
        _docs.isNotEmpty ||
        _uiContext != null;
    return Row(
      key: const ValueKey('actions'),
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (widget.showMoreButton)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4),
            child: _CompactIconButton(
              key: const ValueKey('aip-capsule-add'),
              tooltip: l10n.chatInputBarMoreTooltip,
              icon: Lucide.Plus,
              dense: dense,
              active: widget.moreOpen,
              onTap: _composerLocked ? null : widget.onMore,
              childBuilder: (c) => AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                transitionBuilder: (child, anim) => RotationTransition(
                  turns: Tween<double>(begin: 0.85, end: 1).animate(anim),
                  child: FadeTransition(opacity: anim, child: child),
                ),
                child: Icon(
                  widget.moreOpen ? Lucide.X : Lucide.Plus,
                  key: ValueKey(widget.moreOpen ? 'close' : 'add'),
                  size: 20,
                  color: c,
                ),
              ),
            ),
          ),
        Expanded(child: editor),
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 6),
          child: _CompactSendButton(
            dense: dense,
            enabled: hasInput && !_composerLocked && !_hasUnreadyAttachments,
            loading: widget.loading && (!hasInput || _composerLocked),
            onSend: _handleSend,
            onLongPress: widget.onLongPressSend == null
                ? null
                : () async {
                    final go = await widget.onLongPressSend!();
                    if (go && mounted) {
                      await _handleSend();
                    }
                  },
            onStop: widget.loading ? widget.onStop : null,
            color: theme.colorScheme.primary,
            icon: Lucide.ArrowUp,
            tooltip: widget.sendButtonTooltip,
          ),
        ),
      ],
    );
  }

  Widget _voiceButton(BuildContext context) {
    // AI Pilot（0.2.10）：生成中也保持可用（松手发送会进队列，等这一轮答完再发）。
    final enabled = !_composerLocked;
    final label = AppLocalizations.of(context)!.chatInputBarVoiceInputTooltip;
    if (AipFeatures.voice) {
      return _CompactIconButton(
        tooltip: label,
        icon: Lucide.Mic,
        onTap: enabled ? () => unawaited(_startVoiceInput()) : null,
      );
    }
    // 0.2.9：轻点 / 按住分开，阈值和按住输入框一样（[micLongPress] = 300ms）：
    //   按下不到 300ms 松手 = 轻点 → 点按模式（开始常驻录音，点“完成”结束）；
    //   按住 300ms = 按住说话（同一条状态机：松手发送、上滑取消 / 转文字）；
    //   按住 300ms～[holdMinDuration] 松手 = “说话时间太短”，不会误进点按模式。
    return Listener(
      key: const ValueKey('aip-voice-mic'),
      behavior: HitTestBehavior.opaque,
      onPointerDown: enabled
          ? (event) {
              _notePress(event);
              _micHoldTimer?.cancel();
              _micHoldTimer = Timer(micLongPress, () {
                _micHoldTimer = null;
                if (!mounted || _voicePress != event.pointer) return;
                if (_voiceHoldY != null) return;
                _beginHold(event.position);
              });
            }
          : null,
      onPointerUp: enabled
          ? (event) {
              final timer = _micHoldTimer;
              _micHoldTimer = null;
              if (timer == null || !timer.isActive) return; // 已经是按住说话
              timer.cancel();
              // 没到长按就松手 = 轻点：点按模式（按住层那边的 _voiceRelease 会丢掉提前录的）
              if (_voicePress == event.pointer && _voiceHoldY == null) {
                unawaited(_startVoiceInput());
              }
            }
          : null,
      onPointerCancel: (_) {
        _micHoldTimer?.cancel();
        _micHoldTimer = null;
      },
      child: Tooltip(
        message: label,
        triggerMode: TooltipTriggerMode.manual,
        // AI Pilot（0.2.10）：麦克风命中区放大（36 → 40），按住说话更好按
        child: SizedBox.square(
          dimension: 40,
          child: Icon(
            Lucide.Mic,
            size: 22,
            color: Theme.of(
              context,
            ).colorScheme.onSurface.withValues(alpha: enabled ? .72 : .28),
          ),
        ),
      ),
    );
  }

  Future<void> _startVoiceInput({int? heldPointer}) async {
    // 开始新的一次语音输入：进行中的重试让路（每把密钥只让同时 1 路）
    _cancelRetry();
    // 按住：拿走这根手指按下时就开始录的那段；点麦克风：不用提前录的（已经在松手时丢了）
    final pending = heldPointer == null ? null : _takePrecapture(heldPointer);
    if (heldPointer == null) {
      _discardPrecapture();
      // 按下麦克风时提前开的那路录音先关好，再开这次的
      await _precaptureClosing.timeout(
        const Duration(seconds: 1),
        onTimeout: () {},
      );
      if (!mounted) return;
    }
    var early = pending == null ? null : await pending;
    if (!mounted) {
      if (early != null) unawaited(early.discard());
      return;
    }
    if (early != null) {
      final ready = await early.ready;
      // 0.2.15：等麦克风开好（或等提前录的那段）的时候页面可能已经卸载：
      // 先查 mounted 再丢音频，不去碰已经失效的 context。
      if (!mounted) {
        if (ready) unawaited(early.discard());
        return;
      }
      if (!ready) {
        // 麦克风没开起来（被别的 App / 通话占用）：不用它，按平常的办法重新开
        unawaited(early.discard());
        early = null;
      }
    }
    var handedOff = false;
    try {
      await _startVoiceInputWith(
        heldPointer: heldPointer,
        early: early,
        onHandOff: () => handedOff = true,
      );
    } finally {
      if (!handedOff && early != null) unawaited(early.discard());
    }
  }

  Future<void> _startVoiceInputWith({
    int? heldPointer,
    AsrPrecapture? early,
    required void Function() onHandOff,
  }) async {
    // 0.2.15：调用方 await 之后页面可能已经卸载，先查 mounted 再读 context
    //（提前录的那段由调用方的 finally 丢掉）
    if (!mounted) return;
    final asr = widget.asrProvider;
    final settings = context.read<SettingsProvider>();
    final selected = settings.selectedAsrService;
    final recognizer = selected != null && asr != null && asr.canUse(selected)
        ? selected
        : null;
    final canSaveAudio =
        recognizer is! SystemAsrOptions && _modelAcceptsAudio(settings);
    if (_composerLocked ||
        _ownsVoiceSession ||
        asr == null ||
        asr.isActive ||
        (recognizer == null && !canSaveAudio)) {
      return;
    }

    // AI Pilot：语音输入要用这台手机的 API 密钥（优先 Claude 那把，没有就用 GPT 那把）。
    // 一把都没有时给一句说明，不去问权限、不连服务器。
    if (recognizer is AipAsrOptions && !AipAsrSession.hasCredential()) {
      showAppSnackBar(
        context,
        message: AipAsrText.error('no_key'),
        type: NotificationType.error,
        duration: const Duration(seconds: 6),
      );
      return;
    }

    // AI Pilot：第一次点麦克风时才申请录音权限。先把权限问完再开始——系统的权限对话框弹出来时
    // 应用会短暂失去焦点，放在开始之后问的话，这次录音会被当成“切到后台”而取消。
    // （按下时已经开始录了 = 已经有权限，不用再问）
    if (recognizer is AipAsrOptions &&
        early == null &&
        !await _ensureMicrophonePermission()) {
      return;
    }
    final usable =
        early != null &&
            !early.discarded &&
            !early.failed &&
            recognizer is AipAsrOptions
        ? early
        : null;
    if (!mounted || _ownsVoiceSession || asr.isActive) return;
    // A permission dialog may outlive the press that opened it.
    if (heldPointer != null && heldPointer != _voicePress) return;

    final serial = ++_voiceSessionSerial;
    _voiceBaseValue = _controller.value;
    _ownsVoiceSession = true;
    _finishingVoice = false;
    _voiceTranscribes = recognizer != null;
    _voiceCanSaveAudio = canSaveAudio;
    _lastReportedVoiceError = null;
    _voiceLevels.clear();
    // 按住说话：一律先开始录（按下时没能提前录的，比如刚授权，就在这里开始），连接在后台进行
    final holdCapture =
        usable ??
        (heldPointer != null && recognizer is AipAsrOptions
            ? _newPrecapture(asr, recognizer)
            : null);
    if (holdCapture != null && heldPointer != null) {
      // 手指还按着的时候识别那边出错了（比如飞行模式连不上）：只放手，麦克风照录到松手
      holdCapture.keepAliveOnCancel = true;
    }
    _holdNetFailed = false;
    _voiceEarly = holdCapture;
    setState(() {});
    widget.focusNode?.unfocus();

    try {
      if (holdCapture != null) {
        // 已经在录：连上之前波形也照常动
        _startVoiceLevelSampling();
        onHandOff();
      }
      // 0.2.13：asr.start 会先把上一次的文字清掉；从这一刻起浮层才显示这次会话的实时文字
      _holdTranscriptLive = true;
      final starting = asr.start(recognizer, capture: holdCapture);
      _voiceStarting = starting;
      await starting;
      if (mounted && serial == _voiceSessionSerial && asr.isListening) {
        _startVoiceLevelSampling();
      }
    } catch (error) {
      // A failed start can throw after its cleanup, when the user may already
      // be recording again; only this attempt's own state may be undone.
      if (!mounted || serial != _voiceSessionSerial) return;
      // 按着的时候就连不上（飞行模式等）：识别那边已经报了错，本机照录到松手（见 _handleAsrChanged）
      if (_holdNetFailed) return;
      _stopVoiceLevelSampling();
      // Provider failures normally arrive through its listener first. This is
      // the fallback for errors raised before the provider can publish state.
      if (_ownsVoiceSession) {
        final original = _voiceBaseValue;
        if (original != null) _controller.value = original;
        _voiceBaseValue = null;
        _ownsVoiceSession = false;
        _dropVoiceEarly();
        _finishingVoice = false;
        _voiceLevels.clear();
        setState(() {});
      }
      if (_lastReportedVoiceError == null) _reportVoiceFailure(error);
    }
  }

  /// AI Pilot：录音权限。已经有就直接过；没有就向用户申请一次；被拒绝（包括“不再询问”）时
  /// 给一句说明和“去设置”的入口。
  Future<bool> _ensureMicrophonePermission() async {
    final checker = debugAipMicrophonePermission;
    PermissionStatus status;
    try {
      if (checker != null) {
        status = await checker();
      } else {
        status = await Permission.microphone.status;
        if (!status.isGranted) status = await Permission.microphone.request();
      }
    } catch (_) {
      // 查不了权限（非手机平台等）：交给录音组件自己判断
      return true;
    }
    if (status.isGranted) {
      if (checker == null) _micGranted = true;
      return true;
    }
    if (!mounted) return false;
    showAppSnackBar(
      context,
      message: AipAsrText.microphoneDenied,
      type: NotificationType.error,
      duration: const Duration(seconds: 5),
      actionLabel: AppLocalizations.of(context)!.openSystemSettings,
      onAction: () {
        try {
          openAppSettings();
        } catch (_) {}
      },
    );
    return false;
  }

  void _handleAsrChanged() {
    if (!mounted || !_ownsVoiceSession) return;
    final asr = widget.asrProvider;
    if (asr == null) return;

    if (_holdNetFailed) {
      // 按着的时候就连不上：本机照录、面板不收，等松手再处理
      if (asr.error != null && asr.error!.trim().isNotEmpty) {
        scheduleMicrotask(asr.clearError);
      }
      return;
    }
    _applyVoiceTranscript(asr.transcript);
    final error = asr.error;
    if (error != null && error.trim().isNotEmpty) {
      final errorObject = asr.errorObject ?? error;
      final early = _voiceEarly;
      final base = _voiceBaseValue?.text;
      final partial = asr.transcript.trim();
      if (_isNetworkFailure(errorObject) &&
          _voiceHoldY != null &&
          early != null &&
          !early.discarded) {
        // 0.2.12：按着的时候网络断了（哪怕已经出了半句）：本机照录、面板不收，
        // 等松手用完整录音给“重试”；已经出来的半句留在输入框，重试成功后整段换掉。
        _holdNetFailed = true;
        _voiceStarting = null;
        scheduleMicrotask(asr.clearError);
        setState(() {});
        return;
      }
      // 按住说话因为网络没识别出文字 / 断线前只出了半句：录音留给“重试”
      final retryAudio = _isNetworkFailure(errorObject)
          ? early?.takeRecording()
          : null;
      if (_voiceHoldY != null || _holdDone != _HoldDone.none) _endHoldUi();
      _stopVoiceLevelSampling();
      _voiceBaseValue = null;
      _ownsVoiceSession = false;
      _dropVoiceEarly();
      _finishingVoice = false;
      _voiceFinishingLabel = null;
      _voiceLevels.clear();
      // AI Pilot：我们自己的错误带着完整的中文说明，原样显示；已经识别的文字留在输入框里
      if (retryAudio != null && retryAudio.isNotEmpty) {
        _offerRetry(
          retryAudio,
          holdNetworkFailed,
          base: base,
          partial: partial,
        );
      } else {
        _reportVoiceFailure(errorObject);
      }
      scheduleMicrotask(asr.clearError);
    } else if (!asr.isActive && !_finishingVoice) {
      // Some system recognizers publish a final result and stop on their own.
      _stopVoiceLevelSampling();
      final detectedSpeech = asr.transcript.trim().isNotEmpty;
      _voiceBaseValue = null;
      _ownsVoiceSession = false;
      _dropVoiceEarly();
      _voiceLevels.clear();
      // AI Pilot：服务端自动结束（时长到、额度用完、太久没声音）——文字留着，提示一句
      final notice = asr.takeNotice();
      if (notice != null && notice.message.isNotEmpty) {
        showAppSnackBar(
          context,
          message: notice.message,
          type: NotificationType.info,
          duration: const Duration(seconds: 4),
        );
      } else if (!detectedSpeech) {
        _reportNoSpeech();
      }
    }
    setState(() {});
    _ensureCaretVisible();
  }

  void _startVoiceLevelSampling() {
    _voiceLevelTimer?.cancel();
    _voiceLevelTimer = Timer.periodic(const Duration(milliseconds: 60), (_) {
      if (!mounted || !_ownsVoiceSession || _finishingVoice) return;
      final asr = widget.asrProvider;
      final early = _voiceEarly;
      final double raw;
      if (asr?.isListening == true) {
        raw = asr!.soundLevel;
      } else if (early != null && !early.discarded) {
        // 还在连 / 连不上但本机照录：波形用按下就开始录的那段的音量
        raw = early.level;
      } else {
        return;
      }
      final level = raw.clamp(0.0, 1.0).toDouble();
      final previous = _voiceLevels.isEmpty ? 0.03 : _voiceLevels.last;
      _voiceLevels.add(previous + (level - previous) * 0.55);
      if (_voiceLevels.length > _maxVoiceLevels) _voiceLevels.removeAt(0);
      _voiceLevelsVersion.value++;
    });
  }

  void _stopVoiceLevelSampling() {
    _voiceLevelTimer?.cancel();
    _voiceLevelTimer = null;
  }

  void _applyVoiceTranscript(String transcript) {
    final baseValue = _voiceBaseValue;
    if (baseValue == null) return;
    final text = _joinVoiceText(baseValue.text, transcript);
    if (_controller.text == text) return;
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: TextRange.empty,
    );
  }

  String _joinVoiceText(String base, String transcript) {
    final spoken = transcript.trim();
    if (spoken.isEmpty) return base;
    if (base.isEmpty || RegExp(r'\s$').hasMatch(base)) return '$base$spoken';

    final first = spoken.substring(0, 1);
    final last = base.substring(base.length - 1);
    final punctuation = RegExp(r'^[,.;:!?，。！？、；：)\]}>》」』】…]');
    final cjk = RegExp(r'[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]');
    final separator =
        punctuation.hasMatch(first) || cjk.hasMatch(first) || cjk.hasMatch(last)
        ? ''
        : ' ';
    return '$base$separator$spoken';
  }

  /// Drops the recording when its draft is replaced (conversation switch,
  /// restore, clear). The replacement owns the draft now, so nothing from the
  /// recording — text, audio, or a send — may reach it.
  void _abandonVoiceSession() {
    _discardPrecapture();
    _cancelRetry();
    _holdNetFailed = false;
    _voicePress = null;
    _voiceHoldY = null;
    _voiceHoldX = null;
    _holdZone = _HoldZone.none;
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdSecondsTimer?.cancel();
    _holdSecondsTimer = null;
    _holdSeconds.value = 0;
    _micHoldTimer?.cancel();
    _micHoldTimer = null;
    _hideHoldToast();
    _endHoldTransition();
    if (!_ownsVoiceSession) return;
    _voiceSessionSerial++;
    _stopVoiceLevelSampling();
    _voiceBaseValue = null;
    _ownsVoiceSession = false;
    _dropVoiceEarly();
    _finishingVoice = false;
    _voiceFinishingLabel = null;
    _savingVoiceAudio = false;
    _voiceLevels.clear();
    final asr = widget.asrProvider;
    if (asr != null) {
      unawaited(asr.cancel().catchError((Object _) {}));
    }
  }

  Future<void> _cancelVoiceInput({bool keepPanel = false}) async {
    _holdNetFailed = false;
    if (!keepPanel) _endHoldTransition();
    if (!_ownsVoiceSession) return;
    _voiceSessionSerial++;
    _stopVoiceLevelSampling();
    final asr = widget.asrProvider;
    final original = _voiceBaseValue;
    _voiceBaseValue = null;
    _ownsVoiceSession = false;
    _dropVoiceEarly();
    _finishingVoice = false;
    _voiceFinishingLabel = null;
    _voiceLevels.clear();
    if (original != null) _controller.value = original;
    if (mounted) setState(() {});
    try {
      await asr?.cancel();
    } catch (error) {
      if (mounted) _reportVoiceFailure(error);
    } finally {
      // Capture may still be active during the first rebuild.
      if (mounted) setState(() {});
    }
  }

  Future<void> _finishVoiceInput({
    required bool sendAfter,
    Duration? finalWait,
    bool editAfter = false,
  }) async {
    final asr = widget.asrProvider;
    if (!_ownsVoiceSession || _finishingVoice || asr == null) return;
    _stopVoiceLevelSampling();
    final serial = _voiceSessionSerial;
    bool superseded() => !mounted || serial != _voiceSessionSerial;
    _finishingVoice = true;
    setState(() {});

    try {
      final String transcript;
      final early = _voiceEarly;
      var timedOut = false;
      if (finalWait == null) {
        transcript = await asr.finish();
      } else {
        // 按住说话：松手前录到的音频已经全部送完、stop 也发出去了（见 [AsrProvider.finish]），
        // 这里等云端把最后一句定稿，最多等 [finalWait]（0.2.12：7 秒，覆盖中转等后端定稿的
        // 5 秒 + 1 秒余量 + 网络往返）。等不到不把半句当结果发出去：半句留在输入框，给“重试”。
        final pending = asr.finish();
        transcript = await pending.timeout(
          finalWait,
          onTimeout: () {
            timedOut = true;
            return asr.transcript.trim();
          },
        );
        if (timedOut) {
          pending.ignore();
          unawaited(asr.cancel().catchError((Object _) {}));
        }
      }
      // 识别已经自己结束了（出错 / 断线，[_handleAsrChanged] 已经接手：文字留着、给了重试或提示）
      if (superseded() || !_ownsVoiceSession) return;
      final base = _voiceBaseValue?.text;
      _applyVoiceTranscript(transcript);
      final spoken = transcript.trim();
      final detectedSpeech = spoken.isNotEmpty;
      // 0.2.12：等满了还没等到最后一句（网络太慢）：只出了半句——不算结果、不发送
      final slowFinal = timedOut && detectedSpeech;
      // 按住说话松手后的过渡（面板正显示“正在发送…”）
      final holdTransition =
          finalWait != null && _holdDone == _HoldDone.sending;
      if (holdTransition) _holdDoneText = spoken;
      // 按住说话没识别出文字 / 只等到半句：录音先拿出来留给“重试”（下面结束时会把它清掉）
      final retryAudio = finalWait != null && (!detectedSpeech || timedOut)
          ? early?.takeRecording()
          : null;
      _voiceBaseValue = null;
      _ownsVoiceSession = false;
      _dropVoiceEarly();
      _finishingVoice = false;
      _voiceFinishingLabel = null;
      _voiceLevels.clear();
      setState(() {});
      _ensureCaretVisible();
      if (slowFinal) {
        if (holdTransition) _endHoldTransition();
        // 半句已经留在输入框里（没发）；重试用整段录音重新识别，成功后整段换掉这半句
        _offerRetry(retryAudio, holdFinalSlow, base: base, partial: spoken);
      } else if (!detectedSpeech) {
        if (finalWait != null) {
          if (holdTransition) _endHoldTransition();
          // 按住说话：说清楚这次为什么没发；等不到结果多半是网络不好
          _offerRetry(
            retryAudio,
            timedOut ? holdNetworkFailed : '没有识别到内容，这次没有发送',
          );
        } else {
          _reportNoSpeech();
        }
      } else if (sendAfter && _controller.text.trim().isNotEmpty) {
        if (finalWait != null && _hasUnreadyAttachments) {
          if (holdTransition) _endHoldTransition();
          _holdNotice('附件处理中，文字留在输入框，未发送');
        } else if (finalWait != null && (_composerLocked || _isSubmitting)) {
          if (holdTransition) _endHoldTransition();
          _holdNotice('文字留在输入框里，这次没有发送');
        } else {
          final accepted = await _handleSend();
          if (holdTransition) {
            if (accepted) {
              _markHoldDone(_HoldDone.sent);
            } else {
              _endHoldTransition();
            }
          }
        }
      } else if (editAfter) {
        // 转文字：文字留在输入框，直接进入编辑
        final editor = _longEditorKey.currentState;
        if (editor != null) {
          editor.requestFocus();
        } else {
          widget.focusNode?.requestFocus();
        }
        if (holdTransition) _markHoldDone(_HoldDone.edited);
      } else if (holdTransition) {
        _endHoldTransition();
      }
    } catch (error) {
      if (superseded()) return;
      _endHoldTransition();
      _voiceFinishingLabel = null;
      if (_ownsVoiceSession) {
        _voiceBaseValue = null;
        _ownsVoiceSession = false;
        _dropVoiceEarly();
        _voiceLevels.clear();
        setState(() {});
      }
      if (_lastReportedVoiceError == null) _reportVoiceFailure(error);
    } finally {
      if (!superseded()) {
        _finishingVoice = false;
        _voiceFinishingLabel = null;
        setState(() {});
      }
    }
  }

  /// Ends the recording as a WAV attachment instead of text, restoring any
  /// live transcript the recognizer already wrote into the draft.
  Future<void> _finishVoiceAsAudio({required bool sendAfter}) async {
    final asr = widget.asrProvider;
    if (!_ownsVoiceSession || _finishingVoice || asr == null) return;
    _stopVoiceLevelSampling();
    final original = _voiceBaseValue;
    final serial = _voiceSessionSerial;
    bool superseded() => !mounted || serial != _voiceSessionSerial;
    _finishingVoice = true;
    _savingVoiceAudio = true;
    setState(() {});

    void endSession() {
      _voiceBaseValue = null;
      _ownsVoiceSession = false;
      _dropVoiceEarly();
      _finishingVoice = false;
      _savingVoiceAudio = false;
      _voiceLevels.clear();
    }

    try {
      final wav = await asr.finishAudio();
      if (superseded()) return;
      // Under ~0.25 s of 16 kHz PCM16 holds no usable speech.
      final hasAudio = wav.length > 44 + 8000;
      final attachment = hasAudio ? await _saveVoiceRecording(wav) : null;
      // Cancelled or abandoned while saving: the file has no owner.
      if (superseded()) {
        if (attachment != null) {
          unawaited(_deleteUnclaimedVoiceRecording(attachment.path));
        }
        return;
      }
      if (original != null) _controller.value = original;
      endSession();
      if (attachment != null) _docs.add(attachment);
      setState(() {});
      if (attachment == null) {
        _reportNoSpeech();
      } else if (sendAfter) {
        await _handleSend();
      }
    } catch (error) {
      if (superseded()) return;
      if (original != null) _controller.value = original;
      endSession();
      setState(() {});
      if (_lastReportedVoiceError == null) _reportVoiceFailure(error);
    }
  }

  Future<void> _deleteUnclaimedVoiceRecording(String path) async {
    try {
      await File(path).delete();
    } catch (error) {
      debugPrint(
        '[ChatInputBar] Failed to delete unclaimed recording $path: $error',
      );
    }
  }

  Future<DocumentAttachment> _saveVoiceRecording(Uint8List wav) async {
    final dir =
        await (widget.mediaController?.capture().uploadDirectory() ??
            AppDirectories.getUploadDirectory());
    await dir.create(recursive: true);
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final baseName =
        'voice_${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    var counter = 0;
    while (true) {
      final suffix = counter == 0 ? '' : '($counter)';
      final file = File(p.join(dir.path, '$baseName$suffix.wav'));
      try {
        await file.create(exclusive: true);
      } on FileSystemException {
        if (!await file.exists()) rethrow;
        counter++;
        continue;
      }
      await file.writeAsBytes(wav, flush: true);
      return DocumentAttachment(
        path: file.path,
        fileName: p.basename(file.path),
        mime: 'audio/wav',
      );
    }
  }

  /// 按住说话松手后没有发送时，告诉用户为什么。
  void _holdNotice(String message) {
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: message,
      type: NotificationType.warning,
      duration: const Duration(seconds: 3),
    );
  }

  void _reportNoSpeech() {
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: AppLocalizations.of(context)!.asrServicesNoSpeechDetected,
      type: NotificationType.warning,
    );
  }

  void _reportVoiceFailure(Object error) {
    if (!mounted) return;
    // AI Pilot：我们自己的语音中转给的错误，文案已经是完整的中文，直接显示
    if (error is AipAsrException) {
      if (_lastReportedVoiceError == error.message) return;
      _lastReportedVoiceError = error.message;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showAppSnackBar(
          context,
          message: error.message,
          type: NotificationType.error,
          duration: const Duration(seconds: 5),
        );
      });
      return;
    }
    final raw = error
        .toString()
        .replaceFirst(RegExp(r'^\w+(?:<[^>]+>)?:\s*'), '')
        .trim();
    if (_lastReportedVoiceError == raw) return;
    _lastReportedVoiceError = raw;
    final lower = raw.toLowerCase();
    final l10n = AppLocalizations.of(context)!;
    final message =
        lower.contains('microphone') &&
            (lower.contains('permission') ||
                lower.contains('denied') ||
                lower.contains('not granted'))
        ? l10n.asrServicesMicrophonePermissionDenied
        : lower.contains('no speech') || lower.contains('silence')
        ? l10n.asrServicesNoSpeechDetected
        : lower.contains('system') && lower.contains('unavailable')
        ? l10n.asrServicesSystemCheckFailed
        : l10n.asrServicesRecognitionFailed(raw);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showAppSnackBar(context, message: message, type: NotificationType.error);
    });
  }

  /// Bottom row shown while recording: cancel (X) — waveform — stop — send.
  Widget _buildVoiceRecordingRow(BuildContext context, ThemeData theme) {
    final l10n = AppLocalizations.of(context)!;
    final canFinish =
        widget.asrProvider?.isListening == true && !_finishingVoice;
    if (_voiceHoldY != null && !_finishingVoice) {
      // 0.2.9：按住说话时波形和提示都在上面的大面板里，底栏只留一句居中的状态字
      // （不重复画波形，窄屏也不会溢出）
      // 0.2.11：状态字放进柔和胶囊（主色 / 取消红色淡底 + 细描边），和上面的浮层呼应
      final cancel = _holdZone == _HoldZone.cancel;
      final color = cancel
          ? theme.colorScheme.error
          : theme.colorScheme.primary;
      return SizedBox(
        key: const ValueKey('aip-voice-hold'),
        height: 32,
        child: Center(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: color.withValues(alpha: .24)),
            ),
            child: Text(
              switch (_holdZone) {
                _HoldZone.cancel => '松手 取消',
                _HoldZone.toText => '松手 编辑',
                _HoldZone.none => '松手 发送 · 上滑 取消',
              },
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: AppFontWeights.semibold,
                color: color,
              ),
            ),
          ),
        ),
      );
    }
    return Row(
      key: const ValueKey('voice'),
      children: [
        _CompactIconButton(
          tooltip: l10n.chatInputBarVoiceCancelTooltip,
          icon: Lucide.X,
          onTap: _finishingVoice ? null : () => unawaited(_cancelVoiceInput()),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(left: 8, right: 2),
            // Match the normal action row height (32) so the input bar
            // doesn't jump when switching in/out of recording state
            child: SizedBox(
              height: 32,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  fit: StackFit.expand,
                  alignment: Alignment.center,
                  children: <Widget>[
                    ...previousChildren,
                    if (currentChild != null) currentChild,
                  ],
                ),
                child: _finishingVoice
                    ? _VoiceTranscribingIndicator(
                        key: const ValueKey('voice-transcribing-indicator'),
                        label: _savingVoiceAudio
                            ? l10n.chatInputBarVoiceSavingAudio
                            : (_voiceFinishingLabel ??
                                  l10n.chatInputBarVoiceTranscribing),
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.72,
                        ),
                      )
                    : ValueListenableBuilder<int>(
                        valueListenable: _voiceLevelsVersion,
                        builder: (context, _, _) => _VoiceWaveform(
                          key: const ValueKey('voice-waveform'),
                          levels: _voiceLevels,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
        // AI Pilot：说完只有一个“完成”——文字留在输入框里可以再改，不会自动发出去。
        // 上游这里是“停止（方块）+ 转文字并发送（对勾）”两个按钮，对勾很容易被当成“完成”而误发。
        if (!AipFeatures.voice) ...[
          KeyedSubtree(
            key: const ValueKey('aip-voice-done'),
            child: _CompactSendButton(
              enabled: canFinish,
              onSend: () => unawaited(_finishVoiceInput(sendAfter: false)),
              color: theme.colorScheme.primary,
              icon: Lucide.Check,
              tooltip: '说完了（文字留在输入框，不发送）',
            ),
          ),
        ] else ...[
          // Stop: finish recording into the draft — transcribed text, or the
          // audio itself when no recognizer runs
          _CompactIconButton(
            tooltip: _voiceTranscribes
                ? l10n.chatInputBarVoiceStopTooltip
                : l10n.chatInputBarVoiceAttachAudioTooltip,
            icon: Lucide.Square,
            onTap: canFinish
                ? () => unawaited(
                    _voiceTranscribes
                        ? _finishVoiceInput(sendAfter: false)
                        : _finishVoiceAsAudio(sendAfter: false),
                  )
                : null,
            childBuilder: (c) => Center(
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: c,
                  borderRadius: BorderRadius.circular(3.5),
                ),
              ),
            ),
          ),
          // Save as audio: skip recognition and attach the recording itself
          if (_voiceTranscribes && _voiceCanSaveAudio) ...[
            const SizedBox(width: 8),
            _CompactIconButton(
              tooltip: l10n.chatInputBarVoiceAttachAudioTooltip,
              icon: Lucide.AudioLines,
              onTap: canFinish
                  ? () => unawaited(_finishVoiceAsAudio(sendAfter: false))
                  : null,
            ),
          ],
          const SizedBox(width: 8),
          // Send: transcribe (or attach the audio) and send right away
          _CompactSendButton(
            enabled: canFinish && !_hasUnreadyAttachments,
            onSend: () => unawaited(
              _voiceTranscribes
                  ? _finishVoiceInput(sendAfter: true)
                  : _finishVoiceAsAudio(sendAfter: true),
            ),
            color: theme.colorScheme.primary,
            icon: Lucide.Check,
            tooltip: _voiceTranscribes
                ? l10n.chatInputBarVoiceSendTooltip
                : l10n.chatInputBarVoiceSendAudioTooltip,
          ),
        ],
      ],
    );
  }

  /// 发送当前输入。返回是否被接受（已发出或进了队列）；被拒的草稿会放回输入框。
  Future<bool> _handleSend({TextEditingValue? orderedValue}) async {
    final controller = _controller;
    if (orderedValue == null && controller is MessageEditingController) {
      if (controller.isInputPaused) return false;
      if (controller.hasNativeInput) {
        await controller.performCommand('submit');
        return false;
      }
    }
    if (_composerLocked ||
        _isSubmitting ||
        _hasUnreadyAttachments ||
        _ownsVoiceSession ||
        _finishingVoice) {
      return false;
    }
    // AI Pilot：发送前再核对一次图片张数。正常情况下加图片时就已经收住了；
    // 这里兜的是旧版本留下的草稿、重新编辑一条旧消息这类绕过入口的情况。
    // 超出时不发，提示用户自己删到上限以内（不替用户决定丢哪几张）。
    if (_images.length > AipImageLimit.maxPerMessage) {
      final controller = widget.mediaController;
      final notice = controller?._root.onImageLimitNotice;
      if (notice != null) {
        notice(AipImageLimit.overMessage(_images.length));
      } else {
        _showImageLimitNotice(AipImageLimit.overMessage(_images.length));
      }
      return false;
    }
    if (_docs.any(
      (doc) =>
          !isRemoteOrDataUri(doc.path) &&
          !SandboxPathResolver.localFileExists(doc.path),
    )) {
      showAppSnackBar(
        context,
        message: AppLocalizations.of(context)!.composerDraftMissingFile,
        type: NotificationType.warning,
      );
      return false;
    }
    final submittedValue = orderedValue ?? _controller.value;
    if (_controller is QuoteEditingController &&
        (_controller as QuoteEditingController).quotes.length >
            maxMessageQuotes) {
      showAppSnackBar(
        context,
        message: AppLocalizations.of(context)!.quoteLimit,
      );
      return false;
    }
    final submittedText = submittedValue.text;
    final send = widget.onSend;
    final text = submittedText.trim();
    if (text.isEmpty &&
        _images.isEmpty &&
        _docs.isEmpty &&
        _uiContext == null) {
      return false;
    }
    final submissionTarget = (widget.mediaController ?? _ownedNativeMedia)
        .capture();
    final submittedImages = List<_DraftImage>.of(_images);
    final submittedImageIds = submittedImages.map((image) => image.id).toSet();
    final submittedDocuments = List<DocumentAttachment>.of(_docs);
    final submittedDraft = _snapshotDraft(submittedText);
    final submittedDraftRevision = _draftReplacementRevision;
    final submitSerial = ++_submitSerial;
    _isSubmitting = true;
    final beginSubmission = widget.mediaController?.onBeginSubmission;
    Future<DraftSubmission?>? pendingSubmission;
    var persistentSubmission = false;
    try {
      pendingSubmission = beginSubmission?.call(submittedDraft);
      persistentSubmission =
          widget.mediaController?.draftStore
              ?.peek(widget.mediaController?.draftOwnerId ?? '')
              ?.pending !=
          null;
    } catch (_) {
      _isSubmitting = false;
      return false;
    }
    // Attachments leave the composer with the text, not when the send future
    // completes: that future now resolves at send time, but the draft must not
    // depend on it at all. A rejected send puts everything back below.
    setState(() {
      _resetInputHistory();
      _uiContext = null;
      _controller.clear();
      _images.removeWhere((image) => submittedImageIds.contains(image.id));
      for (final document in submittedDocuments) {
        _docs.remove(document);
      }
      _syncDocumentChecks();
    });

    Future<void> restoreRejected() async {
      if (persistentSubmission) return;
      if (controller is MessageEditingController && controller.isDraining) {
        await controller.flushInput();
      }
      // The network reply is not input work. It may arrive during a close or
      // draft switch; restore only after accepted input settles, to its owner.
      if (!mounted ||
          submitSerial != _submitSerial ||
          _draftReplacementRevision != submittedDraftRevision ||
          !identical(controller, _controller)) {
        return;
      }
      setState(
        () => _restoreSubmittedDraft(
          submittedValue,
          submittedImages,
          submittedDocuments,
          submittedDraft.uiContext,
        ),
      );
    }

    var accepted = false;
    try {
      final ChatInputSubmissionResult result;
      try {
        final draftSubmission = await pendingSubmission;
        result =
            await send?.call(
              ChatInputData(
                text: text,
                imagePaths: submittedImages.map((image) => image.path).toList(),
                documents: List<DocumentAttachment>.of(submittedDocuments),
                allowImagesApiRouting: submittedDraft.allowImagesApiRouting,
                draftSubmission: draftSubmission,
                uiContext: submittedDraft.uiContext,
                quotes: submittedDraft.quotes,
              ),
            ) ??
            ChatInputSubmissionResult.rejected;
      } catch (_) {
        await restoreRejected();
        // Persistent submissions report storage errors next to the editor.
        if (!persistentSubmission) rethrow;
        return false;
      }
      accepted =
          result == ChatInputSubmissionResult.sent ||
          result == ChatInputSubmissionResult.queued;
      if (accepted) {
        final retained = {
          for (final image in submittedImages) image.path,
          for (final doc in submittedDocuments) doc.path,
        };
        unawaited(
          _releaseReplacedImageFiles(
            submissionTarget,
            _ownedImagePaths(submissionTarget, submittedImages, keep: retained),
          ),
        );
      }
      if (!mounted || submitSerial != _submitSerial) return accepted;
      if (accepted) {
        if (_draftReplacementRevision != submittedDraftRevision) {
          return accepted;
        }
        widget.mediaController?.sharedDraftAction.value = null;
        _discardImageState(submittedImageIds);
        setState(() {});
        // Collapse once the cleared text is laid out, so the animation lands
        // on the empty field's height. A rejected send keeps the editor open
        // for the restored draft.
        if (_isExpanded) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _setExpanded(false);
          });
        }
        // Keep focus on desktop so user can continue typing.
        // 0.2.12：按“运行目标”判断（不是测试宿主机）——手机上发送后不把焦点 / 键盘要回来，
        // 按住说话松手发送后键盘保持收起。
        try {
          if (PlatformUtils.isDesktopTarget) {
            widget.focusNode?.requestFocus();
          }
        } catch (_) {}
      } else {
        await restoreRejected();
      }
    } finally {
      if (submitSerial == _submitSerial) {
        _isSubmitting = false;
      }
    }
    return accepted;
  }

  /// Puts a rejected submission back into the composer: text first, then the
  /// attachments ahead of anything added while the send was in flight.
  void _restoreSubmittedDraft(
    TextEditingValue submittedValue,
    List<_DraftImage> submittedImages,
    List<DocumentAttachment> submittedDocuments,
    UiContextAttachment? submittedUiContext,
  ) {
    _uiContext = submittedUiContext;
    _restoreSubmittedText(submittedValue);
    final existingImageIds = _images.map((image) => image.id).toSet();
    _images.insertAll(
      0,
      submittedImages.where((image) => !existingImageIds.contains(image.id)),
    );
    _docs.insertAll(
      0,
      submittedDocuments.where((document) => !_docs.contains(document)),
    );
    _syncDocumentChecks();
  }

  void _restoreSubmittedText(TextEditingValue submittedValue) {
    final currentValue = _controller.value;
    if (currentValue.text.isEmpty) {
      _controller.value = submittedValue;
      return;
    }
    final offset = submittedValue.text.length;
    final selection = currentValue.selection.isValid
        ? currentValue.selection.copyWith(
            baseOffset: currentValue.selection.baseOffset + offset,
            extentOffset: currentValue.selection.extentOffset + offset,
          )
        : currentValue.selection;
    final composing = currentValue.composing.isValid
        ? TextRange(
            start: currentValue.composing.start + offset,
            end: currentValue.composing.end + offset,
          )
        : currentValue.composing;
    _controller.value =
        currentValue is QuoteEditingValue && submittedValue is QuoteEditingValue
        ? QuoteEditingValue(
            text: submittedValue.text + currentValue.text,
            quotes: [...submittedValue.quotes, ...currentValue.quotes],
            selection: selection,
            composing: composing,
          )
        : currentValue.copyWith(
            text: submittedValue.text + currentValue.text,
            selection: selection,
            composing: composing,
          );
  }

  void _insertNewlineAtCursor() {
    final value = _controller.value;
    final selection = value.selection;
    final text = value.text;
    if (!selection.isValid) {
      _controller.text = '$text\n';
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    } else {
      final start = selection.start;
      final end = selection.end;
      final newText = text.replaceRange(start, end, '\n');
      _controller.value = value.copyWith(
        text: newText,
        selection: TextSelection.collapsed(offset: start + 1),
        composing: TextRange.empty,
      );
    }
    setState(() {});
    _ensureCaretVisible();
  }

  // Keep the caret visible after programmatic edits (e.g., Shift+Enter insert)
  void _ensureCaretVisible() {
    if (_longEditorKey.currentState?.usesLineEditor ?? false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _longEditorKey.currentState?.ensureCaretVisible();
      });
      return;
    }
    try {
      final selection = _controller.selection;
      if (!selection.isValid) return;
      final focusNode = widget.focusNode ?? Focus.maybeOf(context);
      final focusContext = focusNode?.context;
      if (focusContext == null) return;
      final editable = focusContext
          .findAncestorStateOfType<EditableTextState>();
      if (editable == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        try {
          editable.bringIntoView(selection.extent);
        } catch (_) {}
      });
    } catch (_) {}
  }

  // Instance method for contextMenuBuilder to avoid flickering caused by recreating
  // the callback on every build. See: https://github.com/flutter/flutter/issues/150551
  Widget _buildMessageContextMenu(
    BuildContext context,
    TextSelectionToolbarAnchors anchors,
    List<ContextMenuButtonItem> defaultItems,
    VoidCallback hideToolbar,
    VoidCallback onNativeDismiss,
  ) {
    // Suppress context menu during app lifecycle transitions to avoid flickering
    if (_suppressContextMenu) {
      return const SizedBox.shrink();
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final items = <ContextMenuButtonItem>[];
      try {
        final appL10n = AppLocalizations.of(context)!;
        final materialL10n = MaterialLocalizations.of(context);
        final value = _controller.value;
        final selection = value.selection;
        final hasSelection = selection.isValid && !selection.isCollapsed;
        final hasText = value.text.isNotEmpty;

        // Cut
        if (hasSelection) {
          items.add(
            ContextMenuButtonItem(
              onPressed: () async {
                try {
                  final start = selection.start;
                  final end = selection.end;
                  final text = value.text.substring(start, end);
                  await Clipboard.setData(ClipboardData(text: text));
                  final newText = value.text.replaceRange(start, end, '');
                  _controller.value = value.copyWith(
                    text: newText,
                    selection: TextSelection.collapsed(offset: start),
                  );
                } catch (_) {}
                hideToolbar();
              },
              label: materialL10n.cutButtonLabel,
            ),
          );
        }

        // Copy
        if (hasSelection) {
          items.add(
            ContextMenuButtonItem(
              onPressed: () async {
                try {
                  final start = selection.start;
                  final end = selection.end;
                  final text = value.text.substring(start, end);
                  await Clipboard.setData(ClipboardData(text: text));
                } catch (_) {}
                hideToolbar();
              },
              label: materialL10n.copyButtonLabel,
            ),
          );
        }

        // Paste (text or image via _handlePasteFromClipboard)
        items.add(
          ContextMenuButtonItem(
            onPressed: () {
              _handlePasteFromClipboard();
              hideToolbar();
            },
            label: materialL10n.pasteButtonLabel,
          ),
        );

        // Insert newline
        items.add(
          ContextMenuButtonItem(
            onPressed: () {
              _insertNewlineAtCursor();
              hideToolbar();
            },
            label: appL10n.chatInputBarInsertNewline,
          ),
        );

        // Select all
        if (hasText) {
          items.add(
            ContextMenuButtonItem(
              onPressed: () {
                try {
                  _controller.selection = TextSelection(
                    baseOffset: 0,
                    extentOffset: value.text.length,
                  );
                } catch (_) {}
                hideToolbar();
              },
              label: materialL10n.selectAllButtonLabel,
            ),
          );
        }
      } catch (_) {}
      return AppTextSelectionToolbar(
        anchors: anchors,
        buttonItems: items,
        selectionContext: context,
        onDismiss: onNativeDismiss,
      );
    }

    final items = defaultItems
        .map((item) {
          if (item.type != ContextMenuButtonType.paste) return item;
          return item.copyWith(
            onPressed: () {
              unawaited(_handlePasteFromClipboard());
              hideToolbar();
            },
          );
        })
        .toList(growable: false);
    return AppTextSelectionToolbar(
      anchors: anchors,
      buttonItems: items,
      selectionContext: context,
      onDismiss: onNativeDismiss,
    );
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    // Enhance hardware keyboard behavior
    final w = MediaQuery.sizeOf(node.context!).width;
    final isTabletOrDesktop = w >= AppBreakpoints.tablet;
    final isIosTablet = Platform.isIOS && isTabletOrDesktop;

    final isDown = event is KeyDownEvent;
    final key = event.logicalKey;
    final isEnter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    final isArrow =
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight;
    final isPasteV = key == LogicalKeyboardKey.keyV;

    final imeComposing =
        _controller.value.composing.isValid &&
        !_controller.value.composing.isCollapsed;
    if (key == LogicalKeyboardKey.escape && _isExpanded && !imeComposing) {
      if (isDown) _setExpanded(false);
      return KeyEventResult.handled;
    }

    // Desktop send shortcuts must survive resizing below the tablet breakpoint.
    if (isEnter && (PlatformUtils.isDesktopTarget || isTabletOrDesktop)) {
      if (!isDown) return KeyEventResult.handled; // ignore key up
      if (_composerLocked || _ownsVoiceSession) return KeyEventResult.handled;
      // Respect IME composition (e.g., Chinese Pinyin). If composing, let IME handle Enter.
      final composing = _controller.value.composing;
      final composingActive = composing.isValid && !composing.isCollapsed;
      if (composingActive) return KeyEventResult.ignored;
      final keys = HardwareKeyboard.instance.logicalKeysPressed;
      final shift =
          keys.contains(LogicalKeyboardKey.shiftLeft) ||
          keys.contains(LogicalKeyboardKey.shiftRight);
      final ctrl =
          keys.contains(LogicalKeyboardKey.controlLeft) ||
          keys.contains(LogicalKeyboardKey.controlRight);
      final meta =
          keys.contains(LogicalKeyboardKey.metaLeft) ||
          keys.contains(LogicalKeyboardKey.metaRight);
      final ctrlOrMeta = ctrl || meta;
      // Get send shortcut setting
      final sendShortcut = Provider.of<SettingsProvider>(
        node.context!,
        listen: false,
      ).desktopSendShortcut;
      if (sendShortcut == DesktopSendShortcut.ctrlEnter) {
        // Ctrl/Cmd+Enter to send, Enter to newline
        if (ctrlOrMeta) {
          unawaited(_handleSend());
        } else if (!shift) {
          _insertNewlineAtCursor();
        } else {
          // Shift+Enter also newline
          _insertNewlineAtCursor();
        }
      } else {
        // Enter to send, Shift+Enter or Ctrl/Cmd+Enter to newline (default)
        if (shift || ctrlOrMeta) {
          _insertNewlineAtCursor();
        } else {
          unawaited(_handleSend());
        }
      }
      return KeyEventResult.handled;
    }

    // Paste handling for images on iOS/macOS (tablet/desktop)
    if (isDown && isPasteV) {
      final keys = HardwareKeyboard.instance.logicalKeysPressed;
      final meta =
          keys.contains(LogicalKeyboardKey.metaLeft) ||
          keys.contains(LogicalKeyboardKey.metaRight);
      final ctrl =
          keys.contains(LogicalKeyboardKey.controlLeft) ||
          keys.contains(LogicalKeyboardKey.controlRight);
      if (meta || ctrl) {
        _handlePasteFromClipboard();
        return KeyEventResult.handled;
      }
    }

    // Arrow repeat fix only needed on iOS tablets
    if (!isIosTablet || !isArrow) return KeyEventResult.ignored;

    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    final shift =
        keys.contains(LogicalKeyboardKey.shiftLeft) ||
        keys.contains(LogicalKeyboardKey.shiftRight);
    final alt =
        keys.contains(LogicalKeyboardKey.altLeft) ||
        keys.contains(LogicalKeyboardKey.altRight) ||
        keys.contains(LogicalKeyboardKey.metaLeft) ||
        keys.contains(LogicalKeyboardKey.metaRight) ||
        keys.contains(LogicalKeyboardKey.controlLeft) ||
        keys.contains(LogicalKeyboardKey.controlRight);

    void moveOnce() {
      if (key == LogicalKeyboardKey.arrowLeft) {
        _moveCaret(-1, extend: shift, byWord: alt);
      } else if (key == LogicalKeyboardKey.arrowRight) {
        _moveCaret(1, extend: shift, byWord: alt);
      }
    }

    if (event is KeyDownEvent) {
      // Initial move
      moveOnce();
      // Start repeat timer if not already
      if (!_repeatTimers.containsKey(key)) {
        Timer? periodic;
        final starter = Timer(_repeatInitialDelay, () {
          periodic = Timer.periodic(_repeatPeriod, (_) => moveOnce());
          _repeatTimers[key] = periodic!;
        });
        // Store starter temporarily; replace when periodic begins
        _repeatTimers[key] = starter;
      }
      return KeyEventResult.handled;
    }

    if (event is KeyUpEvent) {
      // Key up -> cancel repeat
      final t = _repeatTimers.remove(key);
      try {
        t?.cancel();
      } catch (_) {}
      return KeyEventResult.handled;
    }

    return KeyEventResult.handled;
  }

  Future<String?> _savePastedImageBytes(
    String format,
    Uint8List bytes, {
    ChatInputBarController? target,
  }) async {
    File? reserved;
    try {
      final dir = await (target?._root.draftStore != null
          ? target!.uploadDirectory()
          : AppDirectories.getSystemCacheDirectory());
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final ext = format.toLowerCase();
      final fileExt = ext == 'jpeg' ? 'jpg' : ext;
      final baseName = 'paste_${DateTime.now().millisecondsSinceEpoch}';
      var counter = 0;
      while (true) {
        final suffix = counter == 0 ? '' : '_$counter';
        final file = File(p.join(dir.path, '$baseName$suffix.$fileExt'));
        try {
          await file.create(exclusive: true);
          reserved = file;
          break;
        } on FileSystemException {
          if (!await file.exists()) rethrow;
          counter++;
        }
      }
      await reserved.writeAsBytes(bytes, flush: true);
      return reserved.path;
    } catch (_) {
      if (reserved != null) await _deleteTemporaryImageSource(reserved.path);
      return null;
    }
  }

  Future<void> _deleteTemporaryImageSource(String path) async {
    try {
      await File(path).delete();
    } catch (error) {
      debugPrint(
        '[ChatInputBar] Failed to delete temporary image $path: $error',
      );
    }
  }

  void _handleInsertedContent(KeyboardInsertedContent content) {
    if (widget.mediaController?.restoringDraft ?? false) return;
    final document = _controller;
    if (document is MessageEditingController && document.nativeInputEnabled) {
      if (!document.isInputPaused) unawaited(document.insertContent(content));
      return;
    }
    final format = switch (content.mimeType.toLowerCase()) {
      'image/png' => 'png',
      'image/jpeg' || 'image/jpg' => 'jpeg',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      _ => null,
    };
    final bytes = content.data;
    if (!mounted || format == null || bytes == null || bytes.isEmpty) return;
    final pasteId = _nextImagePasteId++;
    setState(() => _pendingImagePasteIds.add(pasteId));
    unawaited(
      _enqueueInsertedImage(
        pasteId,
        format,
        bytes,
        widget.mediaController?.capture(),
        context.read<SettingsProvider>().resolveImageCompressConfig(),
      ),
    );
  }

  Future<void> _enqueueInsertedImage(
    int pasteId,
    String format,
    Uint8List bytes,
    ChatInputBarController? target,
    ImageCompressConfig compressConfig,
  ) async {
    final savedPath = await _savePastedImageBytes(
      format,
      bytes,
      target: target,
    );
    if (savedPath == null) {
      if (mounted && _pendingImagePasteIds.contains(pasteId)) {
        setState(() => _pendingImagePasteIds.remove(pasteId));
      }
      return;
    }
    final retained = target?._root.draftStore != null && target!.isValid;
    if (!retained && (!mounted || !_pendingImagePasteIds.contains(pasteId))) {
      await _deleteTemporaryImageSource(savedPath);
      return;
    }
    _pendingImagePasteIds.remove(pasteId);
    (target?.enqueueImages ?? _enqueueImages)(
      [savedPath],
      compressConfig,
      deleteSourcesAfterProcessing: true,
    );
  }

  Future<void> _handlePasteFromClipboard() async {
    if (widget.mediaController?.restoringDraft ?? false) return;
    final document = _controller;
    if (document is MessageEditingController && document.nativeInputEnabled) {
      if (document.isInputPaused) return;
      await document.performCommand('paste');
      return;
    }
    final target = widget.mediaController?.capture();
    final compressConfig = context
        .read<SettingsProvider>()
        .resolveImageCompressConfig();

    // 1) Prefer reading via super_clipboard for better Windows support
    try {
      final clipboard = SystemClipboard.instance;
      if (clipboard != null) {
        final reader = await clipboard.read();

        // Helper: read bytes for a given file format from DataReader (ClipboardReader or item)
        Future<Uint8List?> readFileBytes(
          DataReader dataReader,
          FileFormat format,
        ) async {
          try {
            final completer = Completer<Uint8List?>();
            final progress = dataReader.getFile(
              format,
              (file) async {
                try {
                  final bytes = await file.readAll();
                  if (!completer.isCompleted) completer.complete(bytes);
                } catch (e) {
                  if (!completer.isCompleted) completer.completeError(e);
                }
              },
              onError: (e) {
                if (!completer.isCompleted) completer.completeError(e);
              },
            );
            if (progress == null) {
              if (!completer.isCompleted) completer.complete(null);
            }
            return await completer.future;
          } catch (_) {
            return null;
          }
        }

        // Try aggregated formats in priority: png > jpeg > gif > webp
        Uint8List? bytes;
        String? fmt;
        if (reader.canProvide(Formats.png)) {
          bytes = await readFileBytes(reader, Formats.png);
          fmt = 'png';
        }
        bytes ??= reader.canProvide(Formats.jpeg)
            ? await readFileBytes(reader, Formats.jpeg)
            : null;
        fmt = (bytes != null && fmt == null) ? 'jpeg' : fmt;
        if (bytes == null && reader.canProvide(Formats.gif)) {
          bytes = await readFileBytes(reader, Formats.gif);
          fmt = 'gif';
        }
        if (bytes == null && reader.canProvide(Formats.webp)) {
          bytes = await readFileBytes(reader, Formats.webp);
          fmt = 'webp';
        }

        if (bytes == null) {
          // Try per-item formats
          for (final item in reader.items) {
            if (bytes == null && item.canProvide(Formats.png)) {
              bytes = await readFileBytes(item, Formats.png);
              fmt = 'png';
            }
            if (bytes == null && item.canProvide(Formats.jpeg)) {
              bytes = await readFileBytes(item, Formats.jpeg);
              fmt = 'jpeg';
            }
            if (bytes == null && item.canProvide(Formats.gif)) {
              bytes = await readFileBytes(item, Formats.gif);
              fmt = 'gif';
            }
            if (bytes == null && item.canProvide(Formats.webp)) {
              bytes = await readFileBytes(item, Formats.webp);
              fmt = 'webp';
            }
            if (bytes != null) break;
          }
        }

        if (bytes != null && bytes.isNotEmpty && fmt != null) {
          final savedPath = await _savePastedImageBytes(
            fmt,
            bytes,
            target: target,
          );
          if (!mounted) {
            if (savedPath != null) {
              await _deleteTemporaryImageSource(savedPath);
            }
            return;
          }
          if (savedPath != null) {
            (target?.enqueueImages ?? _enqueueImages)(
              [savedPath],
              compressConfig,
              deleteSourcesAfterProcessing: true,
            );
            return;
          }
        }

        // If clipboard has plain text via super_clipboard, paste it
        if (reader.canProvide(Formats.plainText)) {
          try {
            final String? text = await reader.readValue(Formats.plainText);
            if (text != null && text.isNotEmpty) {
              await _handlePastedText(text, target: target);
              return;
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    // 2) Fallback: legacy platform channel image handling
    final imageTempPaths = await ClipboardImages.getImagePaths();
    if (imageTempPaths.isNotEmpty) {
      if (target != null) {
        target.enqueueImages(
          imageTempPaths,
          compressConfig,
          deleteSourcesAfterProcessing: true,
        );
      } else {
        await _enqueueClipboardImages(imageTempPaths);
      }
      return;
    }

    // 3) Try files via platform channel on desktop (Finder/Explorer copies)
    bool handledFiles = false;
    try {
      if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
        final filePaths = await ClipboardImages.getFilePaths();
        if (filePaths.isNotEmpty) {
          final imagePaths = <String>[];
          final otherPaths = <String>[];
          for (final raw in filePaths) {
            final src = raw.startsWith('file://') ? raw.substring(7) : raw;
            if (_isImageExtension(p.basename(src))) {
              imagePaths.add(src);
            } else {
              otherPaths.add(src);
            }
          }
          (target?.enqueueImages ?? _enqueueImages)(
            imagePaths,
            compressConfig,
            deleteSourcesAfterProcessing: false,
          );

          final saved = await _copyFilesToUpload(otherPaths, target: target);
          if (saved.images.isNotEmpty) {
            (target?.enqueueImages ?? _enqueueImages)(
              saved.images,
              compressConfig,
              deleteSourcesAfterProcessing: false,
            );
          }
          if (saved.docs.isNotEmpty) {
            if (target != null) {
              target.addFiles(saved.docs);
            } else {
              _addFiles(saved.docs);
            }
          }
          handledFiles =
              imagePaths.isNotEmpty ||
              saved.images.isNotEmpty ||
              saved.docs.isNotEmpty;
        }
      }
    } catch (_) {}
    if (handledFiles) return;

    // 4) Last resort: paste text via Flutter Clipboard API
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text ?? '';
      if (text.isEmpty) return;
      await _handlePastedText(text, target: target);
    } catch (_) {}
  }

  Future<void> _handlePastedText(
    String text, {
    ChatInputBarController? target,
  }) async {
    target ??= widget.mediaController?.capture();
    if (!mounted) return;
    final settings = context.read<SettingsProvider>();
    final threshold = settings.longPasteAsFileThreshold;
    final isLongPaste =
        settings.longPasteAsFile &&
        text.characters.take(threshold + 1).length > threshold;
    if (!isLongPaste) {
      if (target != null) {
        target.insertText(text);
      } else {
        _insertPastedText(text);
      }
      return;
    }

    if (!mounted) return;
    final pasteId = _nextTextPasteId++;
    setState(() => _pendingTextPasteIds.add(pasteId));
    final previousWrite = _textPasteWriteTail;
    final writeDone = Completer<void>();
    _textPasteWriteTail = writeDone.future;

    try {
      await previousWrite;
      final retained = target?._root.draftStore != null && target!.isValid;
      if (!retained && (!mounted || !_pendingTextPasteIds.contains(pasteId))) {
        return;
      }

      File? file;
      DocumentAttachment? attachment;
      try {
        final dir =
            await (target?.uploadDirectory() ??
                AppDirectories.getUploadDirectory());
        await dir.create(recursive: true);
        file = await _reservePastedTextFile(dir);
        await file.writeAsString(text, flush: true);
        attachment = DocumentAttachment(
          path: file.path,
          fileName: p.basename(file.path),
          mime: 'text/plain',
        );
      } catch (_) {}

      if (attachment != null &&
          ((retained && target.isValid) ||
              (mounted && _pendingTextPasteIds.contains(pasteId)))) {
        if (mounted) setState(() => _pendingTextPasteIds.remove(pasteId));
        if (target != null) {
          target.addFiles([attachment]);
        } else {
          _addFiles([attachment]);
        }
        return;
      }

      await _deleteUnclaimedPastedText(file);
      if (retained && target.isValid) {
        if (mounted) setState(() => _pendingTextPasteIds.remove(pasteId));
        target.insertText(text);
        return;
      }
      if (!mounted || !_pendingTextPasteIds.contains(pasteId)) return;
      setState(() => _pendingTextPasteIds.remove(pasteId));
      _insertPastedText(text);
    } finally {
      writeDone.complete();
    }
  }

  void _insertPastedText(String text) {
    if (!mounted) return;
    text = text.replaceAll(quotePlaceholder, '');
    final value = _controller.value;
    final selection = value.selection;
    if (!selection.isValid) {
      _controller.text = value.text + text;
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    } else {
      final start = selection.start;
      final end = selection.end;
      final newText = value.text.replaceRange(start, end, text);
      _controller.value = value.copyWith(
        text: newText,
        selection: TextSelection.collapsed(offset: start + text.length),
        composing: TextRange.empty,
      );
    }
    setState(() {});
  }

  Future<File> _reservePastedTextFile(Directory dir) async {
    final baseName = 'pasted_${DateTime.now().millisecondsSinceEpoch}';
    var counter = 0;
    while (true) {
      final suffix = counter == 0 ? '' : '($counter)';
      final file = File(p.join(dir.path, '$baseName$suffix.txt'));
      try {
        return await file.create(exclusive: true);
      } on FileSystemException {
        if (!await file.exists()) rethrow;
        counter++;
      }
    }
  }

  Future<void> _deleteUnclaimedPastedText(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint(
        '[ChatInputBar] Failed to delete unclaimed pasted text ${file.path}: $error',
      );
    }
  }

  // Copy arbitrary files to upload directory (without deleting the source),
  // split into images and document attachments.
  Future<({List<String> images, List<DocumentAttachment> docs})>
  _copyFilesToUpload(
    List<String> srcPaths, {
    ChatInputBarController? target,
  }) async {
    final images = <String>[];
    final docs = <DocumentAttachment>[];
    try {
      final dir =
          await (target?.uploadDirectory() ??
              widget.mediaController?.uploadDirectory() ??
              AppDirectories.getUploadDirectory());
      for (final raw in srcPaths) {
        if (!mounted) {
          return (images: images, docs: docs);
        }
        final src = raw.startsWith('file://') ? raw.substring(7) : raw;
        if (_isImageExtension(p.basename(src))) {
          images.add(src);
          continue;
        }
        final savedPath = await FileImportHelper.copyXFile(XFile(src), dir);
        if (savedPath != null) {
          final savedName = p.basename(savedPath);
          if (_isImageExtension(savedName)) {
            images.add(savedPath);
          } else {
            final mime = _inferMimeByExtension(savedName);
            docs.add(
              DocumentAttachment(
                path: savedPath,
                fileName: savedName,
                mime: mime,
              ),
            );
          }
        }
      }
    } catch (_) {}
    return (images: images, docs: docs);
  }

  // Build a responsive left action bar that hides overflowing actions
  // into an anchored "+" menu using DesktopContextMenu style.
  Widget _buildResponsiveLeftActions(BuildContext context) {
    const double spacing = 8;
    const double normalButtonW = 32; // 20 + padding(6*2)
    const double modelButtonW = 30; // 28 + padding(1*2)
    const double plusButtonW = 32;

    final l10n = AppLocalizations.of(context)!;
    VoidCallback? lockTap(VoidCallback? callback) {
      if (_composerLocked) return null;
      return callback;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final List<_OverflowAction> actions = [];
        int? reasoningActionIndex;

        // Model select (always present; can be hidden if overflow)
        actions.add(
          _OverflowAction(
            width: (widget.modelIcon != null) ? modelButtonW : normalButtonW,
            builder: () => _CompactIconButton(
              tooltip: l10n.chatInputBarSelectModelTooltip,
              icon: Lucide.Boxes,
              modelIcon: true,
              onTap: lockTap(widget.onSelectModel),
              onLongPress: lockTap(widget.onLongPressSelectModel),
              child: widget.modelIcon,
            ),
            menu: DesktopContextMenuItem(
              icon: Lucide.Boxes,
              label: l10n.chatInputBarSelectModelTooltip,
              onTap: lockTap(widget.onSelectModel),
            ),
          ),
        );

        // Search button (stateful icon depending on provider config)
        final settings = context.watch<SettingsProvider>();
        final ap = context.watch<AssistantProvider>();
        final currentProviderKey = widget.chatModelProviderKey;
        final currentModelId = widget.chatModelId;
        final cfg = (currentProviderKey != null)
            ? settings.getProviderConfig(currentProviderKey)
            : null;
        // Check built-in tools state using helper
        final toolsState = BuiltInToolsHelper.getActiveTools(
          cfg: cfg,
          modelId: currentModelId,
        );
        final builtinSearchActive = toolsState.searchActive;
        final appSearchEnabled = ap.currentSearchEnabled;
        final brandAsset = (() {
          if (!appSearchEnabled || builtinSearchActive) return null;
          final services = settings.searchServices;
          final sel = settings.searchServiceSelected.clamp(
            0,
            services.isNotEmpty ? services.length - 1 : 0,
          );
          final options = services.isNotEmpty
              ? services[sel]
              : SearchServiceOptions.defaultOption;
          final svc = SearchService.getService(options);
          return BrandAssets.assetForName(svc.name);
        })();

        // Search button
        if (widget.onOpenSearch != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () {
                // Not enabled at all -> default globe
                if (!appSearchEnabled && !builtinSearchActive) {
                  return _CompactIconButton(
                    tooltip: l10n.chatInputBarOnlineSearchTooltip,
                    icon: Lucide.Globe,
                    active: false,
                    onTap: lockTap(widget.onOpenSearch),
                  );
                }
                // Built-in search -> magnifier icon in theme color
                if (builtinSearchActive) {
                  return _CompactIconButton(
                    tooltip: l10n.chatInputBarOnlineSearchTooltip,
                    icon: Lucide.Search,
                    active: true,
                    onTap: lockTap(widget.onOpenSearch),
                  );
                }
                // External provider search -> brand icon
                return _CompactIconButton(
                  tooltip: l10n.chatInputBarOnlineSearchTooltip,
                  icon: Lucide.Globe,
                  active: true,
                  onTap: lockTap(widget.onOpenSearch),
                  childBuilder: (c) {
                    final asset = brandAsset;
                    if (asset != null) {
                      if (asset.endsWith('.svg')) {
                        return SvgPicture.asset(
                          asset,
                          width: 20,
                          height: 20,
                          colorFilter: ColorFilter.mode(c, BlendMode.srcIn),
                        );
                      } else {
                        return Image.asset(
                          asset,
                          width: 20,
                          height: 20,
                          color: c,
                          colorBlendMode: BlendMode.srcIn,
                        );
                      }
                    } else {
                      return Icon(Lucide.Globe, size: 20, color: c);
                    }
                  },
                );
              },
              menu: () {
                // Prefer vector icon if brandAsset is svg, otherwise pick reasonable default
                if (!appSearchEnabled && !builtinSearchActive) {
                  return DesktopContextMenuItem(
                    icon: Lucide.Globe,
                    label: l10n.chatInputBarOnlineSearchTooltip,
                    onTap: lockTap(widget.onOpenSearch),
                  );
                }
                if (builtinSearchActive) {
                  return DesktopContextMenuItem(
                    icon: Lucide.Search,
                    label: l10n.chatInputBarOnlineSearchTooltip,
                    onTap: lockTap(widget.onOpenSearch),
                  );
                }
                if (brandAsset != null && brandAsset.endsWith('.svg')) {
                  return DesktopContextMenuItem(
                    svgAsset: brandAsset,
                    label: l10n.chatInputBarOnlineSearchTooltip,
                    onTap: lockTap(widget.onOpenSearch),
                  );
                }
                return DesktopContextMenuItem(
                  icon: Lucide.Globe,
                  label: l10n.chatInputBarOnlineSearchTooltip,
                  onTap: lockTap(widget.onOpenSearch),
                );
              }(),
            ),
          );
        }

        if (widget.supportsReasoning || widget.showResponseSpeedAction) {
          final reasoning = widget.supportsReasoning;
          final request = widget.reasoning ?? ReasoningRequest.auto;
          final tooltip = reasoning
              ? l10n.chatInputBarReasoningStrengthTooltip
              : l10n.responseSpeedLabel;
          final compactLabel = reasoning && settings.showReasoningLevelBadge
              ? _reasoningCompactLabel(
                  l10n,
                  request,
                  customBudget: widget.reasoningCustomBudget,
                )
              : null;
          reasoningActionIndex = actions.length;
          actions.add(
            _OverflowAction(
              width: compactLabel == null
                  ? normalButtonW
                  : _reasoningButtonWidth(compactLabel),
              builder: () => _CompactIconButton(
                key: widget.reasoningButtonKey,
                tooltip: tooltip,
                icon: reasoning ? Lucide.Brain : Lucide.Zap,
                active: reasoning && widget.reasoningActive,
                badge: compactLabel,
                onTap: lockTap(widget.onConfigureReasoning),
                childBuilder: reasoning
                    ? (c) => ReasoningIcons.levelIcon(
                        request.level,
                        size: 20,
                        color: c,
                      )
                    : null,
              ),
              menu: DesktopContextMenuItem(
                icon: reasoning ? null : Lucide.Zap,
                svgAsset: reasoning
                    ? ReasoningIcons.assetForLevel(request.level)
                    : null,
                label: compactLabel == null
                    ? tooltip
                    : '$tooltip · $compactLabel',
                onTap: lockTap(widget.onConfigureReasoning),
              ),
            ),
          );
        }

        if (widget.showWorkspaceButton) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => ToolPermissionDot(
                conversationId: widget.conversationId,
                child: _CompactIconButton(
                  tooltip: l10n.workspaceEntryTooltip,
                  icon: Lucide.FolderCode,
                  active: widget.workspaceActive,
                  onTap: lockTap(widget.onOpenWorkspace),
                ),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.FolderCode,
                label: l10n.workspaceEntryTooltip,
                onTap: lockTap(widget.onOpenWorkspace),
              ),
            ),
          );
        }

        if (widget.onOpenSkills != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.workspaceEntrySessionSkills,
                icon: Lucide.WandSparkles,
                active: widget.skillsActive,
                onTap: lockTap(widget.onOpenSkills),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.WandSparkles,
                label: l10n.workspaceEntrySessionSkills,
                onTap: lockTap(widget.onOpenSkills),
              ),
            ),
          );
        }

        // Tools menu also includes independent browser navigation on desktop.
        if (widget.showToolsButton) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => ToolPermissionDot(
                conversationId: widget.showWorkspaceButton
                    ? null
                    : widget.conversationId,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    _CompactIconButton(
                      tooltip: widget.toolsConnectionIssue
                          ? '${l10n.chatInputBarToolsTooltip} · ${l10n.mcpPageStatusFailed}'
                          : l10n.chatInputBarToolsTooltip,
                      icon: Lucide.ToolCase,
                      active: widget.toolsActive,
                      onTap: lockTap(widget.onOpenTools),
                      onLongPress: lockTap(widget.onLongPressTools),
                    ),
                    if (widget.toolsConnectionIssue)
                      Positioned(
                        right: 3,
                        bottom: 3,
                        child: IgnorePointer(
                          child: Container(
                            key: const ValueKey('chat-tools-connection-issue'),
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.error,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.ToolCase,
                label: l10n.chatInputBarToolsTooltip,
                onTap: lockTap(widget.onOpenTools),
              ),
            ),
          );
        }

        if (widget.showQuickPhraseButton && widget.onQuickPhrase != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.chatInputBarQuickPhraseTooltip,
                icon: Lucide.Zap,
                onTap: lockTap(widget.onQuickPhrase),
                onLongPress: lockTap(widget.onLongPressQuickPhrase),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Zap,
                label: l10n.chatInputBarQuickPhraseTooltip,
                onTap: lockTap(widget.onQuickPhrase),
              ),
            ),
          );
        }

        if (widget.onPickCamera != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.bottomToolsSheetCamera,
                icon: Lucide.Camera,
                onTap: lockTap(widget.onPickCamera),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Camera,
                label: l10n.bottomToolsSheetCamera,
                onTap: lockTap(widget.onPickCamera),
              ),
            ),
          );
        }

        if (widget.onPickPhotos != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.bottomToolsSheetPhotos,
                icon: Lucide.Image,
                onTap: lockTap(widget.onPickPhotos),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Image,
                label: l10n.bottomToolsSheetPhotos,
                onTap: lockTap(widget.onPickPhotos),
              ),
            ),
          );
        }

        if (widget.onUploadFiles != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.bottomToolsSheetUpload,
                icon: Lucide.Paperclip,
                onTap: lockTap(widget.onUploadFiles),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Paperclip,
                label: l10n.bottomToolsSheetUpload,
                onTap: lockTap(widget.onUploadFiles),
              ),
            ),
          );
        }

        if (widget.onOpenBrowser != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.browserOpen,
                icon: Lucide.AppWindow,
                onTap: lockTap(widget.onOpenBrowser),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.AppWindow,
                label: l10n.browserOpen,
                onTap: lockTap(widget.onOpenBrowser),
              ),
            ),
          );
        }

        if (widget.onToggleLearningMode != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.instructionInjectionTitle,
                icon: Lucide.Layers,
                active: widget.learningModeActive,
                onTap: lockTap(widget.onToggleLearningMode),
                onLongPress: lockTap(widget.onLongPressLearning),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Layers,
                label: l10n.instructionInjectionTitle,
                onTap: lockTap(widget.onToggleLearningMode),
              ),
            ),
          );
        }

        if (widget.onOpenWorldBook != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.worldBookTitle,
                icon: Lucide.BookOpen,
                active: widget.worldBookActive,
                onTap: lockTap(widget.onOpenWorldBook),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.BookOpen,
                label: l10n.worldBookTitle,
                onTap: lockTap(widget.onOpenWorldBook),
              ),
            ),
          );
        }

        if (widget.onClearContext != null) {
          Future<void> showContextMenu() async {
            if (_contextManagementMenuOpen) return;
            _contextManagementMenuOpen = true;
            try {
              final conversationId = widget.conversationId;
              final chat = context.read<ChatService?>();
              final config = conversationId == null || chat == null
                  ? null
                  : await chat.compressionConfig(
                      conversationId,
                      context.read<SettingsProvider>().compressionDefaults,
                    );
              if (!context.mounted || widget.conversationId != conversationId) {
                return;
              }
              await showDesktopAnchoredMenu(
                context,
                anchorKey: _contextMgmtAnchorKey,
                items: [
                  if (conversationId != null && chat != null && config != null)
                    DesktopContextMenuItem(
                      icon: Lucide.Sparkles,
                      label: l10n.compressionAutoTitle,
                      checked: config.mode == AutoCompressionMode.auto,
                      onTap: _savingAutoCompression
                          ? null
                          : () async {
                              if (_savingAutoCompression) return;
                              _savingAutoCompression = true;
                              try {
                                await chat.setAutoCompressionEnabled(
                                  conversationId,
                                  config.mode != AutoCompressionMode.auto,
                                );
                              } catch (error) {
                                if (context.mounted) {
                                  showAppSnackBar(
                                    context,
                                    message: error.toString(),
                                    type: NotificationType.error,
                                  );
                                }
                              } finally {
                                _savingAutoCompression = false;
                              }
                            },
                    ),
                  if (widget.onContextOperations != null)
                    DesktopContextMenuItem(
                      icon: Lucide.History,
                      label: l10n.contextOperationsTitle,
                      onTap: widget.onContextOperations,
                    ),
                  if (widget.onCompressContext != null)
                    DesktopContextMenuItem(
                      icon: Lucide.package2,
                      label: l10n.compressContext,
                      onTap: lockTap(widget.onCompressContext),
                    ),
                  DesktopContextMenuItem(
                    icon: Lucide.Eraser,
                    label: l10n.bottomToolsSheetClearContext,
                    onTap: lockTap(widget.onClearContext),
                  ),
                ],
              );
            } catch (error) {
              if (context.mounted) {
                showAppSnackBar(
                  context,
                  message: error.toString(),
                  type: NotificationType.error,
                );
              }
            } finally {
              _contextManagementMenuOpen = false;
            }
          }

          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => Container(
                key: _contextMgmtAnchorKey,
                child: _CompactIconButton(
                  tooltip: l10n.contextManagement,
                  icon: Lucide.Eraser,
                  onTap: showContextMenu,
                ),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Eraser,
                label: l10n.contextManagement,
                onTap: showContextMenu,
              ),
            ),
          );
        }

        if (widget.showMiniMapButton) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.miniMapTooltip,
                icon: Lucide.Map,
                onTap: lockTap(widget.onOpenMiniMap),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Map,
                label: l10n.miniMapTooltip,
                onTap: lockTap(widget.onOpenMiniMap),
              ),
            ),
          );
        }

        if (widget.showOcrButton && widget.onToggleOcr != null) {
          actions.add(
            _OverflowAction(
              width: normalButtonW,
              builder: () => _CompactIconButton(
                tooltip: l10n.chatInputBarOcrTooltip,
                icon: Lucide.Eye,
                active: widget.ocrActive,
                onTap: lockTap(widget.onToggleOcr),
              ),
              menu: DesktopContextMenuItem(
                icon: Lucide.Eye,
                label: l10n.chatInputBarOcrTooltip,
                onTap: lockTap(widget.onToggleOcr),
              ),
            ),
          );
        }

        // Compute total width with spacing to see if overflow is needed
        double full = 0;
        for (var i = 0; i < actions.length; i++) {
          if (i > 0) full += spacing;
          full += actions[i].width;
        }

        final maxW = constraints.maxWidth;
        int visibleCount = actions.length;
        if (full > maxW) {
          // First pass: include as many as possible ignoring the +
          double used = 0;
          visibleCount = 0;
          for (var i = 0; i < actions.length; i++) {
            final add = (visibleCount > 0 ? spacing : 0) + actions[i].width;
            if (used + add <= maxW) {
              used += add;
              visibleCount++;
            } else {
              break;
            }
          }
          // Ensure + button fits; remove items until it does
          while (visibleCount > 0 && used + spacing + plusButtonW > maxW) {
            // remove last
            used -= actions[visibleCount - 1].width;
            if (visibleCount - 1 > 0) used -= spacing;
            visibleCount--;
          }
        }

        final overflowItems = actions.sublist(visibleCount);

        final children = <Widget>[];
        for (var i = 0; i < visibleCount; i++) {
          if (i > 0) children.add(const SizedBox(width: spacing));
          children.add(actions[i].builder());
        }

        if (overflowItems.isNotEmpty) {
          if (children.isNotEmpty) children.add(const SizedBox(width: spacing));
          final menuItems = overflowItems
              .map((e) => e.menu)
              .toList(growable: false);
          children.add(
            Container(
              key: _leftOverflowAnchorKey,
              child: _CompactIconButton(
                key:
                    reasoningActionIndex != null &&
                        reasoningActionIndex >= visibleCount
                    ? widget.reasoningButtonKey
                    : null,
                tooltip: l10n.chatInputBarMoreTooltip,
                icon: Lucide.Plus,
                onTap: () {
                  showDesktopAnchoredMenu(
                    context,
                    anchorKey: _leftOverflowAnchorKey,
                    items: menuItems,
                  );
                },
              ),
            ),
          );
        }

        return Row(children: children);
      },
    );
  }

  String _inferMimeByExtension(String name) {
    final mediaMime = inferMediaMimeFromSource(name);
    if (mediaMime.isNotEmpty) return mediaMime;
    final lower = name.toLowerCase();
    // Documents / text
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.js')) return 'application/javascript';
    if (lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.endsWith('.markdown') ||
        lower.endsWith('.mdx')) {
      return 'text/plain';
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) return 'text/html';
    if (lower.endsWith('.xml')) return 'application/xml';
    if (lower.endsWith('.yml') || lower.endsWith('.yaml')) {
      return 'application/x-yaml';
    }
    if (lower.endsWith('.py')) return 'text/x-python';
    if (lower.endsWith('.java')) return 'text/x-java-source';
    if (lower.endsWith('.kt') || lower.endsWith('.kts')) return 'text/x-kotlin';
    if (lower.endsWith('.dart')) return 'text/x-dart';
    if (lower.endsWith('.ts')) return 'text/typescript';
    if (lower.endsWith('.tsx')) return 'text/tsx';
    return 'application/octet-stream';
  }

  bool _isImageExtension(String name) {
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

  Future<void> _enqueueClipboardImages(List<String> srcPaths) async {
    try {
      final compressConfig = context
          .read<SettingsProvider>()
          .resolveImageCompressConfig();
      final ready = <String>[];
      final temporary = <String>[];
      for (var raw in srcPaths) {
        try {
          // Normalize path (strip file:// if present)
          final src = raw.startsWith('file://') ? raw.substring(7) : raw;
          // If already under upload directory, just keep it
          if (src.contains('/upload/') || src.contains('\\upload\\')) {
            ready.add(src);
            continue;
          }
          if (await File(src).exists()) temporary.add(src);
        } catch (_) {
          // skip single file errors
        }
      }
      _addImages(ready);
      _enqueueImages(
        temporary,
        compressConfig,
        deleteSourcesAfterProcessing: true,
      );
    } catch (_) {}
  }

  void _moveCaret(int dir, {bool extend = false, bool byWord = false}) {
    final text = _controller.text;
    if (text.isEmpty) return;
    TextSelection sel = _controller.selection;
    if (!sel.isValid) {
      final off = dir < 0 ? text.length : 0;
      _controller.selection = TextSelection.collapsed(offset: off);
      return;
    }

    int nextOffset(int from, int direction) {
      if (!byWord) return (from + direction).clamp(0, text.length);
      // Move by simple word boundary: skip whitespace; then skip non-whitespace
      int i = from;
      if (direction < 0) {
        // Move left
        while (i > 0 && text[i - 1].trim().isEmpty) {
          i--;
        }
        while (i > 0 && text[i - 1].trim().isNotEmpty) {
          i--;
        }
      } else {
        // Move right
        while (i < text.length && text[i].trim().isEmpty) {
          i++;
        }
        while (i < text.length && text[i].trim().isNotEmpty) {
          i++;
        }
      }
      return i.clamp(0, text.length);
    }

    if (extend) {
      final newExtent = nextOffset(sel.extentOffset, dir);
      _controller.selection = sel.copyWith(extentOffset: newExtent);
    } else {
      final base = dir < 0 ? sel.start : sel.end;
      final collapsed = nextOffset(base, dir);
      _controller.selection = TextSelection.collapsed(offset: collapsed);
    }
    setState(() {});
  }

  Future<void> _imageQualityWork = Future<void>.value();

  bool _sameImageSession(int revision, List<_DraftImage> images) =>
      mounted &&
      revision == _draftReplacementRevision &&
      images.every(_images.contains);

  EditorImage _editorInput(_DraftImage image) => EditorImage(
    id: image.id,
    path: image.path,
    sourcePath: image.sourcePath,
    document: image.edits,
    failed: _failedImageIds.contains(image.id),
  );

  List<String> _ownedImagePaths(
    ChatInputBarController target,
    Iterable<_DraftImage> images, {
    Set<String> keep = const {},
  }) => {
    for (final image in images)
      for (final path
          in target.persistent
              ? [image.path, if (image.sourcePath != null) image.sourcePath!]
              : image.ownedFiles)
        if (!keep.contains(path)) path,
  }.toList();

  Future<void> _releaseReplacedImageFiles(
    ChatInputBarController target,
    Iterable<String> paths,
  ) async {
    if (paths.isEmpty) return;
    try {
      final store = target._root.draftStore;
      final owner = target._owner ?? target._root.draftOwnerId;
      if (target.persistent && store != null && owner != null) {
        await store.releaseReplacedFiles(owner, paths);
      } else {
        final directory = await target.uploadDirectory();
        for (final path in paths.toSet()) {
          if (p.isWithin(directory.path, path) &&
              !_docs.any((doc) => doc.path == path) &&
              !_images.any(
                (image) => image.path == path || image.sourcePath == path,
              )) {
            await UploadDedupe.deleteIfUnshared(path);
          }
        }
      }
    } catch (error) {
      debugPrint('[ChatInputBar] Failed to clean replaced image: $error');
    }
  }

  Future<void> _openDraftViewer(int index) async {
    if (_composerLocked) return;
    final clicked = _images[index];
    final images = _images
        .where(
          (i) =>
              !_processingImageIds.contains(i.id) &&
              !_failedImageIds.contains(i.id),
        )
        .toList();
    final initial = images.indexOf(clicked);
    if (initial < 0) return;
    final revision = _draftReplacementRevision;
    final hadFocus = widget.focusNode?.hasFocus ?? false;
    widget.focusNode?.unfocus();
    final target = (widget.mediaController ?? _ownedNativeMedia).capture();
    final settings = context.read<SettingsProvider>();
    await ImageViewerPage(
      images: images.map((i) => i.path).toList(),
      initialIndex: initial,
      draft: ImageViewerDraftMode(
        onEdit: (i) async {
          await _imageQualityWork;
          if (!_sameImageSession(revision, images)) return false;
          final completed = await _openImageEditor(_images.indexOf(images[i]));
          return completed || !_sameImageSession(revision, images);
        },
        qualityOf: (i) => images[i].quality ?? settings.imageUploadQuality,
        customQualityOf: (i) =>
            images[i].customQuality ?? settings.imageCompressCustomQuality,
        originalAvailable: (i) =>
            images[i].sourceIsOriginal && images[i].sourcePath != null,
        onQualityChanged: (i, quality, custom) async {
          final image = images[i], version = ++images[i].qualityRevision;
          setState(() => image.changingQuality = true);
          final previousWork = _imageQualityWork;
          final finished = Completer<void>();
          _imageQualityWork = finished.future;
          try {
            await previousWork;
            if (!_sameImageSession(revision, images) ||
                !target.isValid ||
                image.qualityRevision != version) {
              return image.path;
            }
            final source = image.sourcePath ?? image.path;
            final dir = await target.uploadDirectory();
            final result = await ImageEditRenderer.export(
              sourcePath: source,
              document: image.edits,
              directory: dir,
              config: SettingsProvider.configFor(
                quality,
                custom: custom ?? settings.imageCompressCustomQuality,
                includeTransparent: settings.imageCompressTransparentEnabled,
              ),
            );
            if (!_sameImageSession(revision, images) ||
                !target.isValid ||
                image.qualityRevision != version) {
              if (!result.reused &&
                  !images.any(
                    (i) => i.path == result.path || i.sourcePath == result.path,
                  )) {
                await UploadDedupe.deleteIfUnshared(result.path);
              }
              return image.path;
            }
            final previous = _ownedImagePaths(
              target,
              [image],
              keep: {source, result.path},
            );
            setState(() {
              image.sourcePath ??= source;
              if (!result.reused) image.ownedFiles.add(result.path);
              image.ownedFiles.removeAll(previous);
              image.path = result.path;
              image.quality = quality;
              image.customQuality = custom;
            });
            unawaited(_releaseReplacedImageFiles(target, previous));
            return result.path;
          } finally {
            if (mounted &&
                _images.contains(image) &&
                version == image.qualityRevision) {
              setState(() => image.changingQuality = false);
            }
            finished.complete();
          }
        },
      ),
    ).open(context);
    if (mounted && revision == _draftReplacementRevision && hadFocus) {
      widget.focusNode?.requestFocus();
    }
  }

  Future<bool> _openImageEditor(int index) async {
    if (_composerLocked || index < 0 || index >= _images.length) return false;
    final clicked = _images[index];
    final images = _images
        .where((i) => !_processingImageIds.contains(i.id))
        .toList();
    final initial = images.indexOf(clicked);
    if (initial < 0) return false;
    final revision = _draftReplacementRevision;
    final target = (widget.mediaController ?? _ownedNativeMedia).capture();
    final settings = context.read<SettingsProvider>();
    final hadFocus = widget.focusNode?.hasFocus ?? false;
    widget.focusNode?.unfocus();
    final result = await Navigator.of(context).push<bool>(
      PageRouteBuilder(
        opaque: false,
        pageBuilder: (ctx, _, __) => ImageEditorPage(
          images: images.map(_editorInput).toList(),
          initialIndex: initial,
          onSave: (documents) async {
            final writes = <_DraftImage, UploadWrite>{};
            try {
              if (!_sameImageSession(revision, images) || !target.isValid) {
                throw StateError('Draft changed');
              }
              final dir = await target.uploadDirectory();
              for (final entry in documents.entries) {
                final image = images.firstWhere((i) => i.id == entry.key);
                writes[image] = await ImageEditRenderer.export(
                  sourcePath: image.sourcePath ?? image.path,
                  document: entry.value,
                  directory: dir,
                  config: SettingsProvider.configFor(
                    image.quality ?? settings.imageUploadQuality,
                    custom:
                        image.customQuality ??
                        settings.imageCompressCustomQuality,
                    includeTransparent:
                        settings.imageCompressTransparentEnabled,
                  ),
                );
              }
              if (!_sameImageSession(revision, images) || !target.isValid) {
                throw StateError('Draft changed');
              }
              final previousPaths = <String>[];
              setState(() {
                for (final entry in writes.entries) {
                  final image = entry.key;
                  image.sourcePath ??= image.path;
                  final retired = _ownedImagePaths(
                    target,
                    [image],
                    keep: {image.sourcePath!, entry.value.path},
                  );
                  previousPaths.addAll(retired);
                  image.ownedFiles.removeAll(retired);
                  if (!entry.value.reused) {
                    image.ownedFiles.add(entry.value.path);
                  }
                  entry.key.path = entry.value.path;
                  entry.key.edits = documents[entry.key.id]!;
                }
              });
              unawaited(_releaseReplacedImageFiles(target, previousPaths));
            } catch (_) {
              for (final entry in writes.entries) {
                if (!entry.value.reused &&
                    entry.value.path != entry.key.path &&
                    entry.value.path != entry.key.sourcePath) {
                  await UploadDedupe.deleteIfUnshared(entry.value.path);
                }
              }
              rethrow;
            }
          },
          onRetry: (id) async {
            if (!_sameImageSession(revision, images) || !target.isValid) {
              return null;
            }
            final image = images.firstWhere((i) => i.id == id);
            final dir = await target.uploadDirectory();
            final source = image.sourcePath ?? image.path;
            final config = SettingsProvider.configFor(
              image.quality ?? settings.imageUploadQuality,
              custom:
                  image.customQuality ?? settings.imageCompressCustomQuality,
              includeTransparent: settings.imageCompressTransparentEnabled,
            );
            final prepared = await ImageEditRenderer.prepareDraft(
              source,
              dir,
              config,
              image.edits,
              reuseSourceInPlace:
                  target.persistent || image.ownedFiles.contains(source),
            );
            if (prepared == null) return null;
            final writes = [prepared.source, ?prepared.image];
            if (!_sameImageSession(revision, images) || !target.isValid) {
              for (final write in writes) {
                if (!write.reused && write.path != source) {
                  await UploadDedupe.deleteIfUnshared(write.path);
                }
              }
              return null;
            }
            setState(() {
              image.sourcePath = prepared.source.path;
              for (final write in writes) {
                if (!write.reused && write.path != source) {
                  image.ownedFiles.add(write.path);
                }
              }
              if (prepared.image case final saved?) {
                image.path = saved.path;
                _failedImageIds.remove(id);
              }
            });
            return prepared.image == null ? null : _editorInput(image);
          },
          onRemove: (id) {
            if (!_sameImageSession(revision, images)) return;
            final at = _images.indexWhere((i) => i.id == id);
            if (at >= 0) _removeImageAt(at);
            images.removeWhere((i) => i.id == id);
          },
        ),
      ),
    );
    if (mounted && revision == _draftReplacementRevision && hadFocus) {
      widget.focusNode?.requestFocus();
    }
    return result ?? false;
  }

  Widget _buildImageAttachmentPreview(
    BuildContext context,
    int idx,
    bool isDark,
  ) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final previewFill = theme.colorScheme.onSurface.withValues(alpha: 0.045);
    final previewBorder = theme.colorScheme.onSurface.withValues(alpha: 0.07);
    final image = _images[idx];
    final processing = _processingImageIds.contains(image.id);
    final failed = !processing && _failedImageIds.contains(image.id);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        _DraftImageTapTarget(
          key: ValueKey('chat-input-image-preview:$idx'),
          label: l10n.imageViewerPageImageLabel(idx + 1, _images.length),
          onTap: processing || _composerLocked
              ? null
              : () {
                  if (failed) {
                    unawaited(_openImageEditor(idx));
                  } else {
                    unawaited(_openDraftViewer(idx));
                  }
                },
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: previewBorder, width: 1),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: processing
                  ? ColoredBox(
                      color: theme.colorScheme.scrim,
                      child: const SizedBox(width: 88, height: 88),
                    )
                  : Image(
                      image: ResizeImage(
                        FileImage(File(image.path)),
                        width: (88 * MediaQuery.devicePixelRatioOf(context))
                            .ceil(),
                        height: (88 * MediaQuery.devicePixelRatioOf(context))
                            .ceil(),
                        policy: ResizeImagePolicy.fit,
                      ),
                      width: 88,
                      height: 88,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        width: 88,
                        height: 88,
                        color: previewFill,
                        child: Icon(
                          Icons.broken_image,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.45,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
        Positioned.fill(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            child: processing
                ? IgnorePointer(
                    key: ValueKey('chat-input-image-processing:${image.id}'),
                    child: Tooltip(
                      message: l10n.chatInputBarImageProcessing,
                      child: Container(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.scrim.withValues(
                            alpha: 0.32,
                          ),
                          borderRadius: BorderRadius.circular(9),
                        ),
                        alignment: Alignment.center,
                        child: const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Colors
                                  .white, // color-gate: ignore (on scrim over photo)
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('image-idle')),
          ),
        ),
        if (failed)
          Positioned(
            left: 4,
            bottom: 4,
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: theme.colorScheme.tertiary,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.priority_high,
                size: 12,
                color: theme.colorScheme.onTertiary,
              ),
            ),
          ),
        Positioned(
          right: 4,
          top: 4,
          child: IosCardPress(
            key: ValueKey('chat-input-image-remove:$idx'),
            haptics: false,
            baseColor: theme.colorScheme.scrim.withValues(
              alpha: isDark ? 0.50 : 0.46,
            ),
            pressedScale: 0.94,
            borderRadius: BorderRadius.circular(_imageRemoveButtonSize / 2),
            padding: EdgeInsets.zero,
            duration: const Duration(milliseconds: 140),
            onTap: () => _removeImageAt(idx),
            child: const SizedBox(
              width: _imageRemoveButtonSize,
              height: _imageRemoveButtonSize,
              child: Icon(
                Icons.close,
                size: 11,
                color: Colors.white, // color-gate: ignore (on scrim over photo)
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInlineAttachmentPreviews(BuildContext context, bool isDark) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.xxs,
      ),
      child: SizedBox(
        height: ComposerAttachmentCard.heightFor(context),
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: _images.length + _docs.length,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (context, index) {
            if (index < _images.length) {
              return KeyedSubtree(
                key: index == 0
                    ? const ValueKey('chat-input-image-previews')
                    : ValueKey(_images[index].id),
                child: _buildImageAttachmentPreview(context, index, isDark),
              );
            }
            final docIndex = index - _images.length;
            final file = _docs[docIndex];
            return KeyedSubtree(
              key: docIndex == 0
                  ? const ValueKey('chat-input-document-previews')
                  : ValueKey(file.path),
              child: ComposerAttachmentCard(
                key: ValueKey(file.path),
                file: file,
                notice: _documentNotice(file),
                removeKey: ValueKey('chat-input-document-remove:$docIndex'),
                onRemove: () => _removeDocumentAt(docIndex),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _configureNativeOwner(context);
    final theme = Theme.of(context);
    final settings = context.watch<SettingsProvider>();
    final selectedAsrService = settings.selectedAsrService;
    final asr = widget.asrProvider;
    final showVoiceInput =
        asr != null &&
        !asr.isActive &&
        ((selectedAsrService != null && asr.canUse(selectedAsrService)) ||
            _modelAcceptsAudio(settings));
    final holdLayer = _holdLayerWanted(showVoiceInput);
    _holdHintActive = holdLayer && !settings.aipHoldTalkHintSeen;
    final isDark = theme.brightness == Brightness.dark;
    final inputFillColor = _inputFillColor(
      theme: theme,
      backgroundImageActive: widget.backgroundImageActive,
      lightOpacity: widget.inputBackgroundOpacityLight,
      darkOpacity: widget.inputBackgroundOpacityDark,
    );
    final hasText = _controller.text.trim().isNotEmpty;
    final hasImages = _images.isNotEmpty;
    final hasDocs = _docs.isNotEmpty;
    final hasInput = hasText || hasImages || hasDocs || _uiContext != null;
    _supportsImagesApiRouting(context);
    final bool isMobileLayout =
        MediaQuery.sizeOf(context).width < AppBreakpoints.tablet;
    final isDesktop = PlatformUtils.isDesktopTarget;
    // AI Pilot（0.2.10）：单行圆角胶囊只在手机上用；桌面平台（含窄窗口）沿用原来的两行布局
    final bool capsuleLayout = isMobileLayout && !isDesktop;
    // AI Pilot（0.2.12）：手机横屏时输入栏收矮（外间距 4/8 → 2/2，按钮 32 → 28，胶囊内上下留白 2 → 0），
    // 把高度让给消息区；竖屏、平板、桌面都不变。
    final bool landscapeCompact =
        capsuleLayout &&
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final editorFontSize = isDesktop ? 14 * settings.chatFontScale : 15.0;
    final expandedLayout = _expandedLayout;
    // AI Pilot（0.2.10）：手机上单行圆角胶囊（更圆的角）
    final composerRadius = capsuleLayout ? 26.0 : 20.0;
    if (!expandedLayout) _scheduleExpandCheck();
    _hostDrawer = InteractiveDrawer.maybeControllerOf(context);

    // 0.2.10：输入区（编辑框 + 按住说话层 + 展开按钮）。手机单行胶囊和宽屏原来的两行布局共用。
    Widget buildEditorStack({required bool capsule}) {
      return Stack(
        key: _textAreaKey,
        fit: expandedLayout ? StackFit.expand : StackFit.loose,
        children: [
            _buildPaddedEditor(
              padding: EdgeInsetsDirectional.fromSTEB(
                capsule ? 4.0 : AppSpacing.md,
                capsule
                    ? (landscapeCompact ? 0.0 : 2.0)
                    : (isDesktop
                          ? AppSpacing.xs
                          : AppSpacing.xxs),
                expandedLayout || _canExpand
                    ? _expandButtonExtent +
                          AppSpacing.xs
                    : (capsule ? 4.0 : AppSpacing.md),
                capsule
                    ? (landscapeCompact ? 0.0 : 2.0)
                    : (isDesktop
                          ? AppSpacing.sm
                          : AppSpacing.xs),
              ),
              child: Focus(
                onKeyEvent: _handleKeyEvent,
                child: Builder(
                  builder: (ctx) {
                    // Desktop: show a right-click context menu with paste/cut/copy/select all
                    // Future<void> _showDesktopContextMenu(Offset globalPos) async {
                    //   bool isDesktop = false;
                    //   try { isDesktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux; } catch (_) {}
                    //   if (!isDesktop) return;
                    //   // Ensure input has focus so operations apply correctly
                    //   try { widget.focusNode?.requestFocus(); } catch (_) {}
                    //
                    //   final sel = _controller.selection;
                    //   final hasSelection = sel.isValid && !sel.isCollapsed;
                    //   final hasText = _controller.text.isNotEmpty;
                    //
                    //   final l10n = MaterialLocalizations.of(ctx);
                    //   await showDesktopContextMenuAt(
                    //     ctx,
                    //     globalPosition: globalPos,
                    //     items: [
                    //       DesktopContextMenuItem(
                    //         icon: Lucide.Clipboard,
                    //         label: l10n.pasteButtonLabel,
                    //         onTap: () async {
                    //           await _handlePasteFromClipboard();
                    //         },
                    //       ),
                    //       DesktopContextMenuItem(
                    //         icon: Lucide.Cut,
                    //         label: l10n.cutButtonLabel,
                    //         onTap: () async {
                    //           final s = _controller.selection;
                    //           if (s.isValid && !s.isCollapsed) {
                    //             final text = _controller.text.substring(s.start, s.end);
                    //             try { await Clipboard.setData(ClipboardData(text: text)); } catch (_) {}
                    //             final newText = _controller.text.replaceRange(s.start, s.end, '');
                    //             _controller.value = TextEditingValue(
                    //               text: newText,
                    //               selection: TextSelection.collapsed(offset: s.start),
                    //             );
                    //             setState(() {});
                    //           }
                    //         },
                    //       ),
                    //       DesktopContextMenuItem(
                    //         icon: Lucide.Copy,
                    //         label: l10n.copyButtonLabel,
                    //         onTap: () async {
                    //           final s2 = _controller.selection;
                    //           if (s2.isValid && !s2.isCollapsed) {
                    //             final text = _controller.text.substring(s2.start, s2.end);
                    //             try { await Clipboard.setData(ClipboardData(text: text)); } catch (_) {}
                    //           }
                    //         },
                    //       ),
                    //       // DesktopContextMenuItem(
                    //       //   // icon: Lucide.TextSelect,
                    //       //   label: l10n.selectAllButtonLabel,
                    //       //   onTap: () {
                    //       //     if (hasText) {
                    //       //       _controller.selection = TextSelection(baseOffset: 0, extentOffset: _controller.text.length);
                    //       //       setState(() {});
                    //       //     }
                    //       //   },
                    //       // ),
                    //     ],
                    //   );
                    // }

                    final enterToSend = context
                        .watch<SettingsProvider>()
                        .enterToSendOnMobile;
                    return GestureDetector(
                      behavior: HitTestBehavior
                          .deferToChild,
                      // onSecondaryTapDown: (details) {
                      //   // _showDesktopContextMenu(details.globalPosition);
                      // },
                      child: LongMessageEditor(
                        key: _longEditorKey,
                        controller: _controller,
                        focusNode: widget.focusNode,
                        onChanged: _onTextChanged,
                        contentInsertionConfiguration:
                            ContentInsertionConfiguration(
                              onContentInserted:
                                  _handleInsertedContent,
                              allowedMimeTypes:
                                  const [
                                    'image/png',
                                    'image/jpeg',
                                    'image/jpg',
                                    'image/gif',
                                    'image/webp',
                                  ],
                            ),
                        readOnly:
                            _composerLocked ||
                            _ownsVoiceSession,
                        minLines: expandedLayout
                            ? null
                            : 1,
                        maxLines: expandedLayout
                            ? null
                            : _collapsedMaxLines,
                        expands: expandedLayout,
                        // On mobile, optionally show "Send" on the return key and submit on tap.
                        // Still keep multiline so pasted text preserves line breaks.
                        textInputAction: enterToSend
                            ? TextInputAction.send
                            : TextInputAction.newline,
                        onSubmitted: enterToSend
                            ? (_) => unawaited(
                                _handleSend(),
                              )
                            : null,
                        // Custom context menu: use instance method to avoid flickering
                        // caused by recreating the callback on every build.
                        // See: https://github.com/flutter/flutter/issues/150551
                        contextMenuBuilder:
                            _buildMessageContextMenu,
                        onKeyEvent: _handleKeyEvent,
                        autofocus: false,
                        decoration: InputDecoration(
                          hintText: _hint(context),
                          hintFadeDuration:
                              Duration.zero,
                          hintStyle: TextStyle(
                            color: theme
                                .colorScheme
                                .onSurface
                                .withValues(
                                  alpha: 0.45,
                                ),
                          ),
                          border: InputBorder.none,
                          contentPadding: EdgeInsets.symmetric(
                            vertical: landscapeCompact ? 0 : 2,
                          ),
                        ),
                        style: TextStyle(
                          color: theme
                              .colorScheme
                              .onSurface,
                          fontSize: editorFontSize,
                        ),
                        cursorColor:
                            theme.colorScheme.primary,
                      ),
                    );
                  },
                ),
              ),
            ),
            if (holdLayer)
              Positioned.fill(
                child: _buildHoldLayer(),
              ),
            if (expandedLayout || _canExpand)
              PositionedDirectional(
                top: 2,
                end: 6,
                // Inside both editors' tap regions, so
                // a non-touch pointer (mouse,
                // trackpad, stylus) or any desktop
                // click here is not a "tap outside"
                // that drops focus and bounces the
                // keyboard.
                child: CodeEditorTapRegion(
                  child: TextFieldTapRegion(
                    child: IosIconButton(
                      icon: _isExpanded
                          ? Lucide.Minimize2
                          : Lucide.Maximize2,
                      size: 16,
                      color: theme
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.45),
                      tooltip: _isExpanded
                          ? AppLocalizations.of(
                              context,
                            )!.chatInputBarCollapse
                          : AppLocalizations.of(
                              context,
                            )!.chatInputBarExpand,
                      onTap: () =>
                          _setExpanded(!_isExpanded),
                    ),
                  ),
                ),
              ),
        ],
      );
    }

    // 0.2.12（复评 P2-1）：按住说话的浮层在根 Overlay 里、盖着整屏遮罩；浮层显示期间把输入栏
    // 自己隐掉（只改不透明度，不拆树、不影响布局和按住说话层的手势命中），否则遮罩下会透出
    // 被压暗的胶囊端头和发送圆钮轮廓。
    return Opacity(
      key: const ValueKey('aip-input-bar-visibility'),
      opacity: _holdPanel == null ? 1 : 0,
      child: PopScope(
      canPop: !_isExpanded,
      onPopInvokedWithResult: _handleExpandedPop,
      child: SafeArea(
        top: false,
        left: false,
        right: false,
        bottom: true,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.sm,
            landscapeCompact ? 2 : AppSpacing.xxs,
            AppSpacing.sm,
            landscapeCompact ? 2 : AppSpacing.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_docs.any((doc) => _missingDocumentPaths.contains(doc.path)))
                Padding(
                  padding: const EdgeInsets.all(4),
                  child: Text(
                    AppLocalizations.of(context)!.composerDraftMissingFile,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (widget.mediaController?.draftStore?.errors.containsKey(
                    widget.conversationId,
                  ) ??
                  false)
                _QueuedInputBanner(
                  label: AppLocalizations.of(context)!.composerDraftSaveFailed,
                  cancelLabel: AppLocalizations.of(context)!.composerDraftRetry,
                  onCancel: widget.mediaController?.onRetrySave,
                ),
              if (!widget.hasQueuedInput &&
                  !(widget.mediaController?.draftStore?.submitting.contains(
                        widget.mediaController?.draftOwnerId,
                      ) ??
                      false) &&
                  (widget.mediaController?.draftStore
                          ?.peek(widget.mediaController?.draftOwnerId ?? '')
                          ?.pending !=
                      null))
                Row(
                  children: [
                    Expanded(
                      child: _QueuedInputBanner(
                        label: AppLocalizations.of(
                          context,
                        )!.composerDraftRecovered,
                        cancelLabel: AppLocalizations.of(
                          context,
                        )!.composerDraftRestore,
                        onCancel: widget.mediaController?.onRecoverDraft,
                      ),
                    ),
                    IosIconButton(
                      icon: Lucide.Trash2,
                      tooltip: AppLocalizations.of(
                        context,
                      )!.composerDraftDiscard,
                      onTap: widget.mediaController?.onDiscardRecoveredDraft,
                    ),
                  ],
                ),
              if (widget.hasQueuedInput) ...[
                _QueuedInputBanner(
                  label:
                      widget.queuedStatusLabel ??
                      AppLocalizations.of(context)!.chatInputBarQueuedPending,
                  previewText: widget.queuedPreviewText,
                  subtitle: widget.queuedSubtitle,
                  paused: widget.queuedPaused,
                  cancelLabel: AppLocalizations.of(
                    context,
                  )!.chatInputBarQueuedCancel,
                  onCancel: widget.onCancelQueuedInput,
                ),
                const SizedBox(height: AppSpacing.xs),
              ],
              Flexible(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // Main input container with iOS-like frosted glass effect
                    _buildExpandingComposer(
                      expandedLayout,
                      ClipRRect(
                        key: _composerKey,
                        borderRadius: BorderRadius.circular(composerRadius),
                        child: BackdropFilter(
                          filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                          child: Container(
                            decoration: BoxDecoration(
                              // Translucent background over blurred content
                              color: inputFillColor,
                              borderRadius: BorderRadius.circular(composerRadius),
                              // Use previous gray border for better contrast on white
                              border: Border.all(
                                color: isDark
                                    ? theme.colorScheme.onSurface.withValues(
                                        alpha: 0.10,
                                      )
                                    : theme.colorScheme.outline.withValues(
                                        alpha: 0.20,
                                      ),
                                width: 1,
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (widget.mediaController != null) ...[
                                  ValueListenableBuilder<ShareImportProgress?>(
                                    valueListenable:
                                        widget.mediaController!.shareImport,
                                    builder: (context, progress, _) =>
                                        progress == null
                                        ? const SizedBox.shrink()
                                        : ComposerImportProgress(
                                            progress: progress,
                                            onCancel: () => widget
                                                .mediaController!
                                                .cancelShareImport
                                                ?.call(),
                                          ),
                                  ),
                                  if (isMobileLayout &&
                                      (hasText || hasDocs || hasImages))
                                    ValueListenableBuilder<VoidCallback?>(
                                      valueListenable: widget
                                          .mediaController!
                                          .sharedDraftAction,
                                      builder: (context, onMove, _) =>
                                          onMove == null
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              padding:
                                                  const EdgeInsets.fromLTRB(
                                                    12,
                                                    8,
                                                    8,
                                                    0,
                                                  ),
                                              child: Row(
                                                children: [
                                                  Text(
                                                    AppLocalizations.of(
                                                      context,
                                                    )!.incomingShareTitle,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      color: theme
                                                          .colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                                  ),
                                                  const Spacer(),
                                                  IosCardPress(
                                                    onTap: onMove,
                                                    haptics: false,
                                                    baseColor:
                                                        Colors.transparent,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          8,
                                                        ),
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                          vertical: 6,
                                                        ),
                                                    child: Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Text(
                                                          AppLocalizations.of(
                                                            context,
                                                          )!.incomingShareMoveTo,
                                                          style: TextStyle(
                                                            fontSize: 12,
                                                            color: theme
                                                                .colorScheme
                                                                .primary,
                                                            fontWeight:
                                                                AppFontWeights
                                                                    .medium,
                                                          ),
                                                        ),
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        Icon(
                                                          Lucide.ArrowRight,
                                                          size: 14,
                                                          color: theme
                                                              .colorScheme
                                                              .primary,
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                    ),
                                ],
                                if (_uiContext case final attachment?)
                                  Padding(
                                    padding:
                                        const EdgeInsetsDirectional.fromSTEB(
                                          AppSpacing.md,
                                          AppSpacing.xs,
                                          AppSpacing.md,
                                          AppSpacing.xs,
                                        ),
                                    child: UiComposerContextChip(
                                      attachment: attachment,
                                      onRemove: _composerLocked || _isSubmitting
                                          ? null
                                          : () {
                                              setState(() => _uiContext = null);
                                              widget
                                                  .mediaController
                                                  ?.onDraftChanged
                                                  ?.call();
                                            },
                                    ),
                                  ),
                                if (hasDocs || hasImages)
                                  _buildInlineAttachmentPreviews(
                                    context,
                                    isDark,
                                  ),
                                if (capsuleLayout)
                                  Flexible(
                                    fit: expandedLayout
                                        ? FlexFit.tight
                                        : FlexFit.loose,
                                    child: Listener(
                                      onPointerMove: _voiceMove,
                                      onPointerUp: _voiceRelease,
                                      onPointerCancel: _voiceRelease,
                                      child: AnimatedSwitcher(
                                        duration: const Duration(
                                          milliseconds: 260,
                                        ),
                                        switchInCurve: Curves.easeOutCubic,
                                        switchOutCurve: Curves.easeInCubic,
                                        transitionBuilder: (child, anim) =>
                                            FadeTransition(
                                              opacity: anim,
                                              child: child,
                                            ),
                                        // 0.2.10：输入框那层带 GlobalKey（_textAreaKey），新旧两个
                                        // 胶囊不能同时在树里，否则 GlobalKey 重复；只留新进来的那个。
                                        layoutBuilder: (current, previous) =>
                                            Stack(
                                              alignment: Alignment.center,
                                              children: [?current],
                                            ),
                                        child: _ownsVoiceSession
                                            ? Padding(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                      AppSpacing.xs,
                                                      0,
                                                      AppSpacing.xs,
                                                      AppSpacing.xs,
                                                    ),
                                                child: _buildVoiceRecordingRow(
                                                  context,
                                                  theme,
                                                ),
                                              )
                                            : _buildCapsuleRow(
                                                context,
                                                theme,
                                                dense: landscapeCompact,
                                                editor: buildEditorStack(
                                                  capsule: true,
                                                ),
                                              ),
                                      ),
                                    ),
                                  )
                                else
                                  Flexible(
                                    fit: expandedLayout
                                        ? FlexFit.tight
                                        : FlexFit.loose,
                                    child: buildEditorStack(capsule: false),
                                  ),
                                // Bottom buttons row (no divider)（宽屏 / 平板 / 桌面沿用原来的两行布局）
                                if (!capsuleLayout)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    AppSpacing.xs,
                                    0,
                                    AppSpacing.xs,
                                    AppSpacing.xs,
                                  ),
                                  // This listener survives the animated replacement of the mic.
                                  child: Listener(
                                    onPointerMove: _voiceMove,
                                    onPointerUp: _voiceRelease,
                                    onPointerCancel: _voiceRelease,
                                    child: AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 260,
                                      ),
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeInCubic,
                                      transitionBuilder: (child, anim) =>
                                          FadeTransition(
                                            opacity: anim,
                                            child: SlideTransition(
                                              position: Tween<Offset>(
                                                begin: const Offset(0, 0.35),
                                                end: Offset.zero,
                                              ).animate(anim),
                                              child: child,
                                            ),
                                          ),
                                      child: _ownsVoiceSession
                                          ? _buildVoiceRecordingRow(
                                              context,
                                              theme,
                                            )
                                          : Row(
                                              key: const ValueKey('actions'),
                                              mainAxisAlignment:
                                                  MainAxisAlignment
                                                      .spaceBetween,
                                              children: [
                                                // Responsive left action bar that overflows into a + menu on desktop
                                                Expanded(
                                                  child:
                                                      _buildResponsiveLeftActions(
                                                        context,
                                                      ),
                                                ),
                                                Row(
                                                  children: [
                                                    if (widget
                                                        .showMoreButton) ...[
                                                      _CompactIconButton(
                                                        tooltip:
                                                            AppLocalizations.of(
                                                              context,
                                                            )!.chatInputBarMoreTooltip,
                                                        icon: Lucide.Plus,
                                                        active: widget.moreOpen,
                                                        onTap: _composerLocked
                                                            ? null
                                                            : widget.onMore,
                                                        childBuilder: (c) => AnimatedSwitcher(
                                                          duration:
                                                              const Duration(
                                                                milliseconds:
                                                                    200,
                                                              ),
                                                          transitionBuilder:
                                                              (
                                                                child,
                                                                anim,
                                                              ) => RotationTransition(
                                                                turns:
                                                                    Tween<
                                                                          double
                                                                        >(
                                                                          begin:
                                                                              0.85,
                                                                          end:
                                                                              1,
                                                                        )
                                                                        .animate(
                                                                          anim,
                                                                        ),
                                                                child:
                                                                    FadeTransition(
                                                                      opacity:
                                                                          anim,
                                                                      child:
                                                                          child,
                                                                    ),
                                                              ),
                                                          child: Icon(
                                                            widget.moreOpen
                                                                ? Lucide.X
                                                                : Lucide.Plus,
                                                            key: ValueKey(
                                                              widget.moreOpen
                                                                  ? 'close'
                                                                  : 'add',
                                                            ),
                                                            size: 20,
                                                            color: c,
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 8),
                                                    ],
                                                    if (!isMobileLayout &&
                                                        (widget
                                                                .conversationId
                                                                ?.isNotEmpty ??
                                                            false))
                                                      _ContextUsageInputControl(
                                                        onTap: widget
                                                            .onOpenContextUsage,
                                                      ),
                                                    if (showVoiceInput) ...[
                                                      _voiceButton(context),
                                                      const SizedBox(width: 8),
                                                    ],
                                                    _CompactSendButton(
                                                      enabled:
                                                          hasInput &&
                                                          !_composerLocked &&
                                                          !_hasUnreadyAttachments,
                                                      loading:
                                                          widget.loading &&
                                                          (!hasInput ||
                                                              _composerLocked),
                                                      onSend: _handleSend,
                                                      onLongPress:
                                                          widget.onLongPressSend ==
                                                              null
                                                          ? null
                                                          : () async {
                                                              final go =
                                                                  await widget
                                                                      .onLongPressSend!();
                                                              if (go &&
                                                                  mounted) {
                                                                await _handleSend();
                                                              }
                                                            },
                                                      onStop: widget.loading
                                                          ? widget.onStop
                                                          : null,
                                                      color: theme
                                                          .colorScheme
                                                          .primary,
                                                      icon: Lucide.ArrowUp,
                                                      tooltip: widget
                                                          .sendButtonTooltip,
                                                    ),
                                                  ],
                                                ),
                                              ],
                                            ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (_imageModeActive)
                      PositionedDirectional(
                        top: -12,
                        start: AppSpacing.sm,
                        child: _ImageModePill(
                          label: AppLocalizations.of(
                            context,
                          )!.chatInputBarImageMode,
                          closeTooltip: AppLocalizations.of(
                            context,
                          )!.chatInputBarDisableImageModeTooltip,
                          onClose: _composerLocked
                              ? null
                              : () {
                                  final key = _imageModeModelKey;
                                  if (key == null) return;
                                  setState(() {
                                    _dismissedImageModeModelKey = key;
                                  });
                                },
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildPaddedEditor({
    required EdgeInsetsGeometry padding,
    required Widget child,
  }) {
    final editor = Padding(padding: padding, child: child);
    if (!PlatformUtils.isDesktopTarget) return editor;

    // Keep a click on the padding inside both editors' focus regions.
    return CodeEditorTapRegion(
      child: TextFieldTapRegion(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {
            ContextMenuController.removeAny();
            _longEditorKey.currentState?.requestFocus();
          },
          child: editor,
        ),
      ),
    );
  }

  /// Keeps the collapsed composer at its natural height; while expanded it
  /// grows from [_expandFromHeight] to all the height its host allows.
  ///
  /// The wrappers stay in the tree either way: the composer holds overlay
  /// portals (tooltips), and moving it under a [LayoutBuilder] on toggle would
  /// re-attach them mid-layout, which the framework rejects.
  Widget _buildExpandingComposer(bool expandedLayout, Widget composer) {
    return LayoutBuilder(
      builder: (context, constraints) {
        assert(
          constraints.hasBoundedHeight,
          'ChatInputBar needs a host that bounds its height.',
        );
        return AnimatedBuilder(
          animation: _expandProgress,
          builder: (context, child) => SizedBox(
            height: expandedLayout
                ? ui.lerpDouble(
                    _expandFromHeight,
                    constraints.maxHeight,
                    _expandProgress.value,
                  )
                : null,
            child: child,
          ),
          child: RepaintBoundary(child: composer),
        );
      },
    );
  }
}

class _QueuedInputBanner extends StatelessWidget {
  const _QueuedInputBanner({
    required this.label,
    required this.cancelLabel,
    this.previewText,
    this.subtitle,
    this.paused = false,
    this.onCancel,
  });

  final String label;
  final String cancelLabel;
  final String? previewText;
  final String? subtitle;
  final bool paused;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final preview = previewText?.trim();
    final hasPreview = preview != null && preview.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: isDark
            ? theme.colorScheme.onSurface.withValues(alpha: 0.08)
            : theme.colorScheme.surface.withValues(alpha: 0.84),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.outline.withValues(alpha: 0.16),
        ),
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              paused ? LucideIcons.pause : LucideIcons.clock,
              size: 16,
              color: paused
                  ? context.appColors.warning
                  : theme.colorScheme.primary,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      label,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: AppFontWeights.semibold,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          fontSize: 12.5,
                        ),
                      ),
                  ],
                ),
                if (hasPreview) ...[
                  const SizedBox(height: 2),
                  Text(
                    preview,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.72,
                      ),
                      height: 1.3,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          IosCardPress(
            onTap: onCancel,
            borderRadius: BorderRadius.circular(10),
            baseColor: Colors.transparent,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Text(
              cancelLabel,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: AppFontWeights.semibold,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImageModePill extends StatelessWidget {
  const _ImageModePill({
    required this.label,
    required this.closeTooltip,
    required this.onClose,
  });

  final String label;
  final String closeTooltip;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final bg = scheme.surface.withValues(alpha: isDark ? 0.34 : 0.58);
    final border = isDark
        ? scheme.onSurface.withValues(alpha: 0.14)
        : scheme.primary.withValues(alpha: 0.36);
    final fg = isDark ? scheme.onSurface : scheme.primary;
    final iconColor = isDark ? scheme.primaryContainer : scheme.primary;
    final radius = BorderRadius.circular(999);

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: bg,
              borderRadius: radius,
              border: Border.all(color: border),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 172),
              child: SizedBox(
                height: 24,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 9, end: 3),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Lucide.Brush, size: 14, color: iconColor),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: fg,
                            fontWeight: AppFontWeights.semibold,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                      Tooltip(
                        message: closeTooltip,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: onClose,
                          child: Padding(
                            padding: const EdgeInsets.all(5),
                            child: Icon(
                              Lucide.X,
                              size: 13,
                              color: (isDark ? scheme.onSurfaceVariant : fg)
                                  .withValues(
                                    alpha: onClose == null ? 0.38 : 0.78,
                                  ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Internal data model for responsive overflow actions on desktop
class _OverflowAction {
  final double width;
  final Widget Function() builder;
  final DesktopContextMenuItem menu;
  const _OverflowAction({
    required this.width,
    required this.builder,
    required this.menu,
  });
}

// New compact button for the integrated input bar
String? _reasoningCompactLabel(
  AppLocalizations l10n,
  ReasoningRequest request, {
  required bool customBudget,
}) {
  if (customBudget && request.budgetTokens != null) {
    return formatReasoningBudgetK(request.budgetTokens!);
  }
  if (request.level == ReasoningLevel.off ||
      request.level == ReasoningLevel.auto) {
    return null;
  }
  return reasoningLevelCompactLabel(l10n, request.level);
}

double _reasoningButtonWidth(String label) {
  return (32.0 + label.length * 7.0).clamp(48.0, 76.0);
}

class _CompactIconButton extends StatelessWidget {
  const _CompactIconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.onLongPress,
    this.tooltip,
    this.active = false,
    this.child,
    this.childBuilder,
    this.badge,
    this.modelIcon = false,
    this.dense = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final String? tooltip;
  final bool active;
  final Widget? child;
  final Widget Function(Color color)? childBuilder;
  final String? badge;
  final bool modelIcon;

  /// 0.2.12：手机横屏紧凑输入栏用（内边距 6 → 4，按钮 32 → 28）。
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final fgColor = active
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: isDark ? 0.70 : 0.54);
    final bool isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;

    // Keep overall button size constant. For model icon with child, enlarge child slightly
    // and reduce padding so (2*padding + childSize) stays unchanged.
    final bool isModelChild = modelIcon && child != null;
    final double iconSize = 20.0; // default glyph size
    final double childSize = isModelChild
        ? 28.0
        : iconSize; // enlarge circle a bit more
    final double padding = isModelChild
        ? 1.0
        : (dense ? 4.0 : 6.0); // keep total ~30px (2*1 + 28)

    final button = IosIconButton(
      size: isModelChild ? childSize : 20,
      padding: EdgeInsets.all(padding),
      onTap: onTap,
      // Disable long press on desktop platforms
      onLongPress: isDesktop ? null : onLongPress,
      color: fgColor,
      builder: childBuilder != null || child != null || badge != null
          ? (c) {
              final glyph = childBuilder != null
                  ? childBuilder!(c)
                  : child ?? Icon(icon, size: 20, color: c);
              final iconBox = SizedBox(
                width: childSize,
                height: childSize,
                child: glyph,
              );
              if (badge == null) return iconBox;
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  iconBox,
                  const SizedBox(width: 3),
                  Text(
                    badge!,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: AppFontWeights.semibold,
                      height: 1,
                      color: c,
                    ),
                  ),
                ],
              );
            }
          : null,
      icon: child == null && childBuilder == null && badge == null
          ? icon
          : null,
    );

    if (tooltip == null) {
      return button;
    }

    return Tooltip(
      message: tooltip!,
      waitDuration: const Duration(milliseconds: 350),
      child: Semantics(tooltip: tooltip!, child: button),
    );
  }
}

class _ContextUsageInputControl extends StatelessWidget {
  const _ContextUsageInputControl({this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final usage = context.watch<ContextUsageService?>();
    if (usage == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ContextUsageRing(
        snapshot: usage.current,
        onTap: () => onTap?.call(),
      ),
    );
  }
}

// New compact send button for the integrated input bar
class _CompactSendButton extends StatelessWidget {
  const _CompactSendButton({
    required this.enabled,
    required this.onSend,
    required this.color,
    required this.icon,
    this.loading = false,
    this.onStop,
    this.tooltip,
    this.onLongPress,
    this.dense = false,
  });

  final bool enabled;
  final bool loading;
  final VoidCallback onSend;

  /// AI Pilot：长按（只在能发送、没在生成时有效）。
  final VoidCallback? onLongPress;
  final VoidCallback? onStop;
  final Color color;
  final IconData icon;
  final String? tooltip;

  /// 0.2.12：手机横屏紧凑输入栏用（内边距 7 → 5，按钮 32 → 28）。
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = (enabled || loading)
        ? color
        : cs.onSurface.withValues(alpha: 0.12);
    final fg = (enabled || loading)
        ? cs.onPrimary
        : cs.onSurface.withValues(alpha: 0.38);

    final button = Material(
      color: bg,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: loading ? onStop : (enabled ? onSend : null),
        onLongPress: loading || !enabled ? null : onLongPress,
        child: Padding(
          padding: EdgeInsets.all(dense ? 5 : 7),
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            transitionBuilder: (child, anim) => ScaleTransition(
              scale: anim,
              child: FadeTransition(opacity: anim, child: child),
            ),
            child: loading
                ? SvgPicture.asset(
                    key: const ValueKey('stop'),
                    'assets/icons/stop.svg',
                    width: 18,
                    height: 18,
                    colorFilter: ColorFilter.mode(fg, BlendMode.srcIn),
                  )
                : Icon(icon, key: const ValueKey('send'), size: 18, color: fg),
          ),
        ),
      ),
    );
    if (tooltip == null) return button;
    return Tooltip(
      message: tooltip!,
      waitDuration: const Duration(milliseconds: 350),
      child: Semantics(tooltip: tooltip!, child: button),
    );
  }
}

// Scrolling waveform driven by real mic amplitude samples (newest on the right).
/// 按住说话时手指落在哪个区。
enum _HoldZone { none, cancel, toText }

/// 按住说话松手后的过渡阶段（参考微信）：先“正在发送…”，再“已发送”，然后淡出。
enum _HoldDone { none, sending, sent, edited }

/// 按住说话浮层的配色（0.2.12 评审后）：取消 / 编辑的强调色（胶囊选中时 88% 不透明 + 同色柔光晕）。
/// 气泡本身和聊天里“自己发的消息”气泡同一套渲染（[buildChatSentBubble]）：
/// 默认样式 = 主色淡底叠在页面底色上（浅色 ≈#ECEEF4 / 深色 ≈#2A2E3C），文字用 onSurface 系；
/// 实心 / 磨砂 / 自定义样式跟着用户的聊天气泡设置走。
class _HoldPalette {
  static const Color cancel = Color(0xFFF0565F);
  static const Color toText = Color(0xFF7383F5);
  static const Color card = Color(0xE016171E);

  /// 剩余 10 秒倒计时文字（状态行右侧红字）。
  static const Color countdown = Color(0xFFFF6B73);
}

/// 按住说话时盖在整个屏幕上的大面板（不接手势，手势还在输入栏那边）。
/// 0.2.12 评审后按「微信直译 · 同色气泡版」重做：
///   - 遮罩：上 56% → 下 68% 黑，聊天内容隐约可见；
///   - 上方中间：状态行（● 正在聆听 00:01 + 5 根小波形，12sp 白 66%，居中；最后 10 秒右侧出
///     红字“还可以说 N 秒”），距气泡 10dp；下面是和聊天里“自己发的消息”气泡同一套渲染的
///     **内容自适应**气泡（[buildChatSentBubble]，最宽 min(300, w×0.84)，圆角 20，内边距 20/14，
///     浅色默认 ≈#ECEEF4 底 / #202020 字，深色 ≈#2A2E3C 底 / #F9F9F9 字），两层轻阴影；
///     显示实时识别文字（200–220ms 缓动逐字追平，单帧最多 2 个字；还没出字时小气泡“说话中…”）；
///   - 气泡下面 10dp：纯文字「松手 发送」（16sp w600 白 72%，无底无框，带文字投影；滑到取消变
///     「松手 取消」、滑到编辑变「松手 编辑」，选中时文字提亮并带强调色）；
///     整组以“标签文字底边 = 屏高 53%”为锚点，气泡向上生长；
///   - 底部（参照微信截图）：和白色大圆同心的两枚弧形胶囊「取消」「编辑」——胶囊就是弧带本身，
///     内距大圆 12dp、厚 52、中缝 36，贴着大圆；大圆整面柔和渐变 + 外缘暗影，沟里没有细弧。
///     滑入哪一枚，那一枚整枚填成强调色（88%）+ 柔光晕（40% blur 12），另一枚压暗到白 10%；
///   - 最下方正中：露出屏幕底部的白色大圆；
///   - 取消松手：气泡在前 45% 时长内淡出（缩到 96%），文字碎成粒子（气泡文字色）向上飘散 18–70dp，
///     标签和底部 120ms 内淡完；
///   - 松手发送 / 编辑：气泡留在原地换成状态行（28dp 徽标 + 14.5sp w600 状态字），停一下再淡出。
class _HoldToTalkPanel extends StatefulWidget {
  const _HoldToTalkPanel({
    required this.zone,
    required this.transcript,
    required this.shatter,
    required this.levels,
    required this.levelsVersion,
    required this.done,
    required this.toText,
    required this.fading,
    required this.fadeMs,
    required this.seconds,
  });

  final _HoldZone zone;
  final String transcript;
  final bool shatter;
  final List<double> levels;
  final ValueListenable<int> levelsVersion;
  final _HoldDone done;
  final bool toText;
  final bool fading;
  final int fadeMs;
  final int seconds;

  @override
  State<_HoldToTalkPanel> createState() => _HoldToTalkPanelState();
}

class _HoldToTalkPanelState extends State<_HoldToTalkPanel>
    with SingleTickerProviderStateMixin {
  // 面板出现时：淡入 + 轻微上浮 + 从 96% 放大到 100%（200ms，easeOutCubic）
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  late final Animation<double> _enterCurve = CurvedAnimation(
    parent: _enter,
    curve: Curves.easeOutCubic,
  );

  // ---- 0.2.12 实时文字平滑显示（逐字缓动追平） ----
  // 上游的 partial 是一次回来好几个字、整段替换，直接换掉整段看起来“一下子蹦好几个字”。
  // 这里按字素（grapheme，emoji / 组合字符也算一个）逐字显示（评审 P1-3）：
  // - 新字用 [holdRevealCatchUp]（220ms）easeOutCubic 追平：前段出得快、尾巴慢慢收，
  //   不落后真实结果太多；单帧（16ms）最多新增 [holdRevealMaxPerTick]（2）个全角字；
  // - 一次来很多字时（> 26 个）按 2 字/帧延长一点，保证单帧永远不超过 2 个字；
  // - 目标文字被上游改写了（错词修正）：保留和屏幕上相同的开头，后面重新逐个出；
  // - 松手过渡（正在发送 / 已发送 / 已转成文字）和取消碎裂时直接显示完整文字——
  //   最终结果必须和识别结果逐字一致，碎裂的也是完整的那句。
  static const Duration holdRevealCatchUp = Duration(milliseconds: 220);
  static const Duration holdRevealTick = Duration(milliseconds: 16);
  static const int holdRevealMaxPerTick = 2;

  String _revealTarget = '';
  List<String> _targetGlyphs = const <String>[];
  int _shownCount = 0;
  int _revealFrom = 0;
  int _revealElapsedMs = 0;
  int _revealDurationMs = 220;
  Timer? _revealTimer;

  String get _shownText => _shownCount >= _targetGlyphs.length
      ? _revealTarget
      : _targetGlyphs.take(_shownCount).join();

  void _snapReveal(String text) {
    _revealTimer?.cancel();
    _revealTimer = null;
    _revealTarget = text;
    _targetGlyphs = text.characters.toList(growable: false);
    _shownCount = _targetGlyphs.length;
    _revealFrom = _shownCount;
    _revealElapsedMs = 0;
  }

  void _syncReveal() {
    final raw = widget.transcript.trim();
    if (widget.shatter || widget.done != _HoldDone.none) {
      _snapReveal(raw);
      return;
    }
    if (raw == _revealTarget) return;
    final next = raw.characters.toList(growable: false);
    final shown = _targetGlyphs.take(_shownCount).toList(growable: false);
    final extended = _isPrefixOf(_targetGlyphs, next);
    var keep = 0;
    if (!extended) {
      while (keep < shown.length &&
          keep < next.length &&
          shown[keep] == next[keep]) {
        keep++;
      }
    }
    _revealTarget = raw;
    _targetGlyphs = next;
    _shownCount = extended ? shown.length : keep;
    _revealFrom = _shownCount;
    _revealElapsedMs = 0;
    final remaining = next.length - _shownCount;
    if (remaining <= 0) {
      _revealTimer?.cancel();
      _revealTimer = null;
      return;
    }
    // 单帧最多 2 个字：字太多时把追平时长按 2 字/帧延长；否则固定 220ms。
    final minTicks = (remaining / holdRevealMaxPerTick).ceil();
    _revealDurationMs = math.max(
      holdRevealCatchUp.inMilliseconds,
      minTicks * holdRevealTick.inMilliseconds,
    );
    _revealTimer ??= Timer(holdRevealTick, _revealStep);
  }

  static bool _isPrefixOf(List<String> prefix, List<String> whole) {
    if (prefix.length > whole.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (prefix[i] != whole[i]) return false;
    }
    return true;
  }

  void _revealStep() {
    _revealTimer = null;
    if (!mounted) return;
    final total = _targetGlyphs.length;
    if (_shownCount >= total) return;
    _revealElapsedMs += holdRevealTick.inMilliseconds;
    final t = (_revealElapsedMs / _revealDurationMs).clamp(0.0, 1.0);
    final eased = Curves.easeOutCubic.transform(t);
    // 向下取整：最后一个字在缓动尾巴（t≈1，约 220ms）才落定，不会提前收尾
    final desired = _revealFrom + ((total - _revealFrom) * eased).floor();
    final advance = (desired - _shownCount).clamp(0, holdRevealMaxPerTick);
    final nextShown = math.min(total, _shownCount + advance);
    if (nextShown != _shownCount) {
      setState(() {
        _shownCount = nextShown;
      });
    }
    if (_shownCount < total) {
      _revealTimer = Timer(holdRevealTick, _revealStep);
    }
  }

  @override
  void initState() {
    super.initState();
    _enter.forward();
    _snapReveal(widget.transcript.trim());
  }

  @override
  void didUpdateWidget(_HoldToTalkPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncReveal();
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    _revealTimer = null;
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    // 0.2.12：识别气泡和聊天里“自己发的消息”气泡同一套渲染（buildChatSentBubble）：
    // 默认样式是主色淡底叠在页面底色上（浅色 ≈#ECEEF4 / 深色 ≈#2A2E3C），文字用 onSurface 系；
    // 实心 / 磨砂 / 自定义样式跟着用户的聊天气泡设置走。
    final sentBubble = chatSentBubbleColors(context);
    final bubbleFg = sentBubble.foreground;
    final zone = widget.zone;
    final shatter = widget.shatter;
    final levels = widget.levels;
    final levelsVersion = widget.levelsVersion;
    final done = widget.done;
    final toText = widget.toText;
    final fading = widget.fading;
    final fadeMs = widget.fadeMs;
    final seconds = widget.seconds;
    final recording = done == _HoldDone.none;
    final cancel = recording && zone == _HoldZone.cancel;
    final toTextZone = recording && zone == _HoldZone.toText;
    final glow = cancel ? _HoldPalette.cancel : _HoldPalette.toText;
    // 两枚胶囊按钮的位置固定（只跟屏幕大小、键盘高度有关，不跟手指走）：
    // 取消在底部弧带左侧，“编辑”在右侧，左右对称；命中区就是这两个框（见 holdZoneAt）。
    // 0.2.12：键盘还占着（收起动画中 / 输入法没收完）时，弧带和胶囊整体抬到键盘上方，
    // 和 _zoneFor 的命中区用同一个 insetBottom；键盘收掉（inset = 0）就落回屏幕底部。
    final keyboardInset = math.max(
      0.0,
      MediaQuery.viewInsetsOf(context).bottom,
    );
    // 0.2.12（复评 P2-4）：底部弧带 / 胶囊 / 白色大圆落在系统导航条上沿（不再被黑色导航条裁掉约 23dp，
    // 大圆完整露出 118dp）；键盘占着时按键盘高度抬，键盘收掉后按系统底栏高度抬。
    final systemBottomInset = math.max(
      0.0,
      MediaQuery.viewPaddingOf(context).bottom,
    );
    final bottomInset = math.max(keyboardInset, systemBottomInset);
    final cancelCenter = _ChatInputBarState.holdCancelCenter(
      size.width,
      size.height,
      insetBottom: bottomInset,
    );
    final toTextCenter = _ChatInputBarState.holdToTextCenter(
      size.width,
      size.height,
      insetBottom: bottomInset,
    );
    final domeW = _ChatInputBarState.holdDomeWidth(size.width);
    // 0.2.12：显示的是平滑逐字出字后的文字（松手过渡 / 碎裂时就是完整的目标文字）
    final text = _shownText;
    // 0.2.12 评审 P0-4：标签统一为「松手 发送 / 取消 / 编辑」，不再带“（不发送）”
    final label = switch (zone) {
      _HoldZone.cancel => '松手 取消',
      _HoldZone.toText => '松手 编辑',
      _HoldZone.none => '松手 发送',
    };
    final sending = done == _HoldDone.sending;
    final statusLabel = switch (done) {
      _HoldDone.sending => toText ? '正在转文字…' : '正在发送…',
      _HoldDone.sent => '已发送',
      _HoldDone.edited => '已转成文字',
      _HoldDone.none => '',
    };
    // 录音时长 + 快到上限时的倒计时（60 秒上限）
    final remaining = _ChatInputBarState.holdMaxSeconds - seconds;
    final elapsedLabel =
        '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
    final countdownLabel = remaining > 0 && remaining <= 10
        ? '还可以说 $remaining 秒'
        : '';
    // 0.2.14：气泡正文和聊天里“自己发的消息”气泡正文同一份字体（chatSentBubbleTextStyle：
    // 移动端 15.5sp、常规字重 w400、行高 1.4），不再写死 20sp w600（用户反馈“语音输入的字体
    // 那么粗”）；空态占位文字用同色 60% 透明度。和取消碎裂（直接 TextPainter 画字）用同一份
    // 样式，碎裂的字形才和原来的一致、颜色就是气泡文字色（浅底深字 / 深底浅字）。
    final textStyle = chatSentBubbleTextStyle(context).copyWith(
      color: text.isEmpty ? bubbleFg.withValues(alpha: .60) : bubbleFg,
    );
    final cardText = ConstrainedBox(
      constraints: BoxConstraints(maxHeight: size.height * .28),
      child: SingleChildScrollView(
        reverse: true,
        child: Text(
          text.isEmpty ? (recording ? '说话中…' : '') : text,
          key: const ValueKey('aip-hold-text'),
          style: textStyle,
        ),
      ),
    );
    // 状态行（录音中）：● 正在聆听 00:01 + 5 根小波形，12sp 白 66%，居中；放在气泡上方 10dp。
    // 计时去掉胶囊底、只留等宽数字；最后 10 秒在右侧出红字“还可以说 N 秒”（不再是描边胶囊）。
    final statusRow = Row(
      key: const ValueKey('aip-hold-recording'),
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _HoldLiveDot(
          key: const ValueKey('aip-hold-live'),
          color: Colors.white.withValues(alpha: .70),
        ),
        const SizedBox(width: 6),
        Text(
          '正在聆听',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: .5,
            height: 1.2,
            color: Colors.white.withValues(alpha: .66),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          elapsedLabel,
          key: const ValueKey('aip-hold-duration'),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            height: 1.2,
            fontFeatures: const [ui.FontFeature.tabularFigures()],
            color: Colors.white.withValues(alpha: .66),
          ),
        ),
        const SizedBox(width: 8),
        ValueListenableBuilder<int>(
          valueListenable: levelsVersion,
          builder: (context, _, _) => _HoldMiniWave(
            key: const ValueKey('aip-hold-wave'),
            levels: levels,
            color: Colors.white.withValues(alpha: .66),
          ),
        ),
        if (countdownLabel.isNotEmpty) ...[
          const SizedBox(width: 10),
          Text(
            countdownLabel,
            key: const ValueKey('aip-hold-countdown'),
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              height: 1.2,
              color: _HoldPalette.countdown,
            ),
          ),
        ],
      ],
    );
    // 松手过渡：圆底状态徽标（转圈 / 勾 / 转文字图标，28dp）+ 状态字（14.5sp w600）
    final doneContent = Column(
      key: const ValueKey('aip-hold-done'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (text.isNotEmpty) ...[cardText, const SizedBox(height: 12)],
        Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              key: const ValueKey('aip-hold-status-badge'),
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOut,
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: bubbleFg.withValues(alpha: .14),
              ),
              child: Center(
                child: sending
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: bubbleFg,
                        ),
                      )
                    : Icon(
                        done == _HoldDone.edited ? Lucide.Type : Lucide.Check,
                        size: 15,
                        color: bubbleFg,
                      ),
              ),
            ),
            const SizedBox(width: 9),
            Text(
              statusLabel,
              key: const ValueKey('aip-hold-status'),
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
                height: 1.2,
                color: bubbleFg.withValues(alpha: .92),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
      ],
    );
    // 内容自适应的同色气泡（评审 P0-1 / P0-2 / P0-3）：
    // 宽度随内容变（最宽 min(300, w×0.72)，360dp 屏两行文字约 240–260dp），圆角 20，内边距 20/14；底色 / 边框 / 圆角 / 文字色
    // 都由 buildChatSentBubble 按“自己发的消息”气泡渲染；阴影是两层轻阴影（不再是黑色厚底），
    // 选中取消 / 编辑时只加 ≤18% 的同色外发光。碎裂时内容隐藏（保留占位不跳高度）。
    final bubble = AnimatedContainer(
      key: const ValueKey('aip-hold-panel'),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          // 两层轻阴影（评审 P0-3）：原参数 16% + 18% 在 68% 暗遮罩上仍会显出约 18% 的暗带
          // （实测气泡底边下方 scrim 95→78），不满足验收 §7-4“阴影边缘对比 ≤ 12%”，
          // 所以减淡到 8% / 6%（复评 P2-3：10% / 8% 时紧贴下沿 1.5dp 实测约 17%，现在偏移 1dp、
          // 两层叠加也不超过 14%，实测下沿 ≤ 12%，只留一点浮起感）。
          BoxShadow(
            color: Colors.black.withValues(alpha: .08),
            blurRadius: 6,
            offset: const Offset(0, 1),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: .06),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
          if (cancel || toTextZone)
            BoxShadow(color: glow.withValues(alpha: .16), blurRadius: 24),
        ],
      ),
      child: buildChatSentBubble(
        context,
        borderRadius: BorderRadius.circular(20),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, anim) => FadeTransition(
            opacity: anim,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.08),
                end: Offset.zero,
              ).animate(anim),
              child: child,
            ),
          ),
          layoutBuilder: (currentChild, previousChildren) => Stack(
            alignment: Alignment.center,
            children: <Widget>[
              ...previousChildren,
              if (currentChild != null) currentChild,
            ],
          ),
          child: Opacity(
            opacity: shatter ? 0 : 1,
            child: recording ? cardText : doneContent,
          ),
        ),
      ),
    );
    // 取消碎裂（评审 P1-4）：气泡在前 45% 时长内淡出（缩到 96%），文字碎片叠在原来的文字
    // 位置上向上飘散（18–70dp，气泡文字色）；标签 / 底部 120ms 内淡完。
    final bubbleBlock = Stack(
      clipBehavior: Clip.none,
      children: [
        TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0, end: shatter ? 1 : 0),
          duration: shatter
              ? ChatInputBar.debugHoldShatter
              : Duration.zero,
          curve: const Interval(0, .45, curve: Curves.easeOut),
          builder: (context, t, child) => Transform.scale(
            scale: 1 - 0.04 * t,
            alignment: Alignment.topCenter,
            child: Opacity(opacity: 1 - t, child: child),
          ),
          child: bubble,
        ),
        if (shatter)
          Positioned.fill(
            child: IgnorePointer(
              child: Padding(
                // 和气泡里实时文字的位置对齐（内边距 20 / 14）
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                child: _HoldShatterText(
                  key: const ValueKey('aip-hold-shatter'),
                  text: text,
                  style: textStyle,
                  maxHeight: size.height * .28,
                ),
              ),
            ),
          ),
      ],
    );
    // 「松手 发送 / 取消 / 编辑」：纯文字无底无框，16sp w600 白 72%，带文字投影；
    // 选中取消 / 编辑时文字提亮到 92% 并带强调色（评审 P0-4）。
    final labelColor = (cancel || toTextZone)
        ? Color.lerp(Colors.white, glow, .35)!.withValues(alpha: .95)
        : Colors.white.withValues(alpha: .72);
    final labelWidget = TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: labelColor),
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      builder: (context, color, _) => Text(
        label,
        key: const ValueKey('aip-hold-label'),
        textAlign: TextAlign.center,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          color: color ?? labelColor,
          fontSize: 16,
          height: 1.2,
          fontWeight: FontWeight.w600,
          letterSpacing: .3,
          shadows: [
            Shadow(
              color: Colors.black.withValues(alpha: .30),
              blurRadius: 6,
            ),
          ],
        ),
      ),
    );
    // 标签槽固定高度：松手过渡时标签淡出但位置留着，气泡不会往下跳
    final labelSlot = SizedBox(
      height: 19.2,
      child: Center(
        child: AnimatedOpacity(
          opacity: recording && !shatter ? 1 : 0,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          child: labelWidget,
        ),
      ),
    );
    final topColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (recording) ...[
          AnimatedOpacity(
            opacity: shatter ? 0 : 1,
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOut,
            child: statusRow,
          ),
          const SizedBox(height: 10),
        ],
        // 气泡按内容自适应宽（评审 P0-2 / 验收 2）：360dp 宽时最多 360×0.72 ≈ 259dp（两行文字约
        // 240–260dp），宽屏封顶 300dp；空态“说话中…”是小气泡。
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: math.min(300.0, size.width * .72),
          ),
          child: bubbleBlock,
        ),
        const SizedBox(height: 10),
        labelSlot,
      ],
    );
    return AnimatedOpacity(
      opacity: fading ? 0 : 1,
      duration: Duration(milliseconds: fadeMs),
      curve: Curves.easeOut,
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          children: [
            // 遮罩（评审 P1-6）：上 56% → 下 68% 黑，聊天内容隐约可见
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: .56),
                      Colors.black.withValues(alpha: .68),
                    ],
                  ),
                ),
              ),
            ),
            // 状态行 + 同色气泡 + 下面那句“松手 发送”：整组以“标签文字底边 = 屏高 53%”为锚点，
            // 气泡向上生长（评审 P0-7）。入场：从 96% 放大 + 上浮 8dp，200ms easeOutCubic。
            Positioned(
              left: 0,
              right: 0,
              // 0.2.12（复评 P2-4）：标签文字底边 = “去掉底部系统导航条的内容高度”的 53%
              // （411dp 宽的 Pixel 上气泡中心从可见内容的 47.5% 回到约 46.2%）；键盘占着时
              // 内容高度 = 整屏高度，和原来一致、不跳。Positioned 的 bottom 从屏幕底边量。
              bottom:
                  size.height -
                  (size.height -
                          math.max(0.0, systemBottomInset - keyboardInset)) *
                      .53,
              child: Semantics(
                liveRegion: true,
                label: text.isNotEmpty
                    ? text
                    : recording
                    ? '$label，$elapsedLabel'
                    : statusLabel,
                child: AnimatedBuilder(
                  animation: _enter,
                  builder: (context, child) {
                    final t = _enterCurve.value;
                    return Opacity(
                      opacity: t,
                      child: Transform.translate(
                        offset: Offset(0, 8 * (1 - t)),
                        child: Transform.scale(
                          scale: .96 + .04 * t,
                          child: child,
                        ),
                      ),
                    );
                  },
                  child: topColumn,
                ),
              ),
            ),
            // 底部（参照微信截图，0.2.12 评审后）：和白色大圆同心的两枚弧形胶囊（就是弧带本身，
            // 中缝 36、内距大圆 12、厚 52）「取消」「编辑」+ 最下方正中露出屏幕底部的白色大圆。
            // 胶囊填色 / 光晕画在 _HoldBottomBand 里，这里只叠上文字。松手 / 碎裂时 120ms 收起。
            // 入场比气泡晚 40ms（200ms 里的后 80%），淡入 + 上浮 12dp。
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: recording && !shatter ? 1 : 0,
                  duration: const Duration(milliseconds: 120),
                  curve: Curves.easeOut,
                  child: AnimatedBuilder(
                    animation: _enter,
                    builder: (context, child) {
                      final t = const Interval(
                        .2,
                        1,
                        curve: Curves.easeOutCubic,
                      ).transform(_enter.value);
                      return Opacity(
                        opacity: t,
                        child: Transform.translate(
                          offset: Offset(0, 12 * (1 - t)),
                          child: child,
                        ),
                      );
                    },
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          left: (size.width - domeW) / 2,
                          width: domeW,
                          bottom: bottomInset,
                          height: _ChatInputBarState.holdBottomHeight,
                          child: _HoldBottomBand(
                            key: const ValueKey('aip-hold-dome'),
                            activeLeft: cancel,
                            activeRight: toTextZone,
                            highlightLeft: _HoldPalette.cancel,
                            highlightRight: _HoldPalette.toText,
                            levels: levels,
                            levelsVersion: levelsVersion,
                          ),
                        ),
                        Positioned(
                          left:
                              cancelCenter.dx -
                              _ChatInputBarState.holdTargetWidth / 2,
                          top:
                              cancelCenter.dy -
                              _ChatInputBarState.holdTargetHeight / 2,
                          width: _ChatInputBarState.holdTargetWidth,
                          height: _ChatInputBarState.holdTargetHeight,
                          child: _HoldTarget(
                            key: const ValueKey('aip-hold-cancel'),
                            label: '取消',
                            active: zone == _HoldZone.cancel,
                            dimmed: zone == _HoldZone.toText,
                            color: _HoldPalette.cancel,
                          ),
                        ),
                        Positioned(
                          left:
                              toTextCenter.dx -
                              _ChatInputBarState.holdTargetWidth / 2,
                          top:
                              toTextCenter.dy -
                              _ChatInputBarState.holdTargetHeight / 2,
                          width: _ChatInputBarState.holdTargetWidth,
                          height: _ChatInputBarState.holdTargetHeight,
                          child: _HoldTarget(
                            key: const ValueKey('aip-hold-totext'),
                            label: '编辑',
                            active: zone == _HoldZone.toText,
                            dimmed: zone == _HoldZone.cancel,
                            color: _HoldPalette.toText,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 微信式居中深色小提示（如“说话时间太短”）：淡入、停 [show]，再淡出 [fade]。
class _HoldToast extends StatefulWidget {
  const _HoldToast({
    required this.message,
    required this.show,
    required this.fade,
  });

  final String message;
  final Duration show;
  final Duration fade;

  @override
  State<_HoldToast> createState() => _HoldToastState();
}

class _HoldToastState extends State<_HoldToast>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.fade,
  );
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _controller.forward();
    _timer = Timer(widget.show, () {
      if (mounted) _controller.reverse();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 0.2.11：毛玻璃深色胶囊（圆角 14、细描边、柔和投影），淡入同时从 94% 放大到 100%
    final scale = Tween<double>(begin: .94, end: 1).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
    );
    return IgnorePointer(
      child: Semantics(
        liveRegion: true,
        label: widget.message,
        child: Center(
          child: FadeTransition(
            opacity: _controller,
            child: ScaleTransition(
              scale: scale,
              child: Container(
                key: const ValueKey('aip-hold-toast'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: _HoldPalette.card,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: .10),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: .42),
                      blurRadius: 24,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: Text(
                  widget.message,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    height: 1.2,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 录音中的「正在聆听」呼吸点：一个实心点 + 一圈向外扩散淡出的光晕（1.1 秒循环）。
class _HoldLiveDot extends StatefulWidget {
  const _HoldLiveDot({super.key, required this.color});

  final Color color;

  @override
  State<_HoldLiveDot> createState() => _HoldLiveDotState();
}

class _HoldLiveDotState extends State<_HoldLiveDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 16,
      height: 16,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final t = Curves.easeOut.transform(_controller.value);
          return Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 8 + 8 * t,
                height: 8 + 8 * t,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color.withValues(alpha: .38 * (1 - t)),
                ),
              ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 底部弧形区域（参照微信截图，0.2.12 评审后）：最下方正中是一个露出屏幕底部的白色大圆
/// （整面柔和的纵向渐变 + 外缘一圈暗影做“暗缝”），紧贴大圆外侧（内距 12dp）是两枚同心的弧形
/// 胶囊（「取消」在左、「编辑」在右，中缝 36），胶囊本身就是弧带——不再另画整弧带、沟里也没有
/// 细弧。选中哪一枚，就由 [_HoldPill] 把那一枚整枚填成强调色（88%）+ 同色柔光晕（40% blur 12），
/// 另一枚压暗到白 10%。
class _HoldBottomBand extends StatelessWidget {
  const _HoldBottomBand({
    super.key,
    required this.activeLeft,
    required this.activeRight,
    required this.highlightLeft,
    required this.highlightRight,
    required this.levels,
    required this.levelsVersion,
  });

  final bool activeLeft;
  final bool activeRight;
  final Color highlightLeft;
  final Color highlightRight;
  final List<double> levels;
  final ValueListenable<int> levelsVersion;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: levelsVersion,
      builder: (context, _, _) {
        final level = levels.isEmpty ? 0.0 : levels.last.clamp(0.0, 1.0);
        return Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            CustomPaint(
              painter: _HoldBottomBandPainter(level: level),
            ),
            // 两枚弧形胶囊（就是弧带本身）：未选中白 16%，选中整枚填强调色 + 柔光晕，
            // 对侧压暗到白 10%。
            _HoldPill(
              left: true,
              active: activeLeft,
              dimmed: activeRight,
              color: highlightLeft,
            ),
            _HoldPill(
              left: false,
              active: activeRight,
              dimmed: activeLeft,
              color: highlightRight,
            ),
            // 白色大圆顶部的中心锚点（测试 / 无障碍定位用）
            Positioned(
              left: 0,
              right: 0,
              bottom: _ChatInputBarState.holdDomeSag - 33,
              child: Center(
                child: SizedBox(
                  key: const ValueKey('aip-hold-mic'),
                  width: 66,
                  height: 66,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 白色大圆 + 两枚同心弧形胶囊的几何：都以屏幕底边下方同一个圆心为准。
class _HoldBottomBandGeometry {
  const _HoldBottomBandGeometry(this.size);

  final Size size;

  double get w => size.width;
  double get h => size.height;

  /// 圆心 Y：在容器底边下方（白色大圆露出 [holdDomeSag] 高）。
  double get cy => h - _ChatInputBarState.holdDomeSag + radius;
  double get radius => _ChatInputBarState.holdDomeRadius(w);

  /// 弧形胶囊中线半径 / 圆头半径 / 两端圆头圆心所在角（从中线向下量）。
  double get pillMid => _ChatInputBarState.holdPillMidRadius(w);
  double get pillCap => _ChatInputBarState.holdPillCapRadius;
  double get pillStart => _ChatInputBarState.holdPillStartAngle(w);
  double get pillEnd => _ChatInputBarState.holdPillEndAngle(w);

  /// 弧形胶囊的轮廓：一段同心圆环（内沿 = 中线 - 圆头半径，外沿 = 中线 + 圆头半径）
  /// + 两端各一个半圆头。左枚从中缝左侧一直伸到屏幕左边缘，右枚镜像。
  Path pillPath({required bool left}) {
    final center = Offset(w / 2, cy);
    final mid = pillMid;
    final rOuter = mid + pillCap;
    final rInner = mid - pillCap;
    // Flutter 画布 0° 朝右、90° 朝下：圆心在屏幕下方，白色大圆顶部是 270°。
    // 从中线向两侧量 φ：左枚角度减小（270° - φ），右枚角度增大（270° + φ）。
    final dir = left ? -1.0 : 1.0;
    final a0 = left ? 3 * math.pi / 2 - pillStart : 3 * math.pi / 2 + pillStart;
    final a1 = left ? 3 * math.pi / 2 - pillEnd : 3 * math.pi / 2 + pillEnd;
    final sweep = dir * (pillEnd - pillStart);
    // 圆头圆心：靠中缝的 c0 和外端的 c1。
    Offset at(double angle, double radius) =>
        Offset(center.dx + radius * math.cos(angle), center.dy + radius * math.sin(angle));
    final c0 = at(a0, mid);
    final c1 = at(a1, mid);
    final cap = Rect.fromCircle(center: c0, radius: pillCap);
    final capEnd = Rect.fromCircle(center: c1, radius: pillCap);
    return Path()
      ..arcTo(Rect.fromCircle(center: center, radius: rOuter), a0, sweep, true)
      ..arcTo(capEnd, a1, dir * math.pi, false)
      ..arcTo(Rect.fromCircle(center: center, radius: rInner), a1, -sweep, false)
      ..arcTo(cap, a0 + math.pi, dir * math.pi, false)
      ..close();
  }
}

class _HoldBottomBandPainter extends CustomPainter {
  _HoldBottomBandPainter({required this.level});

  final double level;

  @override
  void paint(Canvas canvas, Size size) {
    final g = _HoldBottomBandGeometry(size);
    final center = Offset(g.w / 2, g.cy);
    final radius = g.radius + 3 * level;
    // 外缘暗影（评审 P0-5）：black 26% blur 10，向上偏 2dp——在白色大圆外缘形成一圈柔和暗缝；
    // 大圆和紧贴它的两枚胶囊（内距 12dp）之间就是这道暗缝，不再另画沟槽 / 细弧。
    canvas.drawCircle(
      center.translate(0, -2),
      radius,
      Paint()
        ..color = Colors.black.withValues(alpha: .26)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    // 白色大圆：整面柔和的径向渐变（顶部浅灰 → 中段淡灰白 → 纯白），铺满整个圆，
    // 不再是顶部一小块径向渐变（那样顶部正中会有一块“灰斑”）。
    final domeRect = Rect.fromCircle(center: center, radius: radius);
    final domePaint = Paint()
      ..shader = const RadialGradient(
        center: Alignment(0, -1),
        radius: 1.0,
        colors: [
          Color(0xFFD9DCE3),
          Color(0xFFEEF0F4),
          Color(0xFFFFFFFF),
        ],
        stops: [0, .35, 1],
      ).createShader(domeRect);
    canvas.drawCircle(center, radius, domePaint);
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = Colors.white.withValues(alpha: .55),
    );
  }

  @override
  bool shouldRepaint(_HoldBottomBandPainter oldDelegate) =>
      oldDelegate.level != level;
}

/// 一枚弧形胶囊（弧带的左半 / 右半）：未选中白 16% 半透明、无描边（对侧选中时压暗到白 10%）；
/// 选中时整枚渐变到强调色（取消 #F0565F / 编辑 #7383F5，88% 不透明），外圈加同色柔光晕
/// （40% blur 12），140ms easeOut 过渡。选中态是「整枚胶囊变色」，不再额外画半边弧带。
class _HoldPill extends StatelessWidget {
  const _HoldPill({
    required this.left,
    required this.active,
    required this.dimmed,
    required this.color,
  });

  final bool left;
  final bool active;
  final bool dimmed;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: dimmed ? 1 : 0),
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      builder: (context, dim, _) => TweenAnimationBuilder<double>(
        tween: Tween<double>(end: active ? 1 : 0),
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
        builder: (context, t, _) => CustomPaint(
          key: ValueKey(left ? 'aip-hold-pill-cancel' : 'aip-hold-pill-edit'),
          painter: _HoldPillPainter(
            left: left,
            t: t,
            dim: dim,
            color: color,
          ),
        ),
      ),
    );
  }
}

class _HoldPillPainter extends CustomPainter {
  _HoldPillPainter({
    required this.left,
    required this.t,
    required this.dim,
    required this.color,
  });

  final bool left;
  final double t;
  final double dim;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final g = _HoldBottomBandGeometry(size);
    final path = g.pillPath(left: left);
    if (t > 0.001) {
      // 选中：先画一层同色柔光晕（只在胶囊外侧，被胶囊本身盖住中间）
      canvas.drawPath(
        path,
        Paint()
          ..color = color.withValues(alpha: .40 * t)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
      );
    }
    final idle = Color.lerp(
      Colors.white.withValues(alpha: .16),
      Colors.white.withValues(alpha: .10),
      dim,
    )!;
    final fill = Color.lerp(idle, color.withValues(alpha: .88), t)!;
    canvas.drawPath(path, Paint()..color = fill);
  }

  @override
  bool shouldRepaint(_HoldPillPainter oldDelegate) =>
      oldDelegate.left != left ||
      oldDelegate.t != t ||
      oldDelegate.dim != dim ||
      oldDelegate.color != color;
}

/// 弧形胶囊上的文字（「取消」「编辑」）：横向 19dp，未选中白 78% w500（对侧选中时压暗），
/// 选中 w700 纯白并放大到 1.03（140ms 过渡）；无障碍标签用「松手取消」「松手编辑」。
/// 胶囊本身由 [_HoldPill] 画在弧带层里，这里只放文字。
class _HoldTarget extends StatelessWidget {
  const _HoldTarget({
    super.key,
    required this.label,
    required this.active,
    required this.dimmed,
    required this.color,
  });

  final String label;
  final bool active;
  final bool dimmed;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final idle = Colors.white.withValues(alpha: dimmed ? .62 : .78);
    return Semantics(
      label: '松手$label',
      child: ExcludeSemantics(
        child: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(end: active ? 1 : 0),
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            builder: (context, t, _) => Transform.scale(
              scale: 1 + .03 * t,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  color: Color.lerp(idle, Colors.white, t),
                  fontSize: 19,
                  height: 1.1,
                  letterSpacing: .5,
                  fontWeight: FontWeight.lerp(
                    FontWeight.w500,
                    FontWeight.w700,
                    t,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 状态行里的 5 根小波形（评审 P1-2）：2.5dp 宽圆头竖条，高 6–12dp 随音量，最新的一根在最右。
/// 0.2.12（复评 P2-2）：静止高度 4 → 6、间距 2.5 → 2，静音时读作短竖条，不再像一排省略号“.....”。
class _HoldMiniWave extends StatelessWidget {
  const _HoldMiniWave({super.key, required this.levels, required this.color});

  final List<double> levels;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(20.5, 12),
      painter: _HoldMiniWavePainter(levels: levels, color: color),
    );
  }
}

class _HoldMiniWavePainter extends CustomPainter {
  _HoldMiniWavePainter({required this.levels, required this.color});

  final List<double> levels;
  final Color color;

  static const int _bars = 5;
  static const double _barWidth = 2.5;
  static const double _gap = 2;
  static const double _minHeight = 6;
  static const double _maxHeight = 12;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final centerY = size.height / 2;
    for (var i = 0; i < _bars; i++) {
      final sampleIndex = levels.length - _bars + i;
      final level = sampleIndex >= 0 && sampleIndex < levels.length
          ? levels[sampleIndex].clamp(0.0, 1.0)
          : 0.0;
      final h = _minHeight + (_maxHeight - _minHeight) * level;
      final x = i * (_barWidth + _gap);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, centerY - h / 2, _barWidth, h),
          const Radius.circular(_barWidth / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_HoldMiniWavePainter oldDelegate) => true;
}


/// 取消松手时气泡里的文字“碎掉”：每个字符（按字素簇）从原位置向上飘散 18–70dp、旋转 ±50°、
/// 缩到 45%、淡出，外加每字 1 颗小颗粒；错峰 0–30%，总时长 [_ChatInputBarState.holdShatter]（约 380ms）。
/// 字形颜色就是气泡文字色（浅底深字 / 深底浅字，和气泡正文一致）。
/// 用 CustomPainter 一次画完，不建大量 Widget，也不改变布局（不会跳字 / 重叠）。
class _HoldShatterText extends StatefulWidget {
  const _HoldShatterText({
    super.key,
    required this.text,
    required this.style,
    required this.maxHeight,
  });

  final String text;
  final TextStyle style;
  final double maxHeight;

  @override
  State<_HoldShatterText> createState() => _HoldShatterTextState();
}

class _HoldShatterTextState extends State<_HoldShatterText>
    with SingleTickerProviderStateMixin {
  static const int _maxGlyphs = 120;
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: ChatInputBar.debugHoldShatter,
  )..forward();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final maxHeight = constraints.maxHeight.isFinite
            ? math.min(widget.maxHeight, constraints.maxHeight)
            : widget.maxHeight;
        final text = widget.text;
        final layout = TextPainter(
          text: TextSpan(text: text, style: widget.style),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: maxWidth);
        final visibleHeight = math.min(layout.height, maxHeight);
        final paintOffset = Offset(0, visibleHeight - layout.height);
        // 每个字素簇的位置（只保留落在可见区域里的；从后往前取最近的，长文也先碎最新说的）
        final glyphs = <_ShatterGlyph>[];
        final spans = <(int, int, String)>[];
        var codeUnit = 0;
        for (final g in text.characters) {
          spans.add((codeUnit, codeUnit + g.length, g));
          codeUnit += g.length;
        }
        for (var i = spans.length - 1; i >= 0 && glyphs.length < _maxGlyphs; i--) {
          final (start, end, g) = spans[i];
          final boxes = layout.getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: end),
          );
          if (boxes.isEmpty) continue;
          final box = boxes.first.toRect().shift(paintOffset);
          if (box.bottom < 0 || box.top > visibleHeight) continue;
          final painter = TextPainter(
            text: TextSpan(text: g, style: widget.style),
            textDirection: TextDirection.ltr,
          )..layout();
          glyphs.add(
            _ShatterGlyph(rect: box, painter: painter, seed: glyphs.length),
          );
        }
        final size = Size(maxWidth, visibleHeight);
        return SizedBox(
          width: size.width,
          height: size.height,
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) => CustomPaint(
              size: size,
              painter: _ShatterPainter(
                glyphs: glyphs,
                progress: _controller.value,
                color: widget.style.color ?? Colors.white,
                bounds: size,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ShatterGlyph {
  _ShatterGlyph({
    required this.rect,
    required this.painter,
    required this.seed,
  });

  final Rect rect;
  final TextPainter painter;
  final int seed;
}

class _ShatterPainter extends CustomPainter {
  _ShatterPainter({
    required this.glyphs,
    required this.progress,
    required this.color,
    required this.bounds,
  });

  final List<_ShatterGlyph> glyphs;
  final double progress;
  final Color color;
  final Size bounds;

  static const double _stagger = .30;

  /// 确定性伪随机（每个字固定：重绘时不抖、不闪）。
  static double _rand(int seed, int salt) {
    final v = math.sin(seed * 12.9898 + salt * 78.233) * 43758.5453;
    return v - v.floorToDouble();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(bounds.width / 2, bounds.height / 2);
    final dotPaint = Paint()..style = PaintingStyle.fill;
    for (final g in glyphs) {
      final delay = _stagger * _rand(g.seed, 1);
      final t = ((progress - delay) / (1 - _stagger)).clamp(0.0, 1.0);
      final glyphOffset = Offset(
        -g.painter.width / 2,
        -g.painter.height / 2,
      );
      if (t <= 0) {
        // 还没轮到它碎：先按原样画着
        g.painter.paint(canvas, g.rect.center + glyphOffset);
        continue;
      }
      final move = Curves.easeOutCubic.transform(t);
      final alpha = math.pow(1 - t, 1.4).toDouble();
      if (alpha <= .01) continue;
      final v = g.rect.center - center;
      final dir = v.distance < 1 ? -math.pi / 2 : math.atan2(v.dy, v.dx);
      // 向上偏的扇形散开（评审 P1-4）：位移 18–70dp，横向最多 ±40dp（不压出屏幕），
      // 旋转 ±50°，缩到 45%。
      final dist = 18 + 52 * _rand(g.seed, 3);
      final ang =
          -math.pi / 2 +
          (dir + math.pi / 2) * .25 +
          (_rand(g.seed, 4) - .5) * 1.4;
      final dx = (math.cos(ang) * dist).clamp(-40.0, 40.0);
      final dy = math.sin(ang) * dist;
      final rot = (_rand(g.seed, 8) - .5) * (100 * math.pi / 180) * move;
      final scale = 1 - .55 * move;
      canvas.save();
      canvas.translate(g.rect.center.dx + dx * move, g.rect.center.dy + dy * move);
      canvas.rotate(rot);
      canvas.scale(scale);
      canvas.saveLayer(
        g.rect.inflate(120),
        Paint()..color = Colors.white.withValues(alpha: alpha),
      );
      g.painter.paint(canvas, glyphOffset);
      canvas.restore();
      canvas.restore();
      // 小颗粒：每个字 1 颗，跟着往上飘、更快淡出
      dotPaint.color = color.withValues(alpha: alpha * .75);
      final px =
          g.rect.center.dx +
          dx * 1.1 * move +
          (_rand(g.seed, 20) - .5) * 12 * move;
      final py = g.rect.center.dy + dy * 1.05 * move - 6 * move;
      final r = (1.4 + 1.4 * _rand(g.seed, 21)) * (1 - .45 * move);
      canvas.drawCircle(Offset(px, py), r, dotPaint);
    }
  }

  @override
  bool shouldRepaint(_ShatterPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.glyphs != glyphs;
}

class _VoiceWaveform extends StatelessWidget {
  const _VoiceWaveform({super.key, required this.levels, required this.color});

  final List<double> levels;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _VoiceWaveformPainter(levels: levels, color: color),
    );
  }
}

class _VoiceTranscribingIndicator extends StatefulWidget {
  const _VoiceTranscribingIndicator({
    super.key,
    required this.label,
    required this.color,
  });

  final String label;
  final Color color;

  @override
  State<_VoiceTranscribingIndicator> createState() =>
      _VoiceTranscribingIndicatorState();
}

class _VoiceTranscribingIndicatorState
    extends State<_VoiceTranscribingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          RotationTransition(
            turns: _controller,
            child: Icon(Lucide.Loader, size: 15, color: widget.color),
          ),
          const SizedBox(width: 7),
          Text(
            widget.label,
            style: TextStyle(fontSize: 12, color: widget.color),
          ),
        ],
      ),
    );
  }
}

class _VoiceWaveformPainter extends CustomPainter {
  _VoiceWaveformPainter({required this.levels, required this.color});

  /// Normalized mic levels in [0, 1]; the last entry is the newest sample.
  final List<double> levels;
  final Color color;

  static const double _barWidth = 3;
  static const double _barGap = 3.5;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.fill;
    const step = _barWidth + _barGap;
    final count = ((size.width + _barGap) / step).floor();
    if (count <= 0) return;
    final centerY = size.height / 2;
    final maxH = size.height * 0.92;
    // Center the bar row so both ends get the same inset — the capsule
    // caps are then symmetric regardless of the exact width.
    final leftInset = (size.width - (count * step - _barGap)) / 2;
    // Samples are right-aligned onto the bar slots: the newest sample sits
    // at the right edge and older samples scroll left, like a real recorder.
    final visible = math.min(count, levels.length);
    final first = levels.length - visible;
    // 0.2.11：两端渐隐（24px）+ 越新越亮（最新 1.0，最旧 0.55），像一条在流动的声波。
    final fadeWidth = math.min(28.0, size.width * 0.18);
    for (var i = 0; i < visible; i++) {
      final level = levels[first + i].clamp(0.0, 1.0);
      final slot = count - visible + i;
      final x = leftInset + slot * step;
      final centerX = x + _barWidth / 2;
      // True capsule silhouette: a rectangle with fully-rounded ends, i.e.
      // the corner radius equals half the max bar height. Bars inside the
      // cap are shortened along the semicircle but still follow the volume.
      final radius = maxH / 2;
      final dCenter =
          math.min(x, size.width - (x + _barWidth)) +
          _barWidth / 2; // bar center distance to the nearest edge
      double envelope = 1.0;
      if (dCenter < radius) {
        envelope =
            math.sqrt(
              math.max(
                0.0,
                radius * radius - (radius - dCenter) * (radius - dCenter),
              ),
            ) /
            radius;
      }
      final edge = math.min(
        1.0,
        math.min(centerX, size.width - centerX) / fadeWidth,
      );
      final age = visible <= 1 ? 1.0 : (i + 1) / visible;
      paint.color = color.withValues(
        alpha: (0.45 + 0.55 * age) * (0.25 + 0.75 * edge),
      );
      final h = math.max(3.0, maxH * level * envelope);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, centerY - h / 2, _barWidth, h),
          const Radius.circular(_barWidth / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_VoiceWaveformPainter oldDelegate) => true;
}

class _DraftImageTapTarget extends StatefulWidget {
  const _DraftImageTapTarget({
    super.key,
    required this.label,
    required this.child,
    this.onTap,
  });
  final String label;
  final Widget child;
  final VoidCallback? onTap;
  @override
  State<_DraftImageTapTarget> createState() => _DraftImageTapTargetState();
}

class _DraftImageTapTargetState extends State<_DraftImageTapTarget> {
  bool _hover = false, _pressed = false;
  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: widget.label,
    enabled: widget.onTap != null,
    child: MouseRegion(
      cursor: widget.onTap == null
          ? MouseCursor.defer
          : SystemMouseCursors.zoomIn,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTap: widget.onTap,
        onTapDown: widget.onTap == null
            ? null
            : (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed ? .97 : 1,
          duration: const Duration(milliseconds: 120),
          child: Container(
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: _hover && widget.onTap != null
                  ? Border.all(
                      color: Theme.of(
                        context,
                      ).colorScheme.primary.withValues(alpha: .28),
                      width: 2,
                    )
                  : null,
            ),
            child: widget.child,
          ),
        ),
      ),
    ),
  );
}
