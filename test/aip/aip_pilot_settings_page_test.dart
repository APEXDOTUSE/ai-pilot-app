// 0.2.8：“Pilot 配置”二级页 + 设置页一级列表只留入口。
// 二级页包含：账号卡片、分组（API 密钥登录时隐藏）、Claude Code 模拟开关、语音输入。
// 0.2.9：对比回答怎么排、后台继续回复（切到后台继续回复 / 回复完成提醒 / 任务状态隐私）
// 从“偏好设置”挪到这里；偏好设置里不再有这两项。
import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_compare.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_account_card.dart';
import 'package:Kelivo/aip/pages/aip_background_section.dart';
import 'package:Kelivo/aip/pages/aip_claude_identity_section.dart';
import 'package:Kelivo/aip/pages/aip_compare_layout_section.dart';
import 'package:Kelivo/aip/pages/aip_group_section.dart';
import 'package:Kelivo/aip/pages/aip_image_model_section.dart';
import 'package:Kelivo/aip/pages/aip_pilot_settings_page.dart';
import 'package:Kelivo/aip/pages/aip_pool_card.dart';
import 'package:Kelivo/aip/pages/aip_voice_section.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/features/settings/pages/display_settings_page.dart';
import 'package:Kelivo/features/settings/pages/mobile_background_settings_page.dart';
import 'package:Kelivo/features/settings/pages/settings_page.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/ios_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;
  late MemoryAipSecureStore store;
  late AipSession session;

  AipSession newSession() => AipSession(
    store: store,
    api: GatewayApi(client: gw.client()),
    deviceModel: () async => 'Pixel 9',
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AipClaudeIdentity.instance.debugReset();
    gw = FakeGateway();
    gw.groups.add({
      'id': 3,
      'name': 'Claude-2',
      'platform': 'anthropic',
      'status': 'active',
    });
    store = MemoryAipSecureStore();
    session = newSession();
    AipSession.instance = session;
  });

  tearDown(() {
    AipSession.instance = AipSession();
    AipClaudeIdentity.instance.debugReset();
  });

  const bgChannel = MethodChannel('test.pilot.background');
  final bgCalls = <MethodCall>[];
  var bgStatus = <String, Object>{};
  MobileBackgroundCoordinator? bgCoordinator;
  SettingsProvider? pilotSettings;

  setUp(() {
    bgCalls.clear();
    bgStatus = {'notificationsAuthorized': false};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(bgChannel, (call) async {
          bgCalls.add(call);
          return call.method == 'sync' || call.method == 'getStatus'
              ? bgStatus
              : null;
        });
    // 从设置页一级点进二级页时用的是全局 coordinator（原生通道 app.mobile_background）：给个空实现
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app.mobile_background'), (
          call,
        ) async {
          return call.method == 'sync' || call.method == 'getStatus'
              ? <String, Object>{}
              : null;
        });
  });

  tearDown(() {
    bgCoordinator?.dispose();
    bgCoordinator = null;
    pilotSettings?.dispose();
    pilotSettings = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(bgChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('app.mobile_background'),
          null,
        );
  });

  Future<void> pumpPilot(WidgetTester tester) async {
    final harness = await createBusinessTestHarness();
    addTearDown(harness.close);
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    pilotSettings = settings;
    bgCoordinator = MobileBackgroundCoordinator(
      platform: TargetPlatform.android,
      channel: bgChannel,
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AipPilotSettingsPage(backgroundCoordinator: bgCoordinator),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('账号登录：“Pilot 配置”页里有账号卡片、分组、Claude Code 模拟、语音输入', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpPilot(tester);

    expect(find.text('Pilot 配置'), findsOneWidget);
    expect(find.byType(AipAccountCard), findsOneWidget);
    expect(find.text('账号'), findsOneWidget);
    expect(find.text('分组'), findsOneWidget);
    expect(find.byType(AipGroupSection), findsOneWidget);
    expect(find.text('Claude-1'), findsOneWidget);
    expect(find.text('Claude Code 模拟'), findsOneWidget);
    expect(find.byType(AipClaudeIdentitySection), findsOneWidget);
    // 0.2.9：号池额度卡片（没拉到数据时卡片自己收起来）
    expect(find.byType(AipPoolCard), findsOneWidget);
    // 下面的语音输入要往下滚一点才进列表视野
    await tester.scrollUntilVisible(
      find.text('语音输入'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('语音输入'), findsOneWidget);
    expect(find.byType(AipVoiceSection), findsOneWidget);
    expect(find.text('连着蓝牙耳机时用耳机麦克风'), findsOneWidget);
    // 0.2.14：生图模型（设置里可选用哪个生图模型）
    await tester.scrollUntilVisible(
      find.text('生图'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('生图'), findsOneWidget);
    expect(find.byType(AipImageModelSection), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('生图模型'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('生图模型'), findsOneWidget);
    // 0.2.9：再往下是“对比回答”和“后台运行”
    await tester.scrollUntilVisible(
      find.text('对比回答'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('对比回答'), findsOneWidget);
    expect(find.byType(AipCompareLayoutSection), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('切到后台继续回复'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('后台运行'), findsOneWidget);
    expect(find.byType(AipBackgroundSection), findsOneWidget);
    // 二级页里不再有旧标题和副标题
    expect(find.text('带上 Claude Code 身份'), findsNothing);
    expect(find.textContaining('部分分组要求'), findsNothing);
  });

  testWidgets('API 密钥登录：分组仍然隐藏，其余照常显示', (tester) async {
    gw.keyModels['sk-claude-0123456789abcdef'] = ['claude-opus-5-5'];
    await tester.runAsync(
      () => session.loginWithKeys(['sk-claude-0123456789abcdef']),
    );
    expect(session.keyMode, isTrue);
    await pumpPilot(tester);

    expect(find.byType(AipAccountCard), findsOneWidget);
    expect(find.byType(AipGroupSection), findsNothing);
    expect(find.text('分组'), findsNothing);
    expect(find.text('Claude Code 模拟'), findsOneWidget);
    expect(find.byType(AipVoiceSection), findsOneWidget);
  });

  testWidgets('设置页一级列表只留“Pilot 配置”入口，点进去是二级页；通用/模型/数据/关于还在', (tester) async {
    final harness = await createBusinessTestHarness();
    addTearDown(harness.close);
    final settings = SettingsProvider(harness.preferences);
    addTearDown(settings.dispose);
    await settings.loaded;

    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const SettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 一级列表：只有入口，没有平台配置组件
    expect(find.text('Pilot 配置'), findsOneWidget);
    expect(find.byType(AipAccountCard), findsNothing);
    expect(find.byType(AipGroupSection), findsNothing);
    expect(find.byType(AipClaudeIdentitySection), findsNothing);
    expect(find.byType(AipVoiceSection), findsNothing);
    expect(find.text('账号'), findsNothing);
    expect(find.text('分组'), findsNothing);
    expect(find.text('Claude Code 模拟'), findsNothing);
    expect(find.text('语音输入'), findsNothing);
    // 原来的通用/模型/数据/关于还在
    final l10n = AppLocalizations.of(
      tester.element(find.byType(SettingsPage)),
    )!;
    expect(find.text(l10n.settingsPageGeneralSection), findsOneWidget);
    expect(find.text('模型'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text(l10n.settingsPageChatStorage),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text(l10n.settingsPageChatStorage), findsOneWidget);
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.text(l10n.settingsPageAbout), findsWidgets);
    // 回到顶部再点入口
    await tester.scrollUntilVisible(
      find.text('Pilot 配置'),
      -300,
      scrollable: find.byType(Scrollable).first,
    );

    // 点入口进入二级页
    await tester.tap(find.text('Pilot 配置'));
    await tester.pumpAndSettle();
    expect(find.byType(AipPilotSettingsPage), findsOneWidget);
    expect(find.byType(AipAccountCard), findsOneWidget);
    expect(find.byType(AipClaudeIdentitySection), findsOneWidget);
    expect(find.byType(AipVoiceSection), findsOneWidget);

    // 返回按钮回到设置页
    await tester.tap(find.byTooltip(l10n.settingsPageBackButton));
    await tester.pumpAndSettle();
    expect(find.byType(AipPilotSettingsPage), findsNothing);
    expect(find.text('Pilot 配置'), findsOneWidget);
  });

  testWidgets('0.2.9 对比回答怎么排：在 Pilot 配置里能改，选完记住；和卡片快捷切换是同一项', (tester) async {
    await pumpPilot(tester);
    final settings = pilotSettings!;
    expect(settings.aipCompareLayout, AipCompareLayout.tabs);

    final row = find.byKey(const ValueKey('aip-compare-layout-row'));
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text(AipCompare.layoutTitle), findsOneWidget);
    expect(find.text(AipCompare.layoutTabs), findsOneWidget);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('aip-compare-layout-sheet')), findsOneWidget);
    await tester.tap(find.textContaining(AipCompare.layoutCards));
    await tester.pumpAndSettle();

    expect(settings.aipCompareLayout, AipCompareLayout.cards);
    expect(find.byKey(const ValueKey('aip-compare-layout-sheet')), findsNothing);
    expect(find.text(AipCompare.layoutCards), findsOneWidget);

    // 再打开选回标签切换
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(AipCompare.layoutTabs));
    await tester.pumpAndSettle();
    expect(settings.aipCompareLayout, AipCompareLayout.tabs);
  });

  testWidgets('0.2.9 后台继续回复：三个开关默认全开，能改且写到设置里；更多后台设置能进原页面', (tester) async {
    await pumpPilot(tester);
    final settings = pilotSettings!;
    final coordinator = bgCoordinator!;
    await tester.runAsync(() => coordinator.flush());

    // 默认：后台继续回复、回复完成提醒打开（和 0.1.8 起的行为一致）；隐私模式默认关
    expect(settings.mobileBackground.androidEnabled, isTrue);
    expect(settings.mobileBackground.notificationsEnabled, isTrue);
    expect(settings.mobileBackground.privacyMode, isFalse);

    final section = find.byType(AipBackgroundSection);
    await tester.scrollUntilVisible(
      find.text('切到后台继续回复'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('切到后台继续回复'), findsOneWidget);
    expect(find.text('回复完成提醒'), findsOneWidget);
    expect(find.text('任务状态隐私'), findsOneWidget);
    final switches = tester
        .widgetList<IosSwitch>(
          find.descendant(of: section, matching: find.byType(IosSwitch)),
        )
        .map((s) => s.value)
        .toList();
    expect(switches, [true, true, false]);

    Future<void> toggle(String key) async {
      final target = find.byKey(ValueKey(key));
      await tester.scrollUntilVisible(
        target,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
      await tester.runAsync(() => coordinator.flush());
    }

    // 关掉“切到后台继续回复”
    await toggle('aip-background-execution');
    expect(settings.mobileBackground.androidEnabled, isFalse);
    expect(settings.mobileBackground.notificationsEnabled, isTrue);
    expect(bgCalls.where((c) => c.method == 'sync'), isNotEmpty);

    // 打开“任务状态隐私”
    await toggle('aip-background-privacy');
    expect(settings.mobileBackground.privacyMode, isTrue);

    // 关掉“回复完成提醒”不需要申请通知权限
    await toggle('aip-background-notifications');
    expect(settings.mobileBackground.notificationsEnabled, isFalse);
    expect(bgCalls.where((c) => c.method == 'requestPermission'), isEmpty);

    // 再打开“回复完成提醒”：没授权时申请通知权限
    await toggle('aip-background-notifications');
    expect(settings.mobileBackground.notificationsEnabled, isTrue);
    expect(
      bgCalls.where((c) => c.method == 'requestPermission').map((c) => c.arguments),
      contains('notifications'),
    );

    // 更多后台设置 → 原页面
    await toggle('aip-background-more');
    expect(find.byType(MobileBackgroundSettingsPage), findsOneWidget);
  });

  testWidgets('0.2.9 偏好设置里不再有“对比回答怎么排”和“后台继续回复”入口', (tester) async {
    final harness = await createBusinessTestHarness();
    addTearDown(harness.close);
    final settings = SettingsProvider(harness.preferences);
    addTearDown(settings.dispose);
    await settings.loaded;

    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const DisplaySettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(
      tester.element(find.byType(DisplaySettingsPage)),
    )!;
    final scrollable = find.byType(Scrollable).first;
    // 整页翻到底也没有这两项
    for (var i = 0; i < 12; i++) {
      expect(find.text(AipCompare.layoutTitle), findsNothing);
      expect(find.text(l10n.backgroundSettingsTitle), findsNothing);
      expect(find.byKey(const ValueKey('aip-compare-layout-row')), findsNothing);
      await tester.drag(scrollable, const Offset(0, -400));
      await tester.pumpAndSettle();
    }
    expect(find.text(AipCompare.layoutTitle), findsNothing);
    expect(find.text(l10n.backgroundSettingsTitle), findsNothing);
  });
}
