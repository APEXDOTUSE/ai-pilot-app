// 0.2.12 用户反馈：横屏的时候消息展示区域有点小，把输入框和标题栏优化下（只有横屏的时候）。
//   标题栏：手机横屏时 56 → 44 高，标题和「模型名 · 强度 ▾」并成一行（竖屏仍是两行），头像 28 → 24；
//   输入栏：手机横屏时外间距 4/8 → 2/2，胶囊里的按钮 32 → 28、上下留白 2 → 0；
//   竖屏、平板（宽 ≥ 900dp 走平板布局）、桌面都不变。
import 'dart:io';

import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/backup_reminder_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/tag_provider.dart';
import 'package:Kelivo/core/providers/update_provider.dart';
import 'package:Kelivo/core/providers/user_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/home/pages/home_mobile_layout.dart';
import 'package:Kelivo/features/home/widgets/assistant_avatar.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/interactive_drawer.dart';
import 'package:Kelivo/shared/widgets/ios_tactile.dart';
import 'package:Kelivo/shared/widgets/visible_route_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// 以手机（android）平台跑一段用例，跑完还原（foundation 变量要在用例体内复位）。
Future<void> asPhone(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ---------------------------------------------------------------------------
  // 标题栏（HomeMobileScaffold 的 AppBar）
  // ---------------------------------------------------------------------------
  group('横屏紧凑标题栏', () {
    late Directory tempDir;
    late ChatService service;
    late AssistantProvider assistants;
    late SettingsProvider settings;
    late InteractiveDrawerController drawer;
    late String conversationId;
    var modelTaps = 0;

    // 真文件 I/O（建临时目录、开数据库）要在测试的假时钟之外做：放 setUp / tearDown 里。
    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('kelivo_aip_landscape_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    });

    tearDown(() async {
      await service.close();
      await Hive.close();
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    Future<void> open(
      WidgetTester tester, {
      required Size logical,
      bool avatarUx = false,
    }) async {
      tester.view.physicalSize = Size(logical.width * 3, logical.height * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      service = ChatService();
      await tester.runAsync(() async {
        await service.init();
        settings = SettingsProvider(createBusinessTestPreferences());
        await settings.loaded;
        await settings.setUseNewAssistantAvatarUx(avatarUx);
        assistants = AssistantProvider(
          preferences: createBusinessTestPreferences(),
        );
        await assistants.loaded;
        final assistantId = await assistants.addAssistant(name: '助手');
        await assistants.setCurrentAssistant(assistantId);
        final conversation = await service.createConversation(
          assistantId: assistantId,
          title: '横屏测试对话',
        );
        conversationId = conversation.id;
      });
      addTearDown(settings.dispose);
      addTearDown(assistants.dispose);
      drawer = InteractiveDrawerController();
      addTearDown(drawer.dispose);
      final closeTick = ValueNotifier(0);
      addTearDown(closeTick.dispose);
      modelTaps = 0;

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(
              create: (_) =>
                  UserProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider<ChatService>.value(value: service),
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
            ChangeNotifierProvider(
              create: (_) => BackupReminderProvider(
                preferences: createBusinessTestPreferences(),
              ),
            ),
            ChangeNotifierProvider(
              create: (_) =>
                  TagProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(create: (_) => UpdateProvider()),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: VisibleRouteTheme(
              child: HomeMobileScaffold(
                scaffoldKey: GlobalKey<ScaffoldState>(),
                drawerController: drawer,
                assistantPickerCloseTick: closeTick,
                loadingConversationIds: const {},
                conversationId: conversationId,
                providerName: 'Claude',
                modelDisplay: 'Claude Opus 5.5',
                modelStrengthLabel: 'Claude Opus 5.5 · 高',
                onToggleDrawer: drawer.toggle,
                onDismissKeyboard: () {},
                onSelectConversation: (_) {},
                onNewConversation: () {},
                onOpenMiniMap: () {},
                onCreateNewConversation: () async {},
                onToggleTemporaryConversation: () async {},
                onSelectModel: () => modelTaps++,
                canToggleTemporaryConversation: false,
                temporaryConversationEnabled: false,
                globalSearchMode: false,
                globalSearchQuery: '',
                onGlobalSearchQueryChanged: (_) {},
                onEnterGlobalSearch: () {},
                onExitGlobalSearch: () {},
                onOpenGlobalSearchResult: (_, _, _) async {},
                body: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    final appBar = find.byKey(const ValueKey('aip-mobile-app-bar'));
    // 抽屉里也有会话标题和助手头像（抽屉是提前建好的、在屏幕外），所以都限定在标题栏里找。
    Finder inBar(Finder f) => find.descendant(of: appBar, matching: f);
    final title = inBar(find.text('横屏测试对话'));
    final model = inBar(find.byKey(const ValueKey('aip-title-model')));

    testWidgets('竖屏不变：56 高、标题和模型两行、模型标签 11sp，点一下仍能选模型', (tester) async {
      await asPhone(() async {
        await open(tester, logical: const Size(360, 780));
        expect(appBar, findsOneWidget);
        expect(tester.getSize(appBar).height, 56);
        expect(find.byKey(const ValueKey('aip-title-merged')), findsNothing);

        expect(title, findsOneWidget);
        expect(model, findsOneWidget);
        expect(inBar(find.text('Claude Opus 5.5 · 高 ▾')), findsOneWidget);
        // 模型标签在标题下面（第二行）
        expect(
          tester.getTopLeft(model).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(title).dy),
        );
        expect(
          tester.widget<AipTitleModelLabel>(find.byType(AipTitleModelLabel)).fontSize,
          11,
        );
        await tester.tap(model);
        expect(modelTaps, 1);
      });
    });

    testWidgets('横屏：44 高，标题和模型并成同一行（模型在标题右侧），标签 12sp', (tester) async {
      await asPhone(() async {
        await open(tester, logical: const Size(780, 360));
        expect(tester.getSize(appBar).height, 44);
        expect(find.byKey(const ValueKey('aip-title-merged')), findsOneWidget);

        expect(title, findsOneWidget);
        expect(model, findsOneWidget);
        expect(inBar(find.text('Claude Opus 5.5 · 高 ▾')), findsOneWidget);
        // 同一行：模型标签在标题右边，两者纵向中心都落在 44 高的标题栏里
        expect(
          tester.getTopLeft(model).dx,
          greaterThanOrEqualTo(tester.getTopRight(title).dx),
        );
        final barRect = tester.getRect(appBar);
        final modelCenter = tester.getCenter(model);
        final titleCenter = tester.getCenter(title);
        expect(modelCenter.dy, inInclusiveRange(barRect.top, barRect.bottom));
        expect(titleCenter.dy, inInclusiveRange(barRect.top, barRect.bottom));
        expect((modelCenter.dy - titleCenter.dy).abs(), lessThan(2));
        expect(
          tester.widget<AipTitleModelLabel>(find.byType(AipTitleModelLabel)).fontSize,
          12,
        );
        // 0.2.14：横屏同样没有方形高亮，命中区至少 32 高、44 宽
        expect(
          find.descendant(of: model, matching: find.byType(InkWell)),
          findsNothing,
        );
        final hitSize = tester.getSize(model);
        expect(hitSize.height, greaterThanOrEqualTo(32));
        expect(hitSize.width, greaterThanOrEqualTo(44));
        await tester.tap(model);
        expect(modelTaps, 1);
      });
    });

    testWidgets('0.2.14 模型标签整行可点：命中区至少 32 高，点文字下边的空白也能打开模型面板', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester, logical: const Size(360, 780));
        final textRect = tester.getRect(inBar(find.text('Claude Opus 5.5 · 高 ▾')));
        final hitSize = tester.getSize(model);
        expect(
          hitSize.height,
          greaterThanOrEqualTo(32),
          reason: '模型标签的命中区要够手指按（原来只有 11sp 文字那么高，约 14dp）',
        );
        // 点在文字下方 4dp（原来在文字外面、点不开；现在仍在标签的命中区里）
        await tester.tapAt(
          Offset(textRect.center.dx, textRect.bottom + 4),
        );
        expect(modelTaps, 1, reason: '点第二行文字的边上也能打开模型面板');
        // 点在文字右边（同一行空白处）
        final hitRect = tester.getRect(model);
        if (hitRect.right > textRect.right + 16) {
          await tester.tapAt(
            Offset(textRect.right + 10, textRect.center.dy),
          );
          expect(modelTaps, 2, reason: '点第二行右侧空白也能打开模型面板');
        }
      });
    });

    testWidgets('0.2.14 标题和模型选择更紧凑；点模型不再有方形变色高亮，改成圆角胶囊反馈，命中区不退化', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester, logical: const Size(360, 780));
        final titleRect = tester.getRect(inBar(find.text('横屏测试对话')));
        final modelText = inBar(find.text('Claude Opus 5.5 · 高 ▾'));
        final textRect = tester.getRect(modelText);
        // 标题和模型选择两行之间的视觉间距（字底到字顶）收紧
        expect(
          textRect.top - titleRect.bottom,
          lessThanOrEqualTo(6),
          reason: '标题和模型选择的距离太远（原来约 12dp）',
        );
        // 命中区不退化：至少 32 高、44 宽
        final hitRect = tester.getRect(model);
        expect(hitRect.height, greaterThanOrEqualTo(32));
        expect(hitRect.width, greaterThanOrEqualTo(44));

        // 不再用 InkWell（那个方形变色高亮）
        expect(
          find.descendant(of: model, matching: find.byType(InkWell)),
          findsNothing,
          reason: '点击模型标签时不应该出现方形水波纹 / 变色块',
        );
        expect(
          find.descendant(of: model, matching: find.byType(InkResponse)),
          findsNothing,
        );

        // 按下时是圆角胶囊（药丸形）的淡色反馈，不是方形色块
        final gesture = await tester.startGesture(textRect.center);
        await tester.pump(const Duration(milliseconds: 80));
        final pill = find.descendant(
          of: model,
          matching: find.byType(AnimatedContainer),
        );
        expect(pill, findsOneWidget);
        final deco =
            tester.widget<AnimatedContainer>(pill).decoration as BoxDecoration?;
        expect(deco, isNotNull);
        expect(deco!.color, isNotNull);
        expect(deco.color!.a, greaterThan(0));
        final br = deco.borderRadius as BorderRadius?;
        expect(br, isNotNull);
        expect(br!.topLeft.x, greaterThanOrEqualTo(16), reason: '圆角，不是方形');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(modelTaps, 1, reason: '松手仍然打开模型面板');
      });
    });

    testWidgets('横屏带助手头像时：头像缩到 24，标题仍和模型同一行', (tester) async {
      await asPhone(() async {
        await open(tester, logical: const Size(780, 360), avatarUx: true);
        expect(tester.getSize(appBar).height, 44);
        expect(find.byKey(const ValueKey('aip-title-merged')), findsOneWidget);
        final avatar = inBar(find.byType(AssistantAvatar));
        expect(avatar, findsOneWidget);
        expect(tester.getSize(avatar).width, 24);
        expect(
          tester.getTopLeft(model).dx,
          greaterThanOrEqualTo(tester.getTopRight(title).dx),
        );
        expect(
          (tester.getCenter(model).dy - tester.getCenter(title).dy).abs(),
          lessThan(2),
        );
        // 标题在头像右边
        expect(
          tester.getTopLeft(title).dx,
          greaterThanOrEqualTo(tester.getTopRight(avatar).dx),
        );
      });
    });

    testWidgets('竖屏带助手头像时：头像仍是 28，两行', (tester) async {
      await asPhone(() async {
        await open(tester, logical: const Size(360, 780), avatarUx: true);
        expect(tester.getSize(appBar).height, 56);
        expect(find.byKey(const ValueKey('aip-title-merged')), findsNothing);
        final avatar = inBar(find.byType(AssistantAvatar));
        expect(avatar, findsOneWidget);
        expect(tester.getSize(avatar).width, 28);
      });
    });
  });

  // ---------------------------------------------------------------------------
  // 输入栏（手机胶囊布局）
  // ---------------------------------------------------------------------------
  group('横屏紧凑输入栏', () {
    Future<void> openBar(
      WidgetTester tester, {
      required Size logical,
    }) async {
      tester.view.physicalSize = Size(logical.width * 3, logical.height * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      late SettingsProvider settings;
      await tester.runAsync(() async {
        settings = SettingsProvider(createBusinessTestPreferences());
        await settings.loaded;
      });
      final assistants = AssistantProvider(
        preferences: createBusinessTestPreferences(),
      );
      final text = TextEditingController();
      final focus = FocusNode();
      addTearDown(settings.dispose);
      addTearDown(assistants.dispose);
      addTearDown(text.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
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
                  mediaController: ChatInputBarController(),
                  sendButtonTooltip: '发送',
                  onSend: (input) async => ChatInputSubmissionResult.sent,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // 「+」按钮的可点区域是 IosIconButton（size 20 + 2×padding）；发送按钮是 Material 圆（图标 18 + 2×padding）。
    final addButton = find.descendant(
      of: find.byKey(const ValueKey('aip-capsule-add')),
      matching: find.byType(IosIconButton),
    );
    final sendButton = find.ancestor(
      of: find.byKey(const ValueKey('send')),
      matching: find.byType(InkWell),
    );
    final actions = find.byKey(const ValueKey('actions'));
    final bar = find.byType(ChatInputBar);

    testWidgets('竖屏不变：按钮 32、胶囊上下居中、外间距 上 4 下 8', (tester) async {
      await asPhone(() async {
        await openBar(tester, logical: const Size(360, 780));
        expect(addButton, findsOneWidget);
        expect(tester.getSize(addButton), const Size(32, 32));
        expect(tester.getSize(sendButton), const Size(32, 32));
        final barRect = tester.getRect(bar);
        final actionsRect = tester.getRect(actions);
        // 胶囊外框有 1dp 描边：上 4+1=5，下 8+1=9
        expect(actionsRect.top - barRect.top, 5);
        expect(barRect.bottom - actionsRect.bottom, 9);
        // 按钮在胶囊行里上下居中
        expect(
          (tester.getCenter(addButton).dy - actionsRect.center.dy).abs(),
          lessThan(0.01),
        );
        expect(
          (tester.getCenter(sendButton).dy - actionsRect.center.dy).abs(),
          lessThan(0.01),
        );
      });
    });

    testWidgets('横屏：按钮 28、外间距 上 2 下 2，整栏比竖屏矮一截', (tester) async {
      await asPhone(() async {
        await openBar(tester, logical: const Size(360, 780));
        final portraitHeight = tester.getSize(bar).height;
        final portraitActions = tester.getSize(actions).height;
        expect(tester.getSize(addButton), const Size(32, 32));
        expect(tester.getSize(sendButton), const Size(32, 32));

        // 同一棵树转到横屏（和手机旋转一样，MediaQuery 尺寸变了就会重排）
        tester.view.physicalSize = const Size(780 * 3, 360 * 3);
        await tester.pumpAndSettle();

        expect(addButton, findsOneWidget);
        expect(tester.getSize(addButton), const Size(28, 28));
        expect(tester.getSize(sendButton), const Size(28, 28));
        final barRect = tester.getRect(bar);
        final actionsRect = tester.getRect(actions);
        // 胶囊外框 1dp 描边：上 2+1=3，下 2+1=3
        expect(actionsRect.top - barRect.top, 3);
        expect(barRect.bottom - actionsRect.bottom, 3);
        // 胶囊行比竖屏矮 4（按钮 32 → 28；编辑器上下留白也收了）
        expect(tester.getSize(actions).height, lessThanOrEqualTo(portraitActions - 4));
        // 整栏至少矮 10dp（外间距 12 + 按钮/胶囊行 4 = 16，编辑器留白再省一点）
        expect(portraitHeight - tester.getSize(bar).height, greaterThanOrEqualTo(10));
      });
    });

    testWidgets('宽屏（平板 / 桌面，≥ 900dp）两行布局不变：横竖屏高度一样，没有胶囊按钮', (tester) async {
      await asPhone(() async {
        await openBar(tester, logical: const Size(1200, 800));
        expect(addButton, findsNothing);
        final portraitHeight = tester.getSize(bar).height;

        tester.view.physicalSize = const Size(1200 * 3, 600 * 3);
        await tester.pumpAndSettle();
        expect(addButton, findsNothing);
        expect(tester.getSize(bar).height, portraitHeight);
      });
    });
  });
}
