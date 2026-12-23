// 0.2.14：模型列表刷新。
//   - 冷启动（main.dart）和设置页“刷新模型列表”照旧；
//   - app 从后台回到前台（resumed）也刷新一次：距上一次刷新超过 5 分钟才真的去取，
//     5 分钟内不重复请求；取不到保持现状；
//   - setAipModels 保留用户设置（停用的模型、当前模型、自定义设置），把新模型加进来；
//   - 平台新加的 opus 5.6（claude-opus-5-6）和别的写法（claude-opus-5.6）自动出现在 Claude 分类。
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_model_categories.dart';
import 'package:Kelivo/aip/aip_pinned_models.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _gptKey = 'sk-openai-0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;

  setUp(() {
    gw = FakeGateway();
    AipProviderSync.debugResetForTest();
    AipPinnedModels.platformPinned = null;
  });

  tearDown(() {
    AipProviderSync.debugResetForTest();
    AipPinnedModels.platformPinned = null;
  });

  Future<SettingsProvider> setUpSession({
    required List<String> claudeModels,
    List<String> gptModels = const ['gpt-6.1-sol'],
  }) async {
    gw.keyModels[_claudeKey] = claudeModels;
    gw.keyModels[_gptKey] = gptModels;
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([_claudeKey, _gptKey]);
    AipSession.instance = session;
    final settings = SettingsProvider(
      (await createBusinessTestHarness()).preferences,
    );
    await settings.loaded;
    addTearDown(settings.dispose);
    return settings;
  }

  int modelRequests() => gw.log.where((e) => e == 'GET /v1/models').length;

  test('0.2.14 回到前台刷新模型清单：距上次超过 5 分钟才刷，5 分钟内不重复请求', () async {
    final settings = await setUpSession(
      claudeModels: ['claude-opus-5-5', 'claude-sonnet-5-5'],
    );
    final t0 = DateTime(2026, 12, 22, 10, 0);
    await AipProviderSync.refresh(settings, now: t0);
    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ]);
    expect(settings.getProviderConfig('GPT').models, ['gpt-6.1-sol']);

    // 平台后来新增了 opus 5.6、Mythos 和 GPT 生图模型
    gw.keyModels[_claudeKey] = [
      'claude-opus-5-6',
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-mythos-1',
    ];
    gw.keyModels[_gptKey] = ['gpt-6.1-sol', 'gpt-image-2'];
    gw.log.clear();

    // 3 分钟后回到前台：节流，不请求
    await AipProviderSync.refreshOnResume(
      settings,
      now: t0.add(const Duration(minutes: 3)),
    );
    expect(modelRequests(), 0, reason: '距上次刷新不到 5 分钟，不重复请求');
    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ]);

    // 6 分钟后回到前台：刷新，新模型自动出现在对应分类
    await AipProviderSync.refreshOnResume(
      settings,
      now: t0.add(const Duration(minutes: 6)),
    );
    expect(modelRequests(), 2, reason: 'Claude / GPT 各查一次');
    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-6',
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-mythos-1',
    ]);
    expect(settings.getProviderConfig('GPT').models, [
      'gpt-6.1-sol',
      'gpt-image-2',
    ]);

    // opus 5.6 出现在 Claude 分类的 Opus 组；Mythos 独立成组；生图模型归 GPT 的 Image 组
    expect(
      AipModelCategories.of('Claude', 'claude-opus-5-6').id,
      'claude',
    );
    expect(
      AipModelCategories.family(
        AipModelCategories.claude,
        'claude-opus-5-6',
      ),
      'Opus',
    );
    expect(
      AipModelCategories.family(
        AipModelCategories.claude,
        'claude-mythos-1',
      ),
      'Mythos',
    );
    expect(
      AipModelCategories.family(AipModelCategories.gpt, 'gpt-image-2'),
      'Image',
    );
    expect(aipModelDisplayName('claude-opus-5-6'), 'Claude Opus 5.6');
    expect(aipModelDisplayName('gpt-image-2'), 'GPT Image 2');
    // 友好名称也写进了服务商配置（界面各处显示 Claude Opus 5.6 而不是原始 ID）
    final cfg = settings.getProviderConfig('Claude');
    expect(
      (cfg.modelOverrides['claude-opus-5-6'] as Map?)?['name'],
      'Claude Opus 5.6',
    );

    // 刚刷过 2 分钟，再回前台不请求
    gw.log.clear();
    await AipProviderSync.refreshOnResume(
      settings,
      now: t0.add(const Duration(minutes: 8)),
    );
    expect(modelRequests(), 0);
  });

  test('0.2.14 平台返回别的 ID 写法（点号版本 / 服务商前缀）也归到 Claude 的 Opus 组', () async {
    final settings = await setUpSession(
      claudeModels: ['claude-opus-5-5'],
    );
    gw.keyModels[_claudeKey] = [
      'claude-opus-5-5',
      'claude-opus-5.6',
      'anthropic/claude-opus-5-6',
    ];
    await AipProviderSync.refresh(settings, now: DateTime(2026, 12, 22, 10));
    final models = settings.getProviderConfig('Claude').models;
    expect(models, [
      'claude-opus-5-5',
      'claude-opus-5.6',
      'anthropic/claude-opus-5-6',
    ]);
    for (final id in ['claude-opus-5.6', 'anthropic/claude-opus-5-6']) {
      expect(AipModelCategories.of('Claude', id).id, 'claude', reason: id);
      expect(
        AipModelCategories.family(AipModelCategories.claude, id),
        'Opus',
        reason: id,
      );
      expect(aipModelDisplayName(id), 'Claude Opus 5.6', reason: id);
    }
  });

  test('0.2.14 回到前台刷新失败（断网）保持现状，不抛出；恢复后再回前台能刷新', () async {
    final settings = await setUpSession(
      claudeModels: ['claude-opus-5-5', 'claude-sonnet-5-5'],
    );
    final t0 = DateTime(2026, 12, 22, 10, 0);
    await AipProviderSync.refresh(settings, now: t0);
    await settings.setCurrentModel('Claude', 'claude-sonnet-5-5');

    gw.keyModels[_claudeKey] = ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-opus-5-6'];
    gw.offline = true;
    await AipProviderSync.refreshOnResume(
      settings,
      now: t0.add(const Duration(minutes: 6)),
    );
    // 取不到：保留现有清单和当前模型
    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ]);
    expect(settings.currentModelProvider, 'Claude');
    expect(settings.currentModelId, 'claude-sonnet-5-5');

    // 恢复网络，再过一个节流周期回到前台：这次刷到新模型
    gw.offline = false;
    await AipProviderSync.refreshOnResume(
      settings,
      now: t0.add(const Duration(minutes: 12)),
    );
    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-opus-5-6',
    ]);
    expect(settings.currentModelId, 'claude-sonnet-5-5', reason: '当前模型不变');
  });

  test('0.2.14 setAipModels 保留用户设置（停用 / 当前模型 / 自定义设置），并加入新模型', () async {
    final settings = await setUpSession(
      claudeModels: ['claude-opus-5-5', 'claude-sonnet-5-5'],
    );
    await settings.setAipModels('Claude', [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ]);
    await settings.setCurrentModel('Claude', 'claude-opus-5-5');
    await settings.setModelEnabled('Claude', 'claude-sonnet-5-5', false);
    await settings.togglePinModel('Claude', 'claude-opus-5-5');
    // 给现有模型留一条自定义设置（例如推理档位）
    final before = settings.getProviderConfig('Claude');
    await settings.setProviderConfig(
      'Claude',
      before.copyWith(
        modelOverrides: {
          ...before.modelOverrides,
          'claude-opus-5-5': {
            ...((before.modelOverrides['claude-opus-5-5'] as Map?)
                    ?.cast<String, dynamic>() ??
                const <String, dynamic>{}),
            'reasoning': 'high',
          },
        },
      ),
    );
    final pinnedBefore = settings.pinnedModels.toList();

    await settings.setAipModels('Claude', [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-opus-5-6',
      'claude-mythos-1',
    ]);

    final cfg = settings.getProviderConfig('Claude');
    expect(cfg.models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-opus-5-6',
      'claude-mythos-1',
    ]);
    // 用户停用的模型仍停用；新模型默认可用
    expect(cfg.disabledModels, contains('claude-sonnet-5-5'));
    expect(cfg.enabledModels.toList(), [
      'claude-opus-5-5',
      'claude-opus-5-6',
      'claude-mythos-1',
    ]);
    expect(cfg.isModelEnabled('claude-opus-5-6'), isTrue);
    expect(cfg.isModelEnabled('claude-mythos-1'), isTrue);
    // 当前模型、常用不变
    expect(settings.currentModelProvider, 'Claude');
    expect(settings.currentModelId, 'claude-opus-5-5');
    expect(settings.pinnedModels.toList(), pinnedBefore);
    // 自定义设置保留；新模型补上友好名称
    final opus = cfg.modelOverrides['claude-opus-5-5'] as Map;
    expect(opus['reasoning'], 'high');
    expect(
      (cfg.modelOverrides['claude-opus-5-6'] as Map?)?['name'],
      'Claude Opus 5.6',
    );
    expect(
      (cfg.modelOverrides['claude-mythos-1'] as Map?)?['name'],
      'Claude Mythos 1',
    );
  });

  testWidgets('0.2.14 app 回到前台（resumed）时自动刷新模型清单', (tester) async {
    final settings = await setUpSession(
      claudeModels: ['claude-opus-5-5'],
    );
    await AipProviderSync.refresh(settings, now: DateTime(2026, 12, 22, 10));
    expect(settings.getProviderConfig('Claude').models, ['claude-opus-5-5']);

    AipProviderSync.installLifecycle(settings);
    AipProviderSync.debugResetForTest(); // 模拟距上次刷新已经超过 5 分钟
    gw.keyModels[_claudeKey] = ['claude-opus-5-5', 'claude-opus-5-6'];
    gw.log.clear();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() async {
      for (var i = 0; i < 50; i++) {
        if (settings.getProviderConfig('Claude').models.contains(
          'claude-opus-5-6',
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    expect(
      settings.getProviderConfig('Claude').models,
      ['claude-opus-5-5', 'claude-opus-5-6'],
      reason: '回到前台后自动从网关刷新模型清单',
    );
    expect(
      gw.count('GET /v1/models'),
      2,
      reason: 'Claude 和 GPT 两把密钥各查一次（Grok 没登录）',
    );
    expect(AipConfig.providerKeys, contains('Claude'));
  });
}
