// “同时问两个模型”的界面（假数据，不发请求）：
//   回答区三种排法（标签切换 / 上下卡片 / 横屏左右两栏）、标签上“谁还在写 / 没成功”、
//   左右滑、底部切换器带模型名、“对比”按钮、输入框上方的“对比中 … ✕”、
//   模型面板顶部的开关（第一次打开提醒费用）、设置里选排法。
// 设了环境变量 AIP_SHOT_DIR 时把画面存成图片（放进 kelivo-app-out\screenshots\compare\）。
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:Kelivo/aip/aip_compare.dart';
import 'package:Kelivo/aip/aip_pinned_models.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_compare_entry.dart';
import 'package:Kelivo/aip/pages/aip_compare_ui.dart';
import 'package:Kelivo/aip/pages/aip_model_picker.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Kelivo/features/home/controllers/streaming_content_notifier.dart';
import 'package:Kelivo/features/model/widgets/model_select_sheet.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/markdown/markdown_with_code_highlight.dart';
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
];
const _gptModels = ['gpt-6.1-sol', 'gpt-5.6'];

const AipModelRef _opus = (providerKey: 'Claude', modelId: 'claude-opus-5-5');
const AipModelRef _sonnet = (
  providerKey: 'Claude',
  modelId: 'claude-sonnet-5-5',
);
const AipModelRef _gpt = (providerKey: 'GPT', modelId: 'gpt-6.1-sol');

const _question = '帮我写一封请假邮件，明天一天';
// （测试里装的字体缺几个字形，例子里避开了数字和个别字，免得截图上出现方块）
const _claudeAnswer =
    '王经理您好：\n\n因家里有事，明天需要请假，后天回来上班。手头的周报已交给小李跟进，'
    '如有急事可以电话联系我。\n\n给您添麻烦了，谢谢！\n\n小陈';
const _gptAnswer =
    '王经理：\n\n您好！我明天想请个事假，处理家里的事情。\n\n'
    '**工作安排**\n\n- 周报今天下班前发出；\n- 明天的例会请小李代我参加；\n'
    '- 有紧急情况随时打我电话。\n\n请您批准，谢谢。\n\n小陈';
final _longAnswer = [
  for (var i = 1; i <= 14; i++) '第 $i 段：这是一段比较长的回答，用来看折叠起来是什么样子，展开之后又是什么样子。',
].join('\n\n');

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

ChatMessage _answer(
  int version,
  AipModelRef model,
  String content, {
  bool streaming = false,
}) => ChatMessage(
  id: 'answer-$version',
  role: 'assistant',
  content: content,
  conversationId: 'c1',
  groupId: 'answer-0',
  version: version,
  providerId: model.providerKey,
  modelId: model.modelId,
  isStreaming: streaming,
);

class _GatedLoader extends AipCompareLoader {
  _GatedLoader(this.load);
  final Future<List<ChatMessage>> Function() load;

  @override
  Future<List<ChatMessage>> versions(String conversationId, String groupId) =>
      load();

  @override
  Future<Set<String>> failed(String conversationId, List<String> ids) async =>
      const <String>{};
}

class _FakeLoader extends AipCompareLoader {
  _FakeLoader(this.all, {this.failedIds = const <String>{}});
  final List<ChatMessage> all;
  final Set<String> failedIds;
  var versionLoads = 0;

  @override
  Future<List<ChatMessage>> versions(
    String conversationId,
    String groupId,
  ) async {
    versionLoads++;
    return all;
  }

  @override
  Future<Set<String>> failed(String conversationId, List<String> ids) async =>
      failedIds.intersection(ids.toSet());
}

void main() {
  final shotDir = Platform.environment['AIP_SHOT_DIR'];
  final shot = GlobalKey();

  Future<SettingsProvider> makeSettings(WidgetTester tester) async {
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
      await session.loginWithKeys([_claudeKey, _gptKey]);
      AipSession.instance = session;
      // 用不随用例结束而关闭的那种设置存储：界面里点一下就会写设置（“看过提示了”等），
      // 写入是在测试的假时钟里发起的，用例结束时如果去关库会一直等这次写入。
      final prefs = createBusinessTestPreferences();
      await prefs.load();
      settings = SettingsProvider(prefs);
      await settings.loaded;
      await settings.setAipModels('Claude', _claudeModels);
      await settings.setAipModels('GPT', _gptModels);
      await settings.setCurrentModel('Claude', 'claude-opus-5-5');
    });
    addTearDown(settings.dispose);
    return settings;
  }

  Future<void> save(WidgetTester tester, String name) async {
    if (shotDir == null) return;
    final boundary =
        shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      File('$shotDir/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
    });
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 搭一页“聊天”：用户的问题 + 一组对比回答 + 输入框上方的细条。
  Future<
    ({
      SettingsProvider settings,
      List<int> selections,
      ValueNotifier<int> selected,
      _FakeLoader loader,
    })
  >
  pumpChat(
    WidgetTester tester, {
    required List<ChatMessage> versions,
    int selectedVersion = 0,
    Set<String> streamingIds = const <String>{},
    Set<String> failedIds = const <String>{},
    AipCompareArrangement? arrangement,
    Size size = const Size(1080, 2340),
    Brightness brightness = Brightness.light,
    bool strip = true,
    StreamingContentNotifier? streamingContent,
    Widget Function(ChatMessage)? otherBuilder,
    ValueChanged<ChatMessage>? restore,
    double bottomSpace = 24,
  }) async {
    if (shotDir != null) await tester.runAsync(_loadFonts);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final settings = await makeSettings(tester);
    final selections = <int>[];
    final selected = ValueNotifier<int>(selectedVersion);
    addTearDown(selected.dispose);
    final loader = _FakeLoader(versions, failedIds: failedIds);
    final palette = ThemePalettes.defaultPalette;
    await tester.pumpWidget(
      RepaintBoundary(
        key: shot,
        child: MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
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
              body: SafeArea(
                child: Column(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        key: const ValueKey('chat-scroll'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const SizedBox(height: 12),
                            Align(
                              alignment: Alignment.centerRight,
                              child: Builder(
                                builder: (context) => Container(
                                  margin: const EdgeInsets.fromLTRB(
                                    60,
                                    0,
                                    12,
                                    6,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 9,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context).colorScheme.primary
                                        .withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                  child: const Text(
                                    _question,
                                    style: TextStyle(fontSize: 15),
                                  ),
                                ),
                              ),
                            ),
                            ValueListenableBuilder<int>(
                              valueListenable: selected,
                              builder: (context, version, _) {
                                final tabs = AipCompare.tabsFor(
                                  versions,
                                  selectedVersion: version,
                                );
                                final current = versions.firstWhere(
                                  (m) => m.version == version,
                                );
                                final index = versions.indexOf(current);
                                return AipCompareGroup(
                                  conversationId: 'c1',
                                  groupId: 'answer-0',
                                  tabs: tabs,
                                  streamingIds: streamingIds,
                                  streamingContent: streamingContent,
                                  loader: loader,
                                  otherAnswerBuilder: otherBuilder,
                                  onRestoreComparison: restore,
                                  arrangement: arrangement,
                                  isLatest: true,
                                  onSelectVersion: (v) {
                                    selections.add(v);
                                    selected.value = v;
                                  },
                                  // 选中的那个回答：和消息列表里一样的完整回答。
                                  // 0.2.9：对比里两个“版本”就是两个模型，切换交给标签 / 卡片，
                                  // 底部那个“1/2”切换器不显示（和 message_list_view 的
                                  // hideVersionSwitcher: compareTabs.length >= 2 一致）。
                                  child: ChatMessageWidget(
                                    message: current,
                                    showModelIcon: false,
                                    showTokenStats: false,
                                    versionIndex: index,
                                    versionCount: tabs.length >= 2
                                        ? 1
                                        : versions.length,
                                    versionLabel: tabs.length >= 2
                                        ? null
                                        : AipCompare.shortName(
                                            (
                                              providerKey: current.providerId!,
                                              modelId: current.modelId!,
                                            ),
                                            aipCompareModelName(settings, (
                                              providerKey: current.providerId!,
                                              modelId: current.modelId!,
                                            )),
                                          ),
                                    onPrevVersion: tabs.length >= 2
                                        ? null
                                        : index > 0
                                        ? () => selected.value =
                                              versions[index - 1].version
                                        : null,
                                    onNextVersion: tabs.length >= 2
                                        ? null
                                        : index < versions.length - 1
                                        ? () => selected.value =
                                              versions[index + 1].version
                                        : null,
                                    onRegenerate: () {},
                                    onCompare: current.isStreaming
                                        ? null
                                        : () => selections.add(-1),
                                    onMore: () {},
                                  ),
                                );
                              },
                            ),
                            SizedBox(height: bottomSpace),
                          ],
                        ),
                      ),
                    ),
                    if (strip)
                      AipCompareStrip(
                        first: _opus,
                        second: _gpt,
                        onClose: () => selections.add(-2),
                        onTap: () => selections.add(-3),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    return (
      settings: settings,
      selections: selections,
      selected: selected,
      loader: loader,
    );
  }

  /// 回答的正文是 Markdown 渲染出来的（不是一个个 Text）：看渲染器拿到的文字。
  Finder shows(String part) => find.byWidgetPredicate(
    (w) => w is MarkdownWithCodeHighlight && w.text.contains(part),
  );

  Finder tab(AipModelRef m) =>
      find.byKey(ValueKey('aip-compare-tab-${m.providerKey}::${m.modelId}'));

  group('标签切换（默认）', () {
    testWidgets('回答上方两个模型标签：带模型名，看得到谁写完了、谁还在写；对比里没有底部“1/2”切换器', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, '王经理：您好！我明天想请个事假', streaming: true),
      ];
      final chat = await pumpChat(
        tester,
        versions: versions,
        streamingIds: {'answer-1'},
      );
      await save(tester, 'compare-tabs-writing');

      expect(
        find.byKey(const ValueKey('aip-compare-tabs-layout')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tab(_opus), matching: find.text('Opus 5.5')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tab(_gpt), matching: find.text('GPT 6.1 sol')),
        findsOneWidget,
      );
      // Claude 写完了（对勾），GPT 还在写（跳动的点）
      expect(
        find.descendant(
          of: tab(_opus),
          matching: find.byKey(const ValueKey('aip-compare-done')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: tab(_gpt),
          matching: find.byKey(const ValueKey('aip-compare-writing')),
        ),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(tab(_gpt)).label,
        contains(AipCompare.statusWriting),
      );
      // 显示的是 Claude 的回答，整屏宽
      expect(shows('王经理您好'), findsOneWidget);
      // 0.2.9：对比回答底部不再有“1/2”切换器（切换靠上面的标签 / 卡片）
      expect(
        find.byKey(const ValueKey('aip-compare-version-label')),
        findsNothing,
      );
      expect(find.text('Opus 5.5 · 1/2'), findsNothing);
      expect(find.text('1/2'), findsNothing);
      // 回答下方有“对比”按钮
      expect(find.byKey(const ValueKey('aip-compare-button')), findsOneWidget);
      // 第一次见到：提示当前显示的回答是上文
      expect(find.text(AipCompare.continueHint), findsOneWidget);
      // 没显示出来的那一路的正文没有被取（不驱动界面）
      expect(chat.loader.versionLoads, 0);
      // 标签的点击区域够大
      expect(tester.getSize(tab(_gpt)).height, greaterThanOrEqualTo(34));
    });

    testWidgets('点标签切到另一个模型；切过之后提示不再出现', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      final chat = await pumpChat(tester, versions: versions);
      await tester.tap(tab(_gpt));
      await settle(tester);
      expect(chat.selections, [1]);
      expect(shows('工作安排'), findsOneWidget);
      expect(find.text('GPT 6.1 sol · 2/2'), findsNothing);
      expect(find.text('2/2'), findsNothing);
      expect(
        find.byKey(const ValueKey('aip-compare-version-label')),
        findsNothing,
      );
      expect(chat.settings.aipCompareHintSeen, isTrue);
      expect(find.text(AipCompare.continueHint), findsNothing);
      await save(tester, 'compare-tabs-gpt');
      // 点已经选中的标签不重复触发
      await tester.tap(tab(_gpt));
      await settle(tester);
      expect(chat.selections, [1]);
    });

    testWidgets('左右滑动切换：往左滑看下一个，往右滑回来', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      final chat = await pumpChat(tester, versions: versions);
      final answer = find.byKey(const ValueKey('aip-compare-answer'));

      await tester.fling(answer, const Offset(-300, 0), 1200);
      await settle(tester);
      expect(chat.selections, [1]);
      expect(shows('工作安排'), findsOneWidget);

      await tester.fling(answer, const Offset(300, 0), 1200);
      await settle(tester);
      expect(chat.selections, [1, 0]);
      expect(shows('王经理您好'), findsOneWidget);

      // 慢慢拖过去也行（不用甩）：一秒钟拖 160，速度不够“甩”，靠距离
      await tester.timedDrag(
        answer,
        const Offset(-160, 6),
        const Duration(seconds: 1),
      );
      await settle(tester);
      expect(chat.selections, [1, 0, 1]);
    });

    test('左右滑什么时候接手：那个方向还有回答、明显是横着划；否则不抢（留给侧边栏和上下滚动）', () {
      bool accepts(
        double dx,
        double dy, {
        bool next = true,
        bool previous = true,
      }) => aipCompareSwipeAccepts(
        dx: dx,
        dy: dy,
        touchSlop: 18,
        allowNext: next,
        allowPrevious: previous,
      );
      // 横着划够了就接手，比系统的门槛（18）早一点
      expect(accepts(-12, 1), isTrue);
      expect(accepts(12, -2), isTrue);
      expect(accepts(-8, 0), isFalse, reason: '还没划够');
      // 已经是第一个回答：往右滑不接（留给侧边栏）；已经是最后一个：往左滑不接
      expect(accepts(40, 0, previous: false), isFalse);
      expect(accepts(-40, 0, previous: false), isTrue);
      expect(accepts(-40, 0, next: false), isFalse);
      expect(accepts(40, 0, next: false), isTrue);
      // 上下滚动时带一点横向的晃动：不接
      expect(accepts(-14, 30), isFalse);
      expect(accepts(-20, 12), isFalse);
      expect(accepts(-30, 12), isTrue);
    });

    testWidgets('没成功的那个：标签上是感叹号，读屏说“没成功”', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, '模型那边繁忙，稍后再试一次。'),
      ];
      await pumpChat(tester, versions: versions, failedIds: {'answer-1'});
      await save(tester, 'compare-tabs-failed');
      expect(
        find.descendant(
          of: tab(_gpt),
          matching: find.byKey(const ValueKey('aip-compare-failed')),
        ),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(tab(_gpt)).label,
        contains(AipCompare.statusFailed),
      );
      expect(
        find.descendant(
          of: tab(_opus),
          matching: find.byKey(const ValueKey('aip-compare-failed')),
        ),
        findsNothing,
      );
    });

    testWidgets('某个模型重新生成过：还是两个标签，名字后面带序号', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
        _answer(2, _opus, '王经理：明天请假，望批准。小陈'),
      ];
      await pumpChat(tester, versions: versions, selectedVersion: 2);
      expect(tab(_opus), findsOneWidget);
      expect(tab(_gpt), findsOneWidget);
      expect(
        find.descendant(of: tab(_opus), matching: find.text('Opus 5.5 ②')),
        findsOneWidget,
      );
      // 0.2.9：对比里没有底部“1/2”切换器（以前这里会显示 “Opus 5.5 · 3/3”）
      expect(find.text('Opus 5.5 · 3/3'), findsNothing);
      expect(
        find.byKey(const ValueKey('aip-compare-version-label')),
        findsNothing,
      );
    });

    testWidgets('暗色主题：两家的颜色仍然分得开', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      await pumpChat(tester, versions: versions, brightness: Brightness.dark);
      await save(tester, 'compare-tabs-dark');
      expect(tab(_opus), findsOneWidget);
      expect(
        AipCompare.accent(
          _opus,
          brightness: Brightness.dark,
          fallback: Colors.white,
        ),
        isNot(
          AipCompare.accent(
            _gpt,
            brightness: Brightness.dark,
            fallback: Colors.white,
          ),
        ),
      );
    });
  });

  group('上下卡片（设置里可选）', () {
    testWidgets('两张卡都摊开：各带模型名；选中的那张写着“接着聊这个”，另一张有“用这个继续”', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      final chat = await pumpChat(tester, versions: versions);
      await tester.runAsync(
        () => chat.settings.setAipCompareLayout(AipCompareLayout.cards),
      );
      await settle(tester);
      await settle(tester);
      await save(tester, 'compare-cards');

      expect(
        find.byKey(const ValueKey('aip-compare-cards-layout')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('aip-compare-tabbar')), findsNothing);
      // 卡片头上各有模型的全名（选中的那张里，回答自己也带着名字）
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey('aip-compare-card-Claude::claude-opus-5-5'),
          ),
          matching: find.text('Claude Opus 5.5'),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('aip-compare-card-GPT::gpt-6.1-sol')),
          matching: find.text('GPT 6.1 sol'),
        ),
        findsOneWidget,
      );
      expect(find.text(AipCompare.usingThis), findsOneWidget);
      // 两个回答都看得到
      expect(shows('王经理您好'), findsOneWidget);
      expect(shows('工作安排'), findsOneWidget);
      expect(chat.loader.versionLoads, greaterThan(0));

      await tester.ensureVisible(
        find.byKey(const ValueKey('aip-compare-use-GPT::gpt-6.1-sol')),
      );
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-use-GPT::gpt-6.1-sol')),
      );
      await settle(tester);
      expect(chat.selections, [1]);
    });

    testWidgets('长回答先折叠，点“展开全文”看全部，再点收起', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _longAnswer),
      ];
      await pumpChat(
        tester,
        versions: versions,
        arrangement: AipCompareArrangement.cards,
      );
      await settle(tester);
      await save(tester, 'compare-cards-collapsed');
      final card = find.byKey(
        const ValueKey('aip-compare-card-GPT::gpt-6.1-sol'),
      );
      final expand = find.byKey(
        const ValueKey('aip-compare-expand-GPT::gpt-6.1-sol'),
      );
      expect(expand, findsOneWidget);
      expect(
        find.descendant(of: expand, matching: find.textContaining('展开全文')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: expand, matching: find.textContaining('字')),
        findsOneWidget,
      );
      final collapsed = tester.getSize(card).height;
      expect(collapsed, lessThan(AipCompare.cardCollapsedHeight + 110));

      await tester.ensureVisible(expand);
      await tester.tap(expand);
      await settle(tester);
      expect(tester.getSize(card).height, greaterThan(collapsed + 100));
      expect(
        find.descendant(of: expand, matching: find.text(AipCompare.collapse)),
        findsOneWidget,
      );
      await tester.ensureVisible(expand);
      await tester.tap(expand);
      await settle(tester);
      expect(tester.getSize(card).height, closeTo(collapsed, 2));
    });

    testWidgets('另一张卡还在写：跟着流式内容走，标着“写作中”', (tester) async {
      final streaming = StreamingContentNotifier();
      addTearDown(streaming.dispose);
      streaming.getNotifier('answer-1');
      streaming.updateContent('answer-1', '王经理：您好！', 0);
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, '', streaming: true),
      ];
      await pumpChat(
        tester,
        versions: versions,
        streamingIds: {'answer-1'},
        arrangement: AipCompareArrangement.cards,
        streamingContent: streaming,
      );
      expect(shows('王经理：您好！'), findsOneWidget);
      streaming.updateContent('answer-1', '王经理：您好！我明天想请个事假。', 0);
      await settle(tester);
      expect(shows('我明天想请个事假'), findsOneWidget);
      await save(tester, 'compare-cards-writing');
    });
  });

  testWidgets('对比卡片恢复另一条的思考和消息，切换后不串用数据', (tester) async {
    final versions = [
      _answer(0, _opus, '第一条正文').copyWith(reasoningText: '思考甲'),
      _answer(1, _gpt, '第二条正文').copyWith(reasoningText: '思考乙'),
    ];
    final restored = <String>[];
    final chat = await pumpChat(
      tester,
      versions: versions,
      arrangement: AipCompareArrangement.cards,
      restore: (m) => restored.add(m.id),
      otherBuilder: (m) => ChatMessageWidget(
        message: m,
        reasoningText: m.reasoningText,
        showTokenStats: false,
      ),
    );
    await settle(tester);
    expect(restored, ['answer-1']);
    List<ChatMessageWidget> cards() => tester
        .widgetList<ChatMessageWidget>(find.byType(ChatMessageWidget))
        .toList();
    expect(cards(), hasLength(2));
    expect(cards().last.reasoningText, '思考乙');
    chat.selected.value = 1;
    await settle(tester);
    expect(restored.last, 'answer-0');
    expect(cards().first.reasoningText, '思考甲');
  });

  group('横屏左右两栏', () {
    testWidgets('窄横屏两栏的长回答各自滚动', (tester) async {
      await pumpChat(
        tester,
        versions: [
          _answer(0, _opus, _claudeAnswer * 12),
          _answer(1, _gpt, _gptAnswer * 12),
        ],
        size: const Size(1704, 960),
        strip: false,
      );
      await settle(tester);
      Finder lane(int i) => find.byKey(PageStorageKey('aip-lane-answer-$i'));
      double offset(int i) =>
          tester.widget<SingleChildScrollView>(lane(i)).controller!.offset;
      await tester.drag(lane(0), const Offset(0, -75));
      await settle(tester);
      expect(offset(0), greaterThan(0));
      expect(offset(1), 0);
      final left = offset(0);
      await tester.drag(lane(1), const Offset(0, -75));
      await settle(tester);
      expect(offset(1), greaterThan(0));
      expect(offset(0), left);
    });

    testWidgets('审查后：横屏每一栏用到大约 3/4 的屏高（不是减掉 220 只剩一小条）', (tester) async {
      await pumpChat(
        tester,
        versions: [
          _answer(0, _opus, _claudeAnswer * 12),
          _answer(1, _gpt, _gptAnswer * 12),
        ],
        size: const Size(2340, 1080), // 780 x 360 dp 的横屏手机
        strip: false,
      );
      await settle(tester);
      final lane = find.byKey(const PageStorageKey('aip-lane-answer-0'));
      final screen = 1080 / 3;
      expect(tester.getSize(lane).height, greaterThanOrEqualTo(screen * 0.7));
      expect(aipCompareColumnMaxHeight(360), 270);
      expect(aipCompareColumnMaxHeight(150), 160, reason: '键盘弹出来也留够高');
    });

    testWidgets('审查后：栏里滚到底还接着往上推，外面的聊天列表接着滚', (tester) async {
      await pumpChat(
        tester,
        versions: [
          _answer(0, _opus, _claudeAnswer * 12),
          _answer(1, _gpt, _gptAnswer * 12),
        ],
        size: const Size(1704, 960),
        strip: false,
      );
      await settle(tester);
      final lane = find.byKey(const PageStorageKey('aip-lane-answer-0'));
      final inner = tester.widget<SingleChildScrollView>(lane).controller!;
      // 外层 = 包着两栏的那个聊天列表（chat-scroll）
      final outer = Scrollable.of(
        tester.element(find.byKey(const ValueKey('aip-compare-columns-layout'))),
      ).position;
      expect(outer.pixels, 0);
      // 一口气往上推很多：先把栏里推到底，多出来的交给外面
      await tester.drag(lane, const Offset(0, -4000));
      await settle(tester);
      expect(inner.offset, inner.position.maxScrollExtent);
      expect(outer.pixels, greaterThan(0), reason: '外层列表接着滚了');
      // 反过来：栏里先滚回顶，再往下拉，外层往回滚
      final before = outer.pixels;
      await tester.drag(lane, const Offset(0, 4000));
      await settle(tester);
      expect(inner.offset, 0);
      expect(outer.pixels, lessThan(before));
    });

    testWidgets('审查后：另一路刚写完、新内容还没取到时，不闪回写到一半的内容', (tester) async {
      final settings = await makeSettings(tester);
      tester.view.physicalSize = const Size(2340, 1080);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final half = _answer(1, _gpt, '写到一半', streaming: true);
      final full = _answer(1, _gpt, '写到一半，现在写完了');
      final claude = _answer(0, _opus, _claudeAnswer);
      final gate = Completer<void>();
      var loads = 0;
      final loader = _GatedLoader(() async {
        loads++;
        if (loads == 1) return [claude, half];
        await gate.future;
        return [claude, full];
      });
      final content = StreamingContentNotifier();
      content.getNotifier(half.id);
      final streaming = ValueNotifier<Set<String>>({half.id});
      addTearDown(streaming.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsProvider>.value(
          value: settings,
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ValueListenableBuilder<Set<String>>(
                  valueListenable: streaming,
                  builder: (context, ids, _) => AipCompareGroup(
                    conversationId: 'c1',
                    groupId: 'answer-0',
                    tabs: AipCompare.tabsFor([
                      claude,
                      ids.isEmpty ? full : half,
                    ], selectedVersion: 0),
                    streamingIds: ids,
                    streamingContent: content,
                    loader: loader,
                    otherAnswerBuilder: (m) => Text(
                      'BODY:${m.content}',
                      key: const ValueKey('other-body'),
                    ),
                    arrangement: AipCompareArrangement.columns,
                    isLatest: true,
                    onSelectVersion: (_) {},
                    child: const Text('Claude 的回答'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      content.updateContent(half.id, '写到一半，现在写完了', 10);
      await tester.pump();
      // 那一路写完：通知器被拿掉，第二次取内容还卡着
      content.removeNotifier(half.id);
      streaming.value = <String>{};
      await settle(tester);
      expect(loads, 2);
      expect(find.text('BODY:写到一半'), findsNothing, reason: '不闪回半截');
      expect(find.text('BODY:写到一半，现在写完了'), findsOneWidget);
      gate.complete();
      await settle(tester);
      expect(find.text('BODY:写到一半，现在写完了'), findsOneWidget);
    });

    testWidgets('屏幕够宽（≥600）自动左右两栏，不用设置；竖屏窄屏还是标签', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      // 横过来的手机：780 x 360 dp
      final chat = await pumpChat(
        tester,
        versions: versions,
        size: const Size(2340, 1080),
        strip: false,
      );
      await settle(tester);
      await save(tester, 'compare-landscape-columns');
      expect(chat.settings.aipCompareLayout, AipCompareLayout.tabs);
      expect(
        find.byKey(const ValueKey('aip-compare-columns-layout')),
        findsOneWidget,
      );
      final left = tester.getRect(
        find.byKey(
          const ValueKey('aip-compare-column-Claude::claude-opus-5-5'),
        ),
      );
      final right = tester.getRect(
        find.byKey(const ValueKey('aip-compare-column-GPT::gpt-6.1-sol')),
      );
      expect(left.right, lessThan(right.left), reason: '左右并排');
      expect(left.top, right.top);
      expect((left.width - right.width).abs(), lessThan(1));
      expect(left.width, greaterThan(300), reason: '每栏够宽');
      expect(shows('王经理您好'), findsOneWidget);
      expect(shows('工作安排'), findsOneWidget);

      // 转回竖屏：回到标签
      tester.view.physicalSize = const Size(1080, 2340);
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-compare-tabs-layout')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('aip-compare-columns-layout')),
        findsNothing,
      );
    });

    testWidgets('竖屏再宽也到不了 600 的手机（411dp）：不做左右并排', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      await pumpChat(tester, versions: versions, size: const Size(1233, 2600));
      expect(
        find.byKey(const ValueKey('aip-compare-columns-layout')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('aip-compare-tabs-layout')),
        findsOneWidget,
      );
    });
  });

  group('输入框上方的“对比中”与模型按钮', () {
    testWidgets('细条写着两个模型的名字；点 ✕ 关掉；点文字去改模型', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      final chat = await pumpChat(tester, versions: versions);
      expect(find.text('对比中：Opus 5.5 + GPT 6.1 sol'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('aip-compare-pair-icon')),
        findsOneWidget,
      );
      // ✕ 的点击区域不小于 40
      final close = find.byKey(const ValueKey('aip-compare-strip-close'));
      expect(tester.getSize(close).height, greaterThanOrEqualTo(40));
      expect(tester.getSize(close).width, greaterThanOrEqualTo(40));
      await tester.tap(close);
      await tester.pump();
      expect(chat.selections, contains(-2));
      await tester.tap(find.byKey(const ValueKey('aip-compare-strip-label')));
      await tester.pump();
      expect(chat.selections, contains(-3));
    });
  });

  group('模型面板顶部的开关', () {
    Future<
      ({
        SettingsProvider settings,
        List<(AipModelRef, AipModelRef?)> applied,
        Future<void> Function() open,
      })
    >
    pumpPicker(
      WidgetTester tester, {
      AipModelRef? partner,
      Future<void> Function(AipModelRef, AipModelRef?)? onApply,
    }) async {
      if (shotDir != null) await tester.runAsync(_loadFonts);
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final settings = await makeSettings(tester);
      final applied = <(AipModelRef, AipModelRef?)>[];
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
              theme: buildLightThemeForScheme(palette.light),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: TextButton(
                      key: const ValueKey('open'),
                      onPressed: () => showModelSelector(
                        context,
                        initialProviderKey: 'Claude',
                        initialModelId: 'claude-opus-5-5',
                        aipCompare: AipPickerCompare(
                          partner: partner,
                          onApply: (primary, second) async {
                            applied.add((primary, second));
                            await onApply?.call(primary, second);
                          },
                        ),
                      ),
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

      return (settings: settings, applied: applied, open: open);
    }

    Finder row(String key) => find.byKey(ValueKey('aip-model-$key'));
    final toggle = find.byKey(const ValueKey('aip-compare-switch'));

    testWidgets('顶部有“同时问两个模型”，说明只对当前对话生效、费用大约翻倍；默认是关的', (tester) async {
      final p = await pumpPicker(tester);
      await p.open();
      await save(tester, 'compare-picker-off');
      expect(find.text(AipCompare.switchTitle), findsOneWidget);
      expect(find.textContaining('只对当前对话生效'), findsOneWidget);
      expect(find.textContaining('费用大约翻倍'), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-compare-picked')), findsNothing);
      expect(find.byKey(const ValueKey('aip-compare-done')), findsNothing);
      // 开关在搜索框下面、型号列表上面
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('aip-compare-card'))).dy,
        lessThan(tester.getTopLeft(row('Claude::claude-opus-5-5')).dy),
      );
      // 关着时和原来一样：点一个就选中并收起
      await tester.ensureVisible(row('Claude::claude-sonnet-5-5'));
      await tester.pump();
      await tester.tap(row('Claude::claude-sonnet-5-5'));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsNothing,
      );
      expect(p.applied, isEmpty);
    });

    testWidgets('第一次打开：自动配上另一家的主力，立刻生效，并提醒一次费用；之后不再提醒', (tester) async {
      final p = await pumpPicker(tester);
      await p.open();
      expect(p.settings.aipCompareCostNoticeShown, isFalse);
      await tester.tap(toggle);
      await settle(tester);

      expect(p.applied, [(_opus, _gpt)]);
      // 费用提醒
      expect(
        find.byKey(const ValueKey('aip-compare-cost-notice')),
        findsOneWidget,
      );
      expect(find.textContaining('费用大约翻倍'), findsWidgets);
      await save(tester, 'compare-cost-notice');
      await tester.tap(find.text(AipCompare.costNoticeOk));
      await settle(tester);
      expect(p.settings.aipCompareCostNoticeShown, isTrue);

      // 面板还开着：显示已选的两个，底部有“完成”
      expect(
        find.byKey(
          const ValueKey('aip-compare-picked-Claude::claude-opus-5-5'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('aip-compare-done')), findsOneWidget);
      await save(tester, 'compare-picker-on');

      // 关掉再开：不再提醒
      await tester.tap(toggle);
      await settle(tester);
      expect(p.applied.last, (_opus, null));
      await tester.tap(toggle);
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-compare-cost-notice')),
        findsNothing,
      );
      expect(p.applied.last, (_opus, _gpt));
      // 收起面板（面板开着时不能再开第二个，留着会影响后面的用例）
      await tester.tap(find.byKey(const ValueKey('aip-compare-done')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsNothing,
      );
    });

    testWidgets('先移除主模型再移除第二个，可从空选择重新选', (tester) async {
      final p = await pumpPicker(tester, partner: _gpt);
      await p.open();
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-picked-Claude::claude-opus-5-5')),
      );
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-compare-picked-Claude::claude-opus-5-5')),
        findsNothing,
      );
      expect(p.applied.last, (_gpt, null));
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
      );
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
        findsNothing,
      );
      // 0.2.15：一个都不剩时也会通知——回到打开面板时的主模型（只问一个）
      expect(p.applied.last, (_opus, null));
      await tester.ensureVisible(row('Claude::claude-sonnet-5-5'));
      await tester.pump();
      await tester.tap(row('Claude::claude-sonnet-5-5'));
      await settle(tester);
      expect(p.applied.last, (_sonnet, null));
      await tester.tap(find.byKey(const ValueKey('aip-compare-done')));
      await settle(tester);
    });

    testWidgets('0.2.15 对比开着时把模型全部去掉：回到打开面板时的模型并照常通知 onApply', (
      tester,
    ) async {
      final p = await pumpPicker(tester, partner: _gpt);
      await p.open();
      // 先去掉主模型 Opus（只剩 GPT，成为主模型），再去掉 GPT（一个都不剩）
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-picked-Claude::claude-opus-5-5')),
      );
      await settle(tester);
      expect(p.applied.last, (_gpt, null));
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
      );
      await settle(tester);
      // 空选择也要通知：回到打开面板时的主模型，只问一个
      expect(p.applied.last, (_opus, null));
      // 面板还开着，可以重新选（不会把对话留在已去掉的模型上）
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsOneWidget,
      );
      await tester.ensureVisible(row('Claude::claude-sonnet-5-5'));
      await tester.pump();
      await tester.tap(row('Claude::claude-sonnet-5-5'));
      await settle(tester);
      expect(p.applied.last, (_sonnet, null));
      await tester.tap(find.byKey(const ValueKey('aip-compare-done')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsNothing,
      );
    });

    testWidgets('0.2.15 onApply 报错不影响面板操作（不抛未处理异常）', (tester) async {
      final p = await pumpPicker(
        tester,
        partner: _gpt,
        onApply: (_, _) async => throw StateError('apply failed'),
      );
      await p.open();
      await tester.ensureVisible(row('Claude::claude-sonnet-5-5'));
      await tester.pump();
      await tester.tap(row('Claude::claude-sonnet-5-5'));
      await settle(tester);
      expect(tester.takeException(), isNull);
      // 面板还在，选择已经变了
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsOneWidget,
      );
      expect(p.applied, isNotEmpty);
      await tester.tap(find.byKey(const ValueKey('aip-compare-done')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('开着时点型号是勾选：已满两个时点第三个＝换掉“对比的那个”，主模型不变；“完成”收起面板', (
      tester,
    ) async {
      final p = await pumpPicker(tester, partner: _gpt);
      await tester.runAsync(p.settings.markAipCompareCostNoticeShown);
      await p.open();
      // 进来时就是开着的，两个已选，并标出 ① 主模型 / ② 对比的模型
      expect(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
        findsOneWidget,
      );
      expect(find.text('①'), findsOneWidget);
      expect(find.text('②'), findsOneWidget);
      // 已经满两个：再点第三个，直接顶替第二个（对比的模型），主模型 Opus 不动
      await tester.ensureVisible(row('Claude::claude-sonnet-5-5'));
      await tester.pump();
      await tester.tap(row('Claude::claude-sonnet-5-5'));
      await settle(tester);
      expect(p.applied.last, (_opus, _sonnet));
      expect(
        find.byKey(const ValueKey('aip-compare-picked-Claude::claude-sonnet-5-5')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsOneWidget,
      );

      // 点掉 Sonnet（②），只剩主模型
      await tester.tap(
        find.byKey(
          const ValueKey('aip-compare-picked-Claude::claude-sonnet-5-5'),
        ),
      );
      await settle(tester);
      expect(p.applied.last, (_opus, null));
      expect(find.textContaining('再选一个模型'), findsOneWidget);

      // 再选 GPT：变成 Opus + GPT（切到 GPT 分类）
      await tester.tap(find.byKey(const ValueKey('aip-category-gpt')));
      await settle(tester);
      await tester.ensureVisible(row('GPT::gpt-6.1-sol'));
      await tester.pump();
      await tester.tap(row('GPT::gpt-6.1-sol'));
      await settle(tester);
      expect(p.applied.last, (_opus, _gpt));
      expect(
        find.byKey(const ValueKey('aip-compare-picked-GPT::gpt-6.1-sol')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('aip-compare-done')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-model-picker-scroll')),
        findsNothing,
      );
    });
  });

  group('只对某一句的两个入口', () {
    Future<List<AipModelRef?>> pumpSheets(
      WidgetTester tester, {
      required bool sendKey,
    }) async {
      if (shotDir != null) await tester.runAsync(_loadFonts);
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final settings = await makeSettings(tester);
      final picked = <AipModelRef?>[];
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
              theme: buildLightThemeForScheme(palette.light),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: TextButton(
                      key: const ValueKey('open'),
                      onPressed: () async => picked.add(
                        sendKey
                            ? await showAipSendCompareSheet(
                                context,
                                current: _opus,
                              )
                            : await showAipCompareSheet(
                                context,
                                current: _opus,
                                exclude: const [_opus],
                              ),
                      ),
                      child: const Text('打开'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open')));
      await settle(tester);
      return picked;
    }

    testWidgets('回答下方“对比”：先推荐另一家的主力，选了就用它', (tester) async {
      final picked = await pumpSheets(tester, sendKey: false);
      await save(tester, 'compare-sheet');
      expect(find.text(AipCompare.compareSheetTitle), findsOneWidget);
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('GPT 6.1 sol'), findsOneWidget);
      // 已经答过的模型（这条回答自己的）不在里面
      expect(find.text('Claude Opus 5.5'), findsNothing);
      expect(find.textContaining('额度'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('aip-compare-pick-GPT::gpt-6.1-sol')),
      );
      await settle(tester);
      expect(picked, [_gpt]);
    });

    testWidgets('长按发送键：“这一句同时问 GPT 6.1 sol”，说明只对这一句生效', (tester) async {
      final picked = await pumpSheets(tester, sendKey: true);
      await save(tester, 'compare-send-longpress');
      expect(find.text('这一句同时问 GPT 6.1 sol'), findsOneWidget);
      expect(find.textContaining('只对这一句生效'), findsOneWidget);
      expect(find.text('选其他模型…'), findsOneWidget);
      await tester.tap(find.text('这一句同时问 GPT 6.1 sol'));
      await settle(tester);
      expect(picked, [_gpt]);
    });

    testWidgets('不选直接关掉：什么都不发生', (tester) async {
      final picked = await pumpSheets(tester, sendKey: true);
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await settle(tester);
      expect(picked, [null]);
    });
  });

  // ---------------------------------------------------------------- 0.2.9 对比回答

  group('0.2.9 对比回答：快捷切换、底部切换器、展开不跳', () {
    testWidgets('对比回答旁边的小按钮：标签 ↔ 上下卡片，点一下立即切换并记住', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      final chat = await pumpChat(tester, versions: versions);
      final toggle = find.byKey(const ValueKey('aip-compare-layout-toggle'));
      expect(find.byKey(const ValueKey('aip-compare-tabs-layout')), findsOneWidget);
      expect(toggle, findsOneWidget);
      expect(
        find.descendant(
          of: toggle,
          matching: find.text(AipCompare.layoutToggleToCards),
        ),
        findsOneWidget,
      );
      // 点一下 → 立即变成上下卡片，并写进设置
      await tester.tap(toggle);
      await settle(tester);
      await settle(tester);
      expect(chat.settings.aipCompareLayout, AipCompareLayout.cards);
      expect(
        find.byKey(const ValueKey('aip-compare-cards-layout')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('aip-compare-tabs-layout')), findsNothing);
      expect(
        find.descendant(
          of: toggle,
          matching: find.text(AipCompare.layoutToggleToTabs),
        ),
        findsOneWidget,
      );
      // 两张卡都看得到
      expect(shows('王经理您好'), findsOneWidget);
      expect(shows('工作安排'), findsOneWidget);
      // 再点一下 → 回到标签
      await tester.tap(toggle);
      await settle(tester);
      await settle(tester);
      expect(chat.settings.aipCompareLayout, AipCompareLayout.tabs);
      expect(find.byKey(const ValueKey('aip-compare-tabs-layout')), findsOneWidget);
      expect(
        find.descendant(
          of: toggle,
          matching: find.text(AipCompare.layoutToggleToCards),
        ),
        findsOneWidget,
      );
    });

    testWidgets('设置里选的是上下卡片：一进来就是卡片，小按钮显示“标签”', (tester) async {
      final versions = [
        _answer(0, _opus, _claudeAnswer),
        _answer(1, _gpt, _gptAnswer),
      ];
      // 先搭一次，把设置改成卡片，再用同一份设置重新搭一页（模拟下次进来）
      final first = await pumpChat(tester, versions: versions);
      await tester.runAsync(
        () => first.settings.setAipCompareLayout(AipCompareLayout.cards),
      );
      await settle(tester);
      expect(
        find.byKey(const ValueKey('aip-compare-cards-layout')),
        findsOneWidget,
      );
      final toggle = find.byKey(const ValueKey('aip-compare-layout-toggle'));
      expect(
        find.descendant(
          of: toggle,
          matching: find.text(AipCompare.layoutToggleToTabs),
        ),
        findsOneWidget,
      );
      // 左右两栏（屏幕够宽）不显示这个小按钮
      await pumpChat(
        tester,
        versions: versions,
        arrangement: AipCompareArrangement.columns,
      );
      expect(
        find.byKey(const ValueKey('aip-compare-columns-layout')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('aip-compare-layout-toggle')), findsNothing);
    });

    testWidgets('非对比（重新生成多个版本）：底部的“1/2”版本切换器照常显示、能切换', (tester) async {
      var prev = 0;
      var next = 0;
      final settings = await makeSettings(tester);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ],
          child: MaterialApp(
            locale: const Locale('zh', 'CN'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: ChatMessageWidget(
                  message: _answer(0, _opus, _claudeAnswer),
                  showModelIcon: false,
                  showTokenStats: false,
                  versionIndex: 0,
                  versionCount: 2,
                  onPrevVersion: () => prev++,
                  onNextVersion: () => next++,
                  onRegenerate: () {},
                  onMore: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('1/2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('aip-compare-version-label')),
        findsNothing,
      );
      final chevrons = find.descendant(
        of: find.byType(ChatMessageWidget),
        matching: find.byIcon(Lucide.ChevronRight),
      );
      expect(chevrons, findsOneWidget);
      await tester.tap(chevrons);
      await tester.pump();
      expect(next, 1);
      expect(prev, 0);
    });

    testWidgets('展开 / 收起长回答：被点的卡片停在原地，页面不乱跳；反复点也一样', (tester) async {
      // 展开后比一屏略矮一点：卡片顶边和“收起”按钮能同时在屏幕里
      final medium = _longAnswer.split('\n\n').take(3).join('\n\n');
      final versions = [_answer(0, _opus, medium), _answer(1, _gpt, medium)];
      await pumpChat(
        tester,
        versions: versions,
        arrangement: AipCompareArrangement.cards,
        size: const Size(1080, 1600), // 360×533dp，两张卡加起来超过一屏
        bottomSpace: 300, // 卡片下面留够内容，收起时列表不会一下滚到底被夹住
      );
      await settle(tester);
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const ValueKey('chat-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(scrollable.position.maxScrollExtent, greaterThan(0));
      for (final key in ['Claude::claude-opus-5-5', 'GPT::gpt-6.1-sol']) {
        final card = find.byKey(ValueKey('aip-compare-card-$key'));
        final expand = find.byKey(ValueKey('aip-compare-expand-$key'));
        expect(expand, findsOneWidget);
        for (var i = 0; i < 4; i++) {
          // 把卡片顶边滚到屏幕上方 16 处（页面不在最顶上，原来的问题就在这里出现）
          final pos = scrollable.position;
          final want = (pos.pixels + tester.getTopLeft(card).dy - 16).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
          pos.jumpTo(want);
          await tester.pump();
          final before = tester.getTopLeft(card).dy;
          final expanding = i.isEven;
          expect(
            tester.getRect(expand).bottom,
            lessThan(tester.getTopLeft(find.byKey(const ValueKey('aip-compare-strip'))).dy),
            reason: '展开 / 收起按钮要在滚动区里（不被底部细条挡住）才能点',
          );
          await tester.tap(expand);
          await tester.pump(); // 这一帧布局完就补回滚动位置
          await settle(tester);
          expect(
            tester.getTopLeft(card).dy,
            closeTo(before, 0.6),
            reason: '$key 第 ${i + 1} 次（${expanding ? '展开' : '收起'}）后卡片顶边没停在原地',
          );
          // 点的是“展开全文” / “收起”本身（展开全文带字数后缀）
          expect(
            find.descendant(
              of: expand,
              matching: find.textContaining(
                expanding ? AipCompare.collapse : AipCompare.expand,
              ),
            ),
            findsOneWidget,
          );
        }
      }
    });
  });
}
