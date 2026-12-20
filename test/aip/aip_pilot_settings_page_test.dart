// 0.2.8：“Pilot 配置”二级页 + 设置页一级列表只留入口。
// 二级页包含：账号卡片、分组（API 密钥登录时隐藏）、Claude Code 模拟开关、语音输入。
import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_account_card.dart';
import 'package:Kelivo/aip/pages/aip_claude_identity_section.dart';
import 'package:Kelivo/aip/pages/aip_group_section.dart';
import 'package:Kelivo/aip/pages/aip_pilot_settings_page.dart';
import 'package:Kelivo/aip/pages/aip_voice_section.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/settings/pages/settings_page.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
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

  Future<void> pumpPilot(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const AipPilotSettingsPage(),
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
    expect(find.text('语音输入'), findsOneWidget);
    expect(find.byType(AipVoiceSection), findsOneWidget);
    expect(find.text('连着蓝牙耳机时用耳机麦克风'), findsOneWidget);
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
}
