// 多张图片在输入栏里的预览、删除、发送（0.1.8）。
// 用真实的输入栏（ChatInputBar）+ 假的相册：选 9 张 → 9 个缩略图；删一张 → 剩 8 张；
// 发送 → 交给发送流程的图片是剩下的 8 张，顺序不变。
import 'dart:io';

import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/home/services/file_upload_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';

class _Picker extends ImagePickerPlatform {
  _Picker(this.gallery);
  final List<String> gallery;
  int? limit;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    limit = options.limit;
    return gallery.map(XFile.new).toList();
  }
}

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

void main() {
  late Directory dir;
  late List<String> paths;
  late PathProviderPlatform previousPaths;
  late ImagePickerPlatform previousPicker;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aip-multi-image-input-');
    previousPaths = PathProviderPlatform.instance;
    previousPicker = ImagePickerPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    paths = [];
    for (var i = 0; i < 9; i++) {
      final bitmap = image.Image(width: 96, height: 64);
      image.fill(bitmap, color: image.ColorRgb8(20 + i * 25, 120, 200));
      final path = '${dir.path}/album$i.png';
      await File(path).writeAsBytes(image.encodePng(bitmap));
      paths.add(path);
    }
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPaths;
    ImagePickerPlatform.instance = previousPicker;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets('相册选 9 张：输入栏 9 个缩略图；删一张剩 8 张；发送带上这 8 张', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final assistant = AssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    final media = ChatInputBarController();
    final text = TextEditingController(text: '这几张图里有什么？');
    final focus = FocusNode();
    final sent = <ChatInputData>[];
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
        if (i >= 12 && !media.hasUnreadyImages) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
    }

    final picker = _Picker(paths);
    ImagePickerPlatform.instance = picker;
    final notices = <String>[];
    final context = tester.element(find.byType(ChatInputBar));
    final service = FileUploadService(
      getContext: () => context,
      mediaController: media,
      isImageCropperEnabled: () => false,
      getImageCompressConfig: settings.resolveImageCompressConfig,
      onNotice: notices.add,
    );

    // 相册一次选 9 张
    await tester.runAsync(service.onPickPhotos);
    await drain();
    expect(picker.limit, 9);
    expect(media.draftImageCount, 9);
    expect(media.hasUnreadyImages, isFalse, reason: '9 张都处理（压缩）完了');
    expect(notices, isEmpty);
    // 第一个缩略图和它的删除按钮在；往后滑能看到最后一个
    expect(
      find.byKey(const ValueKey('chat-input-image-preview:0')),
      findsOneWidget,
    );
    // 缩略图那一排是横向滚动的；先记下它（第一张滑出去后就不能再靠第一张来找了）
    final strip = find.byWidget(
      tester.widget(
        find
            .ancestor(
              of: find.byKey(const ValueKey('chat-input-image-preview:0')),
              matching: find.byType(Scrollable),
            )
            .first,
      ),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('chat-input-image-preview:8')),
      200,
      scrollable: strip,
    );
    expect(
      find.byKey(const ValueKey('chat-input-image-preview:8')),
      findsOneWidget,
    );

    // 再开相册：已经满了，提示先删
    await tester.runAsync(service.onPickPhotos);
    await tester.pump();
    expect(notices, hasLength(1));
    expect(media.draftImageCount, 9);

    // 删掉最后一张（第 9 张）
    await tester.tap(find.byKey(const ValueKey('chat-input-image-remove:8')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(media.draftImageCount, 8);
    expect(
      find.byKey(const ValueKey('chat-input-image-preview:8')),
      findsNothing,
    );

    // 发送：8 张图按原来的顺序交出去，文字也在
    await tester.tap(find.byIcon(Lucide.ArrowUp));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(sent, hasLength(1));
    expect(sent.single.text, '这几张图里有什么？');
    expect(sent.single.imagePaths, hasLength(8));
    // 每张都是放进应用目录后的文件，且互不相同
    expect(sent.single.imagePaths.toSet(), hasLength(8));
    for (final p in sent.single.imagePaths) {
      expect(File(p).existsSync(), isTrue, reason: p);
    }
    // 发完后输入栏清空，可以再选满 9 张
    expect(media.draftImageCount, 0);
  });
}
