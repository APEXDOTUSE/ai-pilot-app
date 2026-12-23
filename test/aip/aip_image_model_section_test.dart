// 0.2.14：生图模型偏好——设置里可以选用哪个生图模型（GPT 的 gpt-image-* / dall-e-*，
// Grok 的 grok-imagine-image*），存进设置；聊天里的 image_gen 优先用它，
// 没选或不在清单时按默认偏好（gpt-image-2.6-sunburst → gpt-image-2）回退。
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_image_model_section.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _gptKey = 'sk-openai-0123456789abcdef';
const _grokKey = 'sk-grok-0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;
  BusinessTestHarness? lastHarness;

  setUp(() {
    gw = FakeGateway();
    gw.addGrokGroup();
    gw.keyModels[_claudeKey] = ['claude-opus-5-5'];
    gw.keyModels[_gptKey] = ['gpt-6.1-sol'];
    gw.keyModels[_grokKey] = ['grok-4.1', 'grok-imagine-image'];
  });

  Future<SettingsProvider> makeSettings() async {
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([_claudeKey, _gptKey, _grokKey]);
    AipSession.instance = session;
    final harness = await createBusinessTestHarness();
    lastHarness = harness;
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    await settings.setProviderConfig(
      AipConfig.gptProviderKey,
      ProviderConfig.defaultsFor(
        AipConfig.gptProviderKey,
      ).copyWith(
        apiKey: _gptKey,
        enabled: true,
        models: ['gpt-6.1-sol', 'gpt-image-2', 'gpt-image-2.6-sunburst'],
      ),
    );
    await settings.setProviderConfig(
      AipConfig.grokProviderKey,
      ProviderConfig.defaultsFor(
        AipConfig.grokProviderKey,
      ).copyWith(
        apiKey: _grokKey,
        enabled: true,
        models: ['grok-4.1', 'grok-imagine-image', 'grok-imagine-video'],
      ),
    );
    return settings;
  }

  test('生图模型偏好：默认没选（空），选了记住并通知；重新加载设置还在', () async {
    final settings = await makeSettings();
    expect(settings.aipImageModel, '');
    var notified = 0;
    settings.addListener(() => notified++);

    await settings.setAipImageModel('grok-imagine-image');
    expect(settings.aipImageModel, 'grok-imagine-image');
    expect(notified, 1);
    // 同样的值不重复通知
    await settings.setAipImageModel('  grok-imagine-image  ');
    expect(settings.aipImageModel, 'grok-imagine-image');
    expect(notified, 1);

    // 模拟下次启动：同一份存储重新读
    final again = SettingsProvider(lastHarness!.preferences);
    await again.loaded;
    addTearDown(again.dispose);
    expect(again.aipImageModel, 'grok-imagine-image');

    await again.setAipImageModel('');
    expect(again.aipImageModel, '');
  });

  testWidgets('设置里能选生图模型：列出 GPT 和 Grok 的生图模型；选完显示并保存，能选回默认', (
    tester,
  ) async {
    final settings = await makeSettings();
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: const MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: AipImageModelSection())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('aip-image-model-row'));
    expect(row, findsOneWidget);
    expect(find.text('生图模型'), findsOneWidget);
    // 没选时显示默认会用的模型（和桌面版一致：2.6-sunburst）
    expect(find.text('默认（GPT Image 2.6 sunburst）'), findsOneWidget);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('aip-image-model-sheet')), findsOneWidget);
    expect(find.text('默认（自动）'), findsOneWidget);
    expect(find.text('GPT Image 2'), findsOneWidget);
    expect(find.text('GPT Image 2.6 sunburst'), findsOneWidget);
    expect(find.text('Grok Imagine Image'), findsOneWidget);
    // 视频和聊天模型不列
    expect(find.text('Grok Imagine Video'), findsNothing);
    expect(find.text('Grok 4.1'), findsNothing);

    await tester.tap(find.text('Grok Imagine Image'));
    await tester.pumpAndSettle();
    expect(settings.aipImageModel, 'grok-imagine-image');
    expect(find.byKey(const ValueKey('aip-image-model-sheet')), findsNothing);
    expect(find.text('Grok Imagine Image'), findsOneWidget);
    expect(find.text('默认（GPT Image 2.6 sunburst）'), findsNothing);

    // 选回默认
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.text('默认（自动）'));
    await tester.pumpAndSettle();
    expect(settings.aipImageModel, '');
    expect(find.text('默认（GPT Image 2.6 sunburst）'), findsOneWidget);
  });

  testWidgets('用户选的生图模型不在清单里：设置里显示按默认回退，不是选的那个', (tester) async {
    final settings = await makeSettings();
    await settings.setAipImageModel('gpt-image-1.5');
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: const MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: AipImageModelSection())),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('默认（GPT Image 2.6 sunburst）'), findsOneWidget);
  });
}
