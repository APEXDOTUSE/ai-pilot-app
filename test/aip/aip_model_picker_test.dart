// 模型选择面板（0.1.8 的新面板）：打开真实的面板（假数据），检查
// “常用”一排点一下即选中、先分 Claude / GPT 再选型号、搜索、设为常用，并把画面存成图片。
// 图片只在设了环境变量 AIP_SHOT_DIR 时保存。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:Kelivo/aip/aip_pinned_models.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/model/widgets/model_select_sheet.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/ios_tactile.dart';
import 'package:Kelivo/theme/palettes.dart';
import 'package:Kelivo/theme/theme_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _gptKey = 'sk-openai-0123456789abcdef';

const _claudeModels = [
  'claude-opus-5-5',
  'claude-sonnet-5-5',
  'claude-haiku-5-5',
  'claude-fable-5-1',
  'claude-fable-5',
  'claude-opus-5',
  'claude-sonnet-5',
  'claude-opus-4-8',
  'claude-sonnet-4-6',
  'claude-haiku-4-5-20251001',
];
const _gptModels = ['gpt-6.1-sol', 'gpt-5.6', 'gpt-5.3-codex'];

Future<void> _loadFonts() async {
  final cjk = File(r'C:\Windows\Fonts\msyh.ttc');
  if (cjk.existsSync()) {
    final bytes = cjk.readAsBytesSync();
    for (final family in ['Roboto', 'sans-serif', '.SF Pro Text']) {
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.view(bytes.buffer)))).load();
    }
  }
  final cache = Directory(
    r'C:\dev\toolchain\pub-cache\hosted\pub.dev',
  );
  if (cache.existsSync()) {
    for (final d in cache.listSync().whereType<Directory>()) {
      if (!d.path.contains('lucide_icons_flutter-')) continue;
      final ttf = File('${d.path}/assets/lucide.ttf');
      if (ttf.existsSync()) {
        await (FontLoader('packages/lucide_icons_flutter/Lucide')..addFont(
              Future.value(ByteData.view(ttf.readAsBytesSync().buffer)),
            ))
            .load();
      }
    }
  }
  final material = File(
    r'C:\dev\toolchain\flutter\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf',
  );
  if (material.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.view(material.readAsBytesSync().buffer)),
        ))
        .load();
  }
}

void main() {
  final shotDir = Platform.environment['AIP_SHOT_DIR'];

  /// 搭一个只有“选择模型”按钮的页面；点按钮打开面板，面板的返回值记在 [picked] 里。
  Future<
    ({
      SettingsProvider settings,
      List<ModelSelection?> picked,
      Future<void> Function() open,
      Future<void> Function(String name) save,
    })
  >
  setUpPicker(
    WidgetTester tester, {
    bool withGpt = true,
    String? limitProviderKey,
    bool allowInherit = false,
    Brightness brightness = Brightness.light,
    String currentProvider = 'Claude',
    String currentModel = 'claude-opus-5-5',
  }) async {
    if (shotDir != null) await tester.runAsync(_loadFonts);
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    AipPinnedModels.platformPinned = null;

    final gw = FakeGateway();
    gw.keyModels[_claudeKey] = _claudeModels;
    gw.keyModels[_gptKey] = _gptModels;
    late SettingsProvider settings;
    await tester.runAsync(() async {
      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_claudeKey, if (withGpt) _gptKey]);
      AipSession.instance = session;
      settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      await settings.loaded;
      await settings.setAipModels('Claude', _claudeModels);
      if (withGpt) await settings.setAipModels('GPT', _gptModels);
      await settings.setCurrentModel(currentProvider, currentModel);
    });
    addTearDown(settings.dispose);

    final picked = <ModelSelection?>[];
    final shot = GlobalKey();
    final palette = ThemePalettes.defaultPalette;
    await tester.pumpWidget(
      RepaintBoundary(
        key: shot,
        child: MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider<AssistantProvider>(
              create: (_) => AssistantProvider(
                preferences: createBusinessTestPreferences(),
              ),
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('zh', 'CN'),
            theme: brightness == Brightness.dark
                ? buildDarkThemeForScheme(palette.dark)
                : buildLightThemeForScheme(palette.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: TextButton(
                    key: const ValueKey('open'),
                    onPressed: () async {
                      picked.add(
                        await showModelSelector(
                          context,
                          limitProviderKey: limitProviderKey,
                          initialProviderKey: currentProvider,
                          initialModelId: currentModel,
                          allowInherit: allowInherit,
                        ),
                      );
                    },
                    child: const Text('选择模型'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Future<void> open() async {
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> save(String name) async {
      if (shotDir == null) return;
      final boundary =
          shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$shotDir/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
      });
    }

    return (settings: settings, picked: picked, open: open, save: save);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 不选任何模型，直接关掉面板（面板开着时不能再开第二个）。
  Future<void> close(WidgetTester tester) async {
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(tester);
  }

  Finder quick(String key) => find.byKey(ValueKey('aip-quick-$key'));
  Finder row(String key) => find.byKey(ValueKey('aip-model-$key'));
  Finder category(String id) => find.byKey(ValueKey('aip-category-$id'));
  Finder family(String provider, String name) =>
      find.byKey(ValueKey('aip-family-$provider-$name'));

  Future<void> toggleFamily(WidgetTester tester, String name) async {
    final header = family('claude', name);
    await tester.ensureVisible(header);
    await settle(tester);
    await tester.tap(header);
    await settle(tester);
  }

  testWidgets('顶上一排“常用”：主力模型都在，点一下就选中并关闭面板', (tester) async {
    final p = await setUpPicker(tester);
    await tester.runAsync(() async {
      await p.settings.noteAipModelUsed('GPT', 'gpt-5.6');
    });
    await p.open();
    await p.save('0.1.8-model-picker');

    expect(find.text('常用'), findsOneWidget);
    // 四个主力 + 最近用过的一个，按顺序排在一排里，用短名字
    final order = [
      ('Claude::claude-opus-5-5', 'Opus 5.5'),
      ('Claude::claude-sonnet-5-5', 'Sonnet 5.5'),
      ('GPT::gpt-6.1-sol', 'GPT 6.1 sol'),
      ('Claude::claude-fable-5-1', 'Fable 5.1'),
      ('GPT::gpt-5.6', 'GPT 5.6'),
    ];
    for (final (key, name) in order) {
      expect(quick(key), findsOneWidget, reason: key);
      expect(
        find.descendant(of: quick(key), matching: find.text(name)),
        findsOneWidget,
      );
    }
    // “常用”在分类上面，分类在型号列表上面
    final quickTop = tester
        .getTopLeft(find.byKey(const ValueKey('aip-quick-row')))
        .dy;
    final tabsTop = tester
        .getTopLeft(find.byKey(const ValueKey('aip-category-tabs')))
        .dy;
    final listTop = tester.getTopLeft(row('Claude::claude-opus-5-5')).dy;
    expect(quickTop, lessThan(tabsTop));
    expect(tabsTop, lessThan(listTop));
    // 界面上不出现模型 ID
    expect(find.textContaining('claude-opus-5-5'), findsNothing);

    // 点“常用”里的 GPT 6.1 sol：一下就选中
    await tester.ensureVisible(quick('GPT::gpt-6.1-sol'));
    await settle(tester);
    await tester.tap(quick('GPT::gpt-6.1-sol'));
    await settle(tester);
    expect(p.picked, hasLength(1));
    expect(p.picked.single!.providerKey, 'GPT');
    expect(p.picked.single!.modelId, 'gpt-6.1-sol');
    expect(find.byKey(const ValueKey('aip-model-picker-scroll')), findsNothing);
  });

  testWidgets('先分类再选型号：默认停在当前模型的分类，切到 GPT 只列 GPT 的', (tester) async {
    final p = await setUpPicker(tester);
    await p.open();

    // 两个分类，带各自的个数
    expect(category('claude'), findsOneWidget);
    expect(category('gpt'), findsOneWidget);
    Finder spoken(String label) => find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.label == label,
    );
    expect(spoken('Claude 10 个'), findsOneWidget);
    expect(spoken('GPT 3 个'), findsOneWidget);
    // 点击区域够大：常用胶囊和分类格都不小于 48
    expect(tester.getSize(category('claude')).height, greaterThanOrEqualTo(48));
    final chipArea = find
        .ancestor(
          of: quick('Claude::claude-opus-5-5'),
          matching: find.byType(GestureDetector),
        )
        .first;
    expect(tester.getSize(chipArea).height, greaterThanOrEqualTo(48));
    // 当前是 Claude Opus 5.5：列的是 Claude 的型号，没有 GPT 的
    expect(row('Claude::claude-opus-5-5'), findsOneWidget);
    expect(row('Claude::claude-haiku-5-5'), findsNothing);
    await toggleFamily(tester, 'Haiku');
    expect(row('Claude::claude-haiku-5-5'), findsOneWidget);
    expect(row('GPT::gpt-5.3-codex'), findsNothing);
    // 当前在用的那一行有勾，别的行没有
    expect(
      find.byKey(const ValueKey('aip-current-Claude::claude-opus-5-5')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('aip-current-Claude::claude-haiku-5-5')),
      findsNothing,
    );

    // 切到 GPT
    await tester.ensureVisible(category('gpt'));
    await settle(tester);
    await tester.tap(category('gpt'));
    await settle(tester);
    await p.save('0.1.8-model-picker-gpt');
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    expect(row('GPT::gpt-5.6'), findsOneWidget);
    expect(row('GPT::gpt-5.3-codex'), findsOneWidget);
    expect(row('Claude::claude-haiku-5-5'), findsNothing);
    // “常用”一排不跟着分类变
    expect(quick('Claude::claude-opus-5-5'), findsOneWidget);

    // 选一个具体型号
    await tester.ensureVisible(row('GPT::gpt-5.3-codex'));
    await settle(tester);
    await tester.tap(row('GPT::gpt-5.3-codex'));
    await settle(tester);
    expect(p.picked.single!.providerKey, 'GPT');
    expect(p.picked.single!.modelId, 'gpt-5.3-codex');
  });

  testWidgets('长 GPT 列表按版本收起，搜索所有系列，清空后保留展开状态', (tester) async {
    final p = await setUpPicker(
      tester,
      currentProvider: 'GPT',
      currentModel: 'gpt-6.1-sol',
    );
    await tester.runAsync(
      () => p.settings.setAipModels('GPT', const [
        'gpt-6.2-astra',
        'gpt-6.2-sol',
        'gpt-6.1-sol',
        'gpt-6.1-terra',
        'gpt-6',
        'gpt-6-luna',
        'gpt-5.6',
        'gpt-5.3-codex',
        'custom-preview',
      ]),
    );
    await p.open();
    await p.save('model-groups-gpt');
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    expect(row('GPT::gpt-6.1-terra'), findsOneWidget);
    expect(row('GPT::gpt-6.2-astra'), findsNothing);
    expect(family('gpt', 'Codex'), findsOneWidget);
    expect(family('gpt', '其他'), findsOneWidget);
    await tester.tap(family('gpt', 'GPT 6.1'));
    await settle(tester);
    expect(row('GPT::gpt-6.1-sol'), findsNothing);
    final search = find.byKey(const ValueKey('aip-model-search'));
    await tester.enterText(search, '6.1');
    await settle(tester);
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    await tester.enterText(search, '');
    await settle(tester);
    expect(row('GPT::gpt-6.1-sol'), findsNothing);
    await tester.tap(family('gpt', 'GPT 6.2'));
    await settle(tester);
    await tester.tap(row('GPT::gpt-6.2-astra'));
    await settle(tester);
    expect(p.picked.single!.modelId, 'gpt-6.2-astra');
  });

  testWidgets('0.2.14 分组顺序与命名：Claude 里 Mythos 独立成组排在 Fable 后面；GPT 里生图模型归 Image 排最后，不再落“其他”', (
    tester,
  ) async {
    final p = await setUpPicker(tester);
    await tester.runAsync(() async {
      await p.settings.setAipModels('Claude', const [
        'claude-opus-5-5',
        'claude-opus-5-6',
        'claude-sonnet-5-5',
        'claude-haiku-5-5',
        'claude-fable-5-1',
        'claude-mythos-1',
      ]);
      await p.settings.setAipModels('GPT', const [
        'gpt-6.1-sol',
        'gpt-5.6',
        'gpt-5.3-codex',
        'o3',
        'o4-mini',
        'gpt-image-2',
        'dall-e-3',
        'chatgpt-image-latest',
      ]);
    });
    await p.open();
    // Claude：Opus → Sonnet → Haiku → Fable → Mythos，没有“其他”
    double? prevY;
    for (final name in ['Opus', 'Sonnet', 'Haiku', 'Fable', 'Mythos']) {
      final f = family('claude', name);
      expect(f, findsOneWidget, reason: name);
      final y = tester.getTopLeft(f).dy;
      if (prevY != null) {
        expect(y, greaterThan(prevY), reason: '$name 排在上一组后面');
      }
      prevY = y;
    }
    expect(family('claude', '其他'), findsNothing);
    // 展开 Mythos：claude-mythos-1 显示友好名称
    await tester.ensureVisible(family('claude', 'Mythos'));
    await settle(tester);
    await tester.tap(family('claude', 'Mythos'));
    await settle(tester);
    expect(row('Claude::claude-mythos-1'), findsOneWidget);
    expect(find.text('Claude Mythos 1'), findsOneWidget);

    // GPT：GPT 6.1 → GPT 5.6 → Codex → o3 → o4 → Image，没有“其他”
    await tester.ensureVisible(category('gpt'));
    await settle(tester);
    await tester.tap(category('gpt'));
    await settle(tester);
    prevY = null;
    for (final name in ['GPT 6.1', 'GPT 5.6', 'Codex', 'o3', 'o4', 'Image']) {
      final f = family('gpt', name);
      expect(f, findsOneWidget, reason: name);
      final y = tester.getTopLeft(f).dy;
      if (prevY != null) {
        expect(y, greaterThan(prevY), reason: '$name 排在上一组后面');
      }
      prevY = y;
    }
    expect(family('gpt', '其他'), findsNothing);
    await tester.ensureVisible(family('gpt', 'Image'));
    await settle(tester);
    await tester.tap(family('gpt', 'Image'));
    await settle(tester);
    expect(row('GPT::gpt-image-2'), findsOneWidget);
    expect(row('GPT::dall-e-3'), findsOneWidget);
    expect(row('GPT::chatgpt-image-latest'), findsOneWidget);
    expect(find.text('GPT Image 2'), findsOneWidget);
    expect(find.text('DALL-E 3'), findsOneWidget);
    expect(find.text('ChatGPT Image latest'), findsOneWidget);
    await close(tester);
  });

  testWidgets('当前模型是 GPT 的：打开就停在 GPT 分类；左右滑能切分类', (tester) async {
    final p = await setUpPicker(
      tester,
      currentProvider: 'GPT',
      currentModel: 'gpt-6.1-sol',
    );
    await p.open();
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    expect(row('Claude::claude-opus-5'), findsNothing);

    // 往右滑 → 回到左边的 Claude
    await tester.fling(row('GPT::gpt-5.6'), const Offset(300, 0), 1200);
    await settle(tester);
    expect(row('Claude::claude-opus-5'), findsOneWidget);
    expect(row('GPT::gpt-5.6'), findsNothing);
    // 往左滑 → GPT
    await tester.fling(
      row('Claude::claude-opus-5-5'),
      const Offset(-300, 0),
      1200,
    );
    await settle(tester);
    expect(row('GPT::gpt-5.6'), findsOneWidget);
    // 已经在最右边：再往左滑不动
    await tester.fling(row('GPT::gpt-5.6'), const Offset(-300, 0), 1200);
    await settle(tester);
    expect(row('GPT::gpt-5.6'), findsOneWidget);
    expect(p.picked, isEmpty);
    await close(tester);
  });

  testWidgets('搜索：跨分类列出匹配的型号，清空后回到原样', (tester) async {
    final p = await setUpPicker(tester);
    await p.open();

    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      'so',
    );
    await settle(tester);
    await p.save('0.1.8-model-picker-search');
    // Sonnet 三个（Claude）+ GPT 6.1 sol（GPT），不用先切分类
    expect(row('Claude::claude-sonnet-5-5'), findsOneWidget);
    expect(row('Claude::claude-sonnet-5'), findsOneWidget);
    expect(row('Claude::claude-sonnet-4-6'), findsOneWidget);
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    expect(row('Claude::claude-opus-5-5'), findsNothing);
    // 搜索时不显示“常用”和分类条
    expect(find.byKey(const ValueKey('aip-quick-row')), findsNothing);
    expect(find.byKey(const ValueKey('aip-category-tabs')), findsNothing);

    // 按模型 ID 也能搜到（带日期的那个）
    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      '20251001',
    );
    await settle(tester);
    expect(row('Claude::claude-haiku-4-5-20251001'), findsOneWidget);
    expect(row('Claude::claude-haiku-5-5'), findsNothing);

    // 搜分类名：列出这一类的全部
    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      'gpt',
    );
    await settle(tester);
    expect(row('GPT::gpt-5.6'), findsOneWidget);
    expect(row('GPT::gpt-5.3-codex'), findsOneWidget);
    expect(row('Claude::claude-opus-5-5'), findsNothing);

    // 读屏：清除按钮读作“清除搜索”
    expect(find.byTooltip('清除搜索'), findsOneWidget);

    // 搜不到
    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      'zzz',
    );
    await settle(tester);
    expect(find.textContaining('没有找到'), findsOneWidget);

    // 清空
    await tester.enterText(find.byKey(const ValueKey('aip-model-search')), '');
    await settle(tester);
    expect(find.byKey(const ValueKey('aip-quick-row')), findsOneWidget);
    expect(find.byKey(const ValueKey('aip-category-tabs')), findsOneWidget);

    // 在搜索结果里点一个
    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      'haiku 5',
    );
    await settle(tester);
    await tester.tap(row('Claude::claude-haiku-5-5'));
    await settle(tester);
    expect(p.picked.single!.modelId, 'claude-haiku-5-5');
  });

  testWidgets('设为常用 / 取消常用：点心形或长按，“常用”一排马上跟着变', (tester) async {
    final p = await setUpPicker(tester);
    await p.open();

    Future<void> backToQuickRow() async {
      final scroll = tester.widget<CustomScrollView>(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
      );
      scroll.controller!.jumpTo(0);
      await settle(tester);
    }

    // 读屏：心形要说清现在是哪种状态
    await toggleFamily(tester, 'Haiku');
    String? spoken(String key) => tester
        .widget<IosIconButton>(find.byKey(ValueKey('aip-pin-$key')))
        .semanticLabel;
    expect(spoken('Claude::claude-opus-5-5'), '已设为常用，点一下取消');
    expect(spoken('Claude::claude-haiku-5-5'), '未设为常用，点一下设为常用');

    // Haiku 5.5 一开始不在“常用”里
    expect(quick('Claude::claude-haiku-5-5'), findsNothing);
    await tester.ensureVisible(row('Claude::claude-haiku-5-5'));
    await settle(tester);
    await tester.tap(
      find.byKey(const ValueKey('aip-pin-Claude::claude-haiku-5-5')),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await settle(tester);
    expect(p.settings.isModelPinned('Claude', 'claude-haiku-5-5'), isTrue);
    await backToQuickRow();
    expect(quick('Claude::claude-haiku-5-5'), findsOneWidget);
    expect(spoken('Claude::claude-haiku-5-5'), '已设为常用，点一下取消');
    await p.save('0.1.8-model-picker-pinned');

    // 长按“常用”里的 Sonnet 5.5 → 取消常用（默认主力也能取消）
    await tester.ensureVisible(quick('Claude::claude-sonnet-5-5'));
    await settle(tester);
    await tester.longPress(quick('Claude::claude-sonnet-5-5'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await settle(tester);
    expect(p.settings.isModelPinned('Claude', 'claude-sonnet-5-5'), isFalse);
    expect(quick('Claude::claude-sonnet-5-5'), findsNothing);

    // 长按列表里的一行 → 设为常用
    await toggleFamily(tester, 'Fable');
    await tester.ensureVisible(row('Claude::claude-fable-5'));
    await settle(tester);
    await tester.longPress(row('Claude::claude-fable-5'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await settle(tester);
    expect(p.settings.isModelPinned('Claude', 'claude-fable-5'), isTrue);
    await backToQuickRow();
    expect(quick('Claude::claude-fable-5'), findsOneWidget);
    // 设常用不会选中模型、不关面板
    expect(p.picked, isEmpty);
    expect(
      find.byKey(const ValueKey('aip-model-picker-scroll')),
      findsOneWidget,
    );
    // 让提示条的计时器走完
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
    await close(tester);
    // 没选模型就关掉：返回空
    expect(p.picked, [null]);
  });

  testWidgets('只有一类模型（比如只登录了 Claude 的密钥）：不显示分类条', (tester) async {
    final p = await setUpPicker(tester, withGpt: false);
    await p.open();
    expect(find.byKey(const ValueKey('aip-category-tabs')), findsNothing);
    expect(row('Claude::claude-opus-5-5'), findsOneWidget);
    expect(quick('Claude::claude-opus-5-5'), findsOneWidget);
    expect(quick('GPT::gpt-6.1-sol'), findsNothing);
    await close(tester);
  });

  testWidgets('限定服务商时（设置里用）：只列该服务商的型号，不显示“常用”', (tester) async {
    final p = await setUpPicker(tester, limitProviderKey: 'GPT');
    await p.open();
    expect(find.byKey(const ValueKey('aip-quick-row')), findsNothing);
    expect(find.byKey(const ValueKey('aip-category-tabs')), findsNothing);
    expect(row('GPT::gpt-6.1-sol'), findsOneWidget);
    expect(row('Claude::claude-opus-5-5'), findsNothing);
    await close(tester);
  });

  testWidgets('会话单独指定过模型时：顶上有“跟随助手”，点了返回“取消指定”', (tester) async {
    final p = await setUpPicker(tester, allowInherit: true);
    await p.open();
    expect(find.text('跟随助手'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('aip-model-inherit')));
    await settle(tester);
    expect(p.picked.single!.isInherit, isTrue);
  });

  testWidgets('一个型号都没有时：给一句说明，不崩；搜索框照常可用', (tester) async {
    // 网关回了空清单时设置里保留原来的清单（不会被清空）
    final p = await setUpPicker(tester, limitProviderKey: '没有这个服务商');
    await tester.runAsync(() => p.settings.setAipModels('Claude', const []));
    expect(
      p.settings.getProviderConfig('Claude').enabledModels,
      isNotEmpty,
      reason: '空清单不覆盖已有的',
    );
    // 面板限定到一个没有任何型号的服务商：列表为空
    await p.open();
    expect(find.text('还没有可用的模型，稍后再试'), findsOneWidget);
    expect(find.byKey(const ValueKey('aip-quick-row')), findsNothing);
    expect(find.byKey(const ValueKey('aip-category-tabs')), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('aip-model-search')),
      'gpt',
    );
    await settle(tester);
    expect(tester.takeException(), isNull);
    await close(tester);
    expect(p.picked, [null]);
  });

  testWidgets('深色主题下能正常打开（存图用）', (tester) async {
    final p = await setUpPicker(tester, brightness: Brightness.dark);
    await p.open();
    await p.save('0.1.8-model-picker-dark');
    expect(quick('Claude::claude-opus-5-5'), findsOneWidget);
    await close(tester);
  });
}
