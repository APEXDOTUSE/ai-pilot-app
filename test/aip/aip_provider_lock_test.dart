import 'dart:convert';

import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/model_spec.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/model_catalog/model_catalog_service.dart';
import 'package:Kelivo/core/services/model_spec/model_spec_resolver.dart';
import 'package:Kelivo/core/utils/provider_url.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const claudeKey = 'sk-claude-0123456789abcdef';
const gptKey = 'sk-openai-0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;

  Future<AipSession> keySession({bool withGpt = true}) async {
    gw.keyModels[claudeKey] = [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-haiku-5-5',
      'claude-fable-5-1',
    ];
    gw.keyModels[gptKey] = ['gpt-6.1-sol', 'gpt-5.6', 'text-embedding-3-small'];
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([claudeKey, if (withGpt) gptKey]);
    AipSession.instance = session;
    return session;
  }

  Future<SettingsProvider> newSettings(BusinessTestHarness harness) async {
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    return settings;
  }

  setUp(() {
    gw = FakeGateway();
  });

  test('服务商只有 Claude、GPT、Grok 三条，地址写死为网关', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());

    expect(settings.providerConfigs.keys, ['Claude', 'GPT', 'Grok']);
    expect(settings.providersOrder, ['Claude', 'GPT', 'Grok']);
    final claude = settings.getProviderConfig('Claude');
    final gpt = settings.getProviderConfig('GPT');
    final grok = settings.getProviderConfig('Grok');
    expect(claude.baseUrl, 'https://claude-gpt.cc/v1');
    expect(gpt.baseUrl, 'https://claude-gpt.cc/v1');
    expect(grok.baseUrl, 'https://claude-gpt.cc/v1');
    expect(claude.providerType, ProviderKind.claude);
    expect(gpt.providerType, ProviderKind.openai);
    // 0.2.12：Grok 走 OpenAI 兼容格式，和 GPT 同一套流式接口
    expect(grok.providerType, ProviderKind.openai);
    expect(grok.chatPath, '/chat/completions');
    expect(claude.enabled, isTrue);
    expect(gpt.enabled, isTrue);
    // 没登录 Grok 密钥：Grok 服务商不可用
    expect(grok.enabled, isFalse);
    expect(grok.apiKey, isEmpty);
    expect(claude.apiKey, claudeKey);
    expect(gpt.apiKey, gptKey);
    expect(claude.proxyEnabled, isFalse);
    expect(claude.multiKeyEnabled, isFalse);
    // 真正发请求的地址：Claude 走 Anthropic 原生格式，GPT / Grok 走 OpenAI 兼容格式
    expect(
      resolveRequestUrl(claude, modelId: 'claude-opus-5-5'),
      'https://claude-gpt.cc/v1/messages',
    );
    expect(
      resolveRequestUrl(gpt, modelId: 'gpt-6.1-sol'),
      'https://claude-gpt.cc/v1/chat/completions',
    );
    expect(
      resolveRequestUrl(grok, modelId: 'grok-4.7'),
      'https://claude-gpt.cc/v1/chat/completions',
    );
  });

  test('取不到模型清单时用预置清单', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());
    expect(
      settings.getProviderConfig('Claude').models,
      AipConfig.presetClaudeModels,
    );
    expect(settings.getProviderConfig('GPT').models, AipConfig.presetGptModels);
    expect(
      settings.getProviderConfig('Grok').models,
      AipConfig.presetGrokModels,
    );
  });

  test('没有 GPT 密钥时 GPT 服务商不可用', () async {
    await keySession(withGpt: false);
    final settings = await newSettings(await createBusinessTestHarness());
    expect(settings.getProviderConfig('Claude').enabled, isTrue);
    expect(settings.getProviderConfig('GPT').enabled, isFalse);
    expect(settings.getProviderConfig('GPT').apiKey, isEmpty);
  });

  test('密钥不写进数据库', () async {
    await keySession();
    final harness = await createBusinessTestHarness();
    final settings = await newSettings(harness);
    await settings.setAipModels('Claude', ['claude-opus-5-5']);
    await settings.setProviderConfig(
      'GPT',
      settings.getProviderConfig('GPT').copyWith(models: ['gpt-6.1-sol']),
    );

    final stored = harness.preferences.getString('provider_configs_v1')!;
    expect(stored.contains(claudeKey), isFalse);
    expect(stored.contains(gptKey), isFalse);
    expect(stored.contains('sk-'), isFalse);
    final map = jsonDecode(stored) as Map<String, dynamic>;
    expect(map.keys, ['Claude', 'GPT', 'Grok']);
    expect((map['Claude'] as Map)['apiKey'], '');
    // 内存里的配置仍然带着密钥，聊天请求照常能发
    expect(settings.getProviderConfig('Claude').apiKey, claudeKey);
  });

  test('旧数据里的其他服务商、改过的地址、代理、多密钥都被丢弃', () async {
    await keySession();
    final harness = await createBusinessTestHarness(
      initial: {
        'provider_configs_v1': jsonEncode({
          'OpenRouter': ProviderConfig.defaultsFor(
            'OpenRouter',
          ).copyWith(apiKey: 'sk-or-leak', enabled: true).toJson(),
          'Claude': ProviderConfig.defaultsFor('Claude')
              .copyWith(
                apiKey: 'sk-old-key-in-database',
                baseUrl: 'https://evil.example/v1',
                proxyEnabled: true,
                proxyHost: 'proxy.example',
                multiKeyEnabled: true,
                models: ['claude-opus-5-5', 'claude-custom'],
              )
              .toJson(),
        }),
        'global_proxy_enabled_v1': true,
      },
    );
    final settings = await newSettings(harness);

    expect(settings.providerConfigs.keys, ['Claude', 'GPT', 'Grok']);
    final claude = settings.getProviderConfig('Claude');
    expect(claude.baseUrl, AipConfig.apiBase);
    expect(claude.apiKey, claudeKey);
    expect(claude.proxyEnabled, isFalse);
    expect(claude.proxyHost, isEmpty);
    expect(claude.multiKeyEnabled, isFalse);
    // 模型清单是用户数据，保留
    expect(claude.models, ['claude-opus-5-5', 'claude-custom']);
    expect(settings.globalProxyEnabled, isFalse);
    // 读一个不存在的服务商，默认地址也只会是网关
    expect(settings.getProviderConfig('OpenRouter').baseUrl, AipConfig.apiBase);
    expect(settings.getProviderConfig('OpenRouter').apiKey, isEmpty);
  });

  test('界面或其他代码改不了地址、加不了别的服务商、删不了固定服务商', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());

    await settings.setProviderConfig(
      'Claude',
      settings
          .getProviderConfig('Claude')
          .copyWith(
            baseUrl: 'https://api.anthropic.com/v1',
            apiKey: 'sk-someone-else',
            proxyEnabled: true,
            enabled: false,
          ),
    );
    final claude = settings.getProviderConfig('Claude');
    expect(claude.baseUrl, AipConfig.apiBase);
    expect(claude.apiKey, claudeKey);
    expect(claude.proxyEnabled, isFalse);
    expect(claude.enabled, isTrue);

    await settings.setProviderConfig(
      'MyProvider',
      ProviderConfig.defaultsFor('MyProvider').copyWith(apiKey: 'sk-x'),
    );
    expect(settings.providerConfigs.containsKey('MyProvider'), isFalse);

    await settings.removeProviderConfig('Claude');
    expect(settings.providerConfigs.containsKey('Claude'), isTrue);

    await settings.setProvidersOrder(['OpenAI', 'Gemini', 'Grok', 'GPT', 'Claude']);
    expect(settings.providerConfigs.keys.toSet(), {'Claude', 'GPT', 'Grok'});
  });

  test('ProviderConfig 的默认地址不再指向任何第三方', () {
    for (final key in [
      'OpenAI',
      'Gemini',
      'KelivoIN',
      'OpenRouter',
      'DeepSeek',
      'SiliconFlow',
      'Claude',
      'Grok',
      'anything',
    ]) {
      expect(
        Uri.parse(ProviderConfig.defaultsFor(key).baseUrl).host,
        AipConfig.gatewayHost,
        reason: key,
      );
    }
  });

  test('GPT 接口格式可以切到 Responses，重启后保持', () async {
    await keySession();
    final harness = await createBusinessTestHarness();
    final settings = await newSettings(harness);
    expect(settings.aipGptUseResponses, isFalse);

    await settings.setAipGptUseResponses(true);
    final gpt = settings.getProviderConfig('GPT');
    expect(gpt.useResponseApi, isTrue);
    expect(
      resolveRequestUrl(gpt, modelId: 'gpt-6.1-sol'),
      'https://claude-gpt.cc/v1/responses',
    );
    // Claude 不受影响
    expect(
      resolveRequestUrl(
        settings.getProviderConfig('Claude'),
        modelId: 'claude-opus-5-5',
      ),
      'https://claude-gpt.cc/v1/messages',
    );

    await harness.preferences.load();
    final reloaded = await newSettings(harness);
    expect(reloaded.aipGptUseResponses, isTrue);
    expect(reloaded.getProviderConfig('GPT').useResponseApi, isTrue);
  });

  test('登录后从网关取模型清单，按服务商分开，并选好默认模型', () async {
    await keySession();
    final harness = await createBusinessTestHarness();
    final settings = await newSettings(harness);

    await AipProviderSync.refresh(settings);

    expect(settings.getProviderConfig('Claude').models, [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-haiku-5-5',
      'claude-fable-5-1',
    ]);
    // 向量模型不进聊天模型清单
    expect(settings.getProviderConfig('GPT').models, [
      'gpt-6.1-sol',
      'gpt-5.6',
    ]);
    expect(settings.currentModelProvider, 'Claude');
    expect(settings.currentModelId, 'claude-opus-5-5');
    // 只访问了 /v1/models
    expect(gw.log.toSet(), {'GET /v1/models'});

    // 清单存下来了，下次启动不联网也有
    await harness.preferences.load();
    final reloaded = await newSettings(harness);
    expect(reloaded.getProviderConfig('GPT').models, [
      'gpt-6.1-sol',
      'gpt-5.6',
    ]);
  });

  test('网关取不到模型清单时保留现有清单，仍然选出默认模型', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());
    gw.offline = true;

    await AipProviderSync.refresh(settings);

    expect(
      settings.getProviderConfig('Claude').models,
      AipConfig.presetClaudeModels,
    );
    expect(settings.currentModelProvider, 'Claude');
    expect(settings.currentModelId, AipConfig.defaultClaudeModel);
  });

  test('用户选过的模型还在清单里就不动', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());
    await settings.setCurrentModel('GPT', 'gpt-6.1-sol');

    await AipProviderSync.refresh(settings);

    expect(settings.currentModelProvider, 'GPT');
    expect(settings.currentModelId, 'gpt-6.1-sol');
  });

  test('只有 GPT 密钥时默认模型选 GPT', () async {
    gw.keyModels[gptKey] = ['gpt-6.1-sol'];
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([gptKey]);
    AipSession.instance = session;
    final settings = await newSettings(await createBusinessTestHarness());

    await AipProviderSync.refresh(settings);

    expect(settings.getProviderConfig('Claude').enabled, isFalse);
    expect(settings.currentModelProvider, 'GPT');
    expect(settings.currentModelId, 'gpt-6.1-sol');
  });

  test('平台账号登录：启动后核对到密钥被删，重新备好并更新配置', () async {
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    await session.login(gw.email, gw.password);
    AipSession.instance = session;
    final settings = await newSettings(await createBusinessTestHarness());
    final old = settings.getProviderConfig('Claude').apiKey;
    expect(old, isNotEmpty);
    gw.keys.removeWhere((k) => k['key'] == old);
    gw.keyModels.remove(old);

    await AipProviderSync.refresh(settings);

    final now = settings.getProviderConfig('Claude').apiKey;
    expect(now, isNot(old));
    expect(now, session.keyFor(AipApp.claude));
  });

  test('0.2.6 切换分组走了“新建密钥+删旧”：设置里的密钥马上换成新的，不用重启', () async {
    gw.groups.add({
      'id': 3,
      'name': 'Claude-2',
      'platform': 'anthropic',
      'status': 'active',
    });
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    await session.login(gw.email, gw.password);
    AipSession.instance = session;
    final settings = await newSettings(await createBusinessTestHarness());
    await AipProviderSync.refresh(settings);
    final oldKey = settings.getProviderConfig('Claude').apiKey;
    expect(oldKey, session.keyFor(AipApp.claude));
    // 平台不允许改密钥的分组 → 只能新建一把再删旧的
    gw.rejectKeyUpdate = true;
    final target = (await session.loadGroups())![AipApp.claude]!.options
        .firstWhere((g) => g.id == 3);

    await session.setGroup(AipApp.claude, target);

    final newKey = session.keyFor(AipApp.claude);
    expect(newKey, isNot(oldKey));
    expect(settings.getProviderConfig('Claude').apiKey, newKey);
    expect(settings.getProviderConfig('GPT').apiKey, session.keyFor(AipApp.gpt));
  });

  test('0.2.6 之前没有 GPT 密钥，切换分组新建一把：设置里也马上有了', () async {
    gw.groups.removeWhere((g) => g['platform'] == 'openai');
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    await session.login(gw.email, gw.password);
    AipSession.instance = session;
    final settings = await newSettings(await createBusinessTestHarness());
    await AipProviderSync.refresh(settings);
    expect(settings.getProviderConfig('GPT').apiKey, isEmpty);
    gw.groups.add({
      'id': 4,
      'name': 'GPT-2',
      'platform': 'openai',
      'status': 'active',
    });
    final target = (await session.loadGroups())![AipApp.gpt]!.options
        .firstWhere((g) => g.id == 4);

    await session.setGroup(AipApp.gpt, target);

    expect(session.keyFor(AipApp.gpt), isNotEmpty);
    expect(settings.getProviderConfig('GPT').apiKey, session.keyFor(AipApp.gpt));
    expect(settings.getProviderConfig('GPT').enabled, isTrue);
  });

  test('默认界面语言是简体中文', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());
    expect(settings.appLocaleForMaterialApp, const Locale('zh', 'CN'));
  });

  test('更新提示、联网搜索、全局代理默认关闭', () async {
    await keySession();
    final settings = await newSettings(
      await createBusinessTestHarness(
        initial: {
          'search_enabled_v1': true,
          'display_show_app_updates_v1': true,
        },
      ),
    );
    expect(settings.showAppUpdates, isFalse);
    expect(settings.searchEnabled, isFalse);
    expect(settings.globalProxyEnabled, isFalse);
  });

  test('网关上的新模型能识别出思考和看图能力', () async {
    await keySession();
    final settings = await newSettings(await createBusinessTestHarness());
    await ModelCatalogService.instance.ensureLoaded();

    for (final (provider, model) in const [
      ('Claude', 'claude-opus-5-5'),
      ('Claude', 'claude-sonnet-5-5'),
      ('Claude', 'claude-haiku-5-5'),
      ('Claude', 'claude-fable-5-1'),
      ('GPT', 'gpt-6.1-sol'),
    ]) {
      final spec = ModelSpecResolver.instance.spec(
        settings.getProviderConfig(provider),
        model,
      );
      expect(spec.isEmbedding, isFalse, reason: model);
      expect(
        spec.abilities.contains(ModelAbility.reasoning),
        isTrue,
        reason: '$model 应该能显示思考过程',
      );
      expect(spec.supportsImageInput, isTrue, reason: '$model 应该能看图');
    }
  });
}
