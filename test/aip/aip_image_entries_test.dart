// 图片上限在各个入口都生效（0.1.9）：粘贴 / 键盘插图 / 分享（都走 enqueueImages）、
// addImages、“文件”入口；以及发送前的再次核对。用真实的输入栏。
import 'dart:io';

import 'package:Kelivo/aip/aip_image_limit.dart';
import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/models/composer_draft.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/home/services/file_upload_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/utils/image_compressor.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _Files extends FilePicker {
  _Files(this.files);
  final List<String> files;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async => FilePickerResult([
    for (final path in files)
      PlatformFile(
        name: path.split('/').last,
        path: path,
        size: File(path).lengthSync(),
      ),
  ]);
}

const _noCompress = ImageCompressConfig(
  enabled: false,
  quality: 80,
  maxLongEdge: 2048,
  includeTransparent: false,
);

void main() {
  late Directory dir;
  late List<String> paths;
  late PathProviderPlatform previousPaths;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aip-image-entries-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    paths = [];
    for (var i = 0; i < 14; i++) {
      final bitmap = image.Image(width: 80, height: 60);
      image.fill(bitmap, color: image.ColorRgb8(10 + i * 15, 100, 180));
      final path = '${dir.path}/in$i.png';
      await File(path).writeAsBytes(image.encodePng(bitmap));
      paths.add(path);
    }
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPaths;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<
    ({
      ChatInputBarController media,
      List<ChatInputData> sent,
      List<String> notices,
      SettingsProvider settings,
      Future<void> Function() drain,
    })
  >
  open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final assistant = AssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    final media = ChatInputBarController();
    final text = TextEditingController(text: '看图');
    final focus = FocusNode();
    final sent = <ChatInputData>[];
    final notices = <String>[];
    media.onImageLimitNotice = notices.add;
    addTearDown(settings.dispose);
    addTearDown(assistant.dispose);
    addTearDown(text.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: assistant),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatInputBar(
                controller: text,
                focusNode: focus,
                mediaController: media,
                onSend: (input) async {
                  sent.add(input);
                  return ChatInputSubmissionResult.sent;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> drain() async {
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (i >= 8 && !media.hasUnreadyImages) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
    }

    return (
      media: media,
      sent: sent,
      notices: notices,
      settings: settings,
      drain: drain,
    );
  }

  testWidgets('粘贴 / 分享进来的图片（enqueueImages）和 addImages 都受 9 张上限管', (
    tester,
  ) async {
    final bar = await open(tester);
    // 一次粘贴 / 分享 12 张：只收前 9 张，提示一次；没收下的临时文件删掉
    bar.media.enqueueImages(
      paths.sublist(0, 12),
      _noCompress,
      deleteSourcesAfterProcessing: true,
    );
    await bar.drain();
    expect(bar.media.draftImageCount, 9);
    expect(bar.notices, [AipImageLimit.trimmedMessage(9)]);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    for (final dropped in paths.sublist(9, 12)) {
      expect(File(dropped).existsSync(), isFalse, reason: dropped);
    }

    // 满了以后再粘贴一张、再用 addImages 加一张：都不收，各提示一次
    bar.notices.clear();
    bar.media.enqueueImages([paths[12]], _noCompress);
    bar.media.addImages([paths[13]]);
    await bar.drain();
    expect(bar.media.draftImageCount, 9);
    expect(bar.notices, [AipImageLimit.fullMessage, AipImageLimit.fullMessage]);
  });

  testWidgets('已有 7 张时粘贴 5 张：收 2 张', (tester) async {
    final bar = await open(tester);
    bar.media.addImages(paths.sublist(0, 7));
    await bar.drain();
    bar.media.enqueueImages(paths.sublist(7, 12), _noCompress);
    await bar.drain();
    expect(bar.media.draftImageCount, 9);
    expect(bar.notices, [AipImageLimit.trimmedMessage(2)]);
  });

  testWidgets('“文件”入口：已有 8 张时选 3 张图和 1 个文档 → 图只收 1 张，文档照收', (tester) async {
    final bar = await open(tester);
    bar.media.addImages(paths.sublist(0, 8));
    await bar.drain();
    final doc = File('${dir.path}/notes.txt')..writeAsStringSync('备注');
    FilePicker.platform = _Files([...paths.sublist(8, 11), doc.path]);
    final context = tester.element(find.byType(ChatInputBar));
    final service = FileUploadService(
      getContext: () => context,
      mediaController: bar.media,
      isImageCropperEnabled: () => false,
      getImageCompressConfig: () => _noCompress,
      onNotice: bar.notices.add,
    );
    await tester.runAsync(service.onPickFiles);
    await bar.drain();
    expect(bar.media.draftImageCount, 9);
    expect(bar.notices, [AipImageLimit.trimmedMessage(1)]);
    final draft = bar.media.snapshotDraft('');
    expect(draft.documents.map((d) => d.fileName), ['notes.txt']);
  });

  testWidgets('发送前再核对：草稿里超过 9 张（旧版本留下的）时不发，提示先删', (tester) async {
    final bar = await open(tester);
    // 绕过入口，直接恢复一份带 11 张图的草稿
    bar.media.restoreDraft(
      ComposerDraftInput(
        text: '看图',
        images: [
          for (final path in paths.sublist(0, 11))
            DraftImage(path: path, sourcePath: path),
        ],
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(bar.media.draftImageCount, 11);
    await tester.tap(find.byIcon(Lucide.ArrowUp));
    await tester.pump(const Duration(milliseconds: 300));
    expect(bar.sent, isEmpty);
    expect(bar.notices, [AipImageLimit.overMessage(11)]);
    expect(bar.media.draftImageCount, 11, reason: '不替用户决定丢哪几张');
  });
}
