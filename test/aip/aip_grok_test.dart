// 0.2.12：第三个服务商 Grok（xAI）。
// 分组 platform = grok；模型列表从 Grok 专用密钥 GET /v1/models 取，取不到用预置清单；
// 请求走 OpenAI 兼容的 /v1/chat/completions 流式（和 GPT 同一套，可复用）。
import 'dart:convert';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_compare.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_model_categories.dart';
import 'package:Kelivo/aip/aip_pinned_models.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/model_catalog/model_catalog_service.dart';
import 'package:Kelivo/core/services/model_spec/model_spec_resolver.dart';
import 'package:Kelivo/core/utils/provider_url.dart';
import 'package:Kelivo/features/model/widgets/model_select_sheet.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/theme/palettes.dart';
import 'package:Kelivo/theme/theme_factory.dart';
import 'package:Kelivo/utils/brand_assets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _gptKey = 'sk-openai-0123456789abcdef';
const _grokKey = 'sk-grok-0123456789abcdef';

const _grokModels = [
  'grok-4.7',
  'grok-4.6',
  'grok-4.5',
  'grok-4.3',
  'grok-build-0.1',
  'grok-composer-2.5-fast',
];

GatewayGroup _group(int id, String name, String platform, {String status = 'active'}) =>
    GatewayGroup(id: id, name: name, platform: platform, status: status);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;

  setUp(() {
    gw = FakeGateway();
    AipPinnedModels.platformPinned = null;
  });
  tearDown(() => AipPinnedModels.platformPinned = null);

  AipSession newSession({String model = 'Xiaomi 23049PCD8C'}) => AipSession(
    store: MemoryAipSecureStore(),
    api: GatewayApi(client: gw.client()),
    deviceModel: () async => model,
  );

  Future<SettingsProvider> newSettings([BusinessTestHarness? harness]) async {
    final settings = SettingsProvider(
      (harness ?? await createBusinessTestHarness()).preferences,
    );
    await settings.loaded;
    addTearDown(settings.dispose);
    return settings;
  }

  group('服务商与模型归属', () {
    test('第三个服务商 Grok：键名、名称、模型 ID 识别', () {
      expect(AipApp.grok.providerKey, 'Grok');
      expect(AipApp.grok.label, 'Grok');
      expect(AipConfig.providerKeys, ['Claude', 'GPT', 'Grok']);
      expect(AipConfig.isOurProvider('Grok'), isTrue);
      expect(aipAppForProviderKey('Claude'), AipApp.claude);
      expect(aipAppForProviderKey('GPT'), AipApp.gpt);
      expect(aipAppForProviderKey('Grok'), AipApp.grok);
      expect(aipAppForProviderKey('OpenRouter'), isNull);

      expect(isGrokModelId('grok-4.7'), isTrue);
      expect(isGrokModelId('grok-4.6'), isTrue);
      expect(isGrokModelId('grok-build-0.1'), isTrue);
      expect(isGrokModelId('grok-composer-2.5-fast'), isTrue);
      expect(isGrokModelId('GROK-4.5'), isTrue);
      expect(isGrokModelId('grok'), isTrue);
      // 不是 Grok 的不算
      expect(isGrokModelId('grokking'), isFalse);
      expect(isGrokModelId('xai-grok-4.7'), isFalse);
      expect(isGrokModelId('gpt-6.1-sol'), isFalse);
      expect(isGrokModelId('claude-opus-5-5'), isFalse);
    });

    test('密钥模型清单按服务商分开：Grok 只拿 grok-*，GPT 不再拿 Grok，非聊天模型都去掉', () {
      final ids = [
        'claude-opus-5-5',
        'gpt-6.1-sol',
        'o3',
        'grok-4.7',
        'grok-build-0.1',
        'grok-embedding-1',
        'text-embedding-3-small',
      ];
      expect(AipProviderSync.modelsFor(AipApp.claude, ids), ['claude-opus-5-5']);
      expect(AipProviderSync.modelsFor(AipApp.gpt, ids), ['gpt-6.1-sol', 'o3']);
      expect(AipProviderSync.modelsFor(AipApp.grok, ids), [
        'grok-4.7',
        'grok-build-0.1',
      ]);
    });
  });

  group('分组规则（platform = grok）', () {
    test('Grok 只认 platform = grok 的启用分组，互不借用', () {
      final groups = [
        _group(1, 'Claude-1', 'anthropic'),
        _group(2, 'GPT-1', 'openai'),
        _group(10, 'Grok-1', 'grok'),
        _group(11, 'Grok-停用', 'grok', status: 'inactive'),
        _group(12, 'Gemini', 'gemini'),
      ];
      expect(eligibleGroups(groups, AipApp.grok).map((g) => g.id), [10]);
      expect(eligibleGroups(groups, AipApp.claude).map((g) => g.id), [1]);
      expect(eligibleGroups(groups, AipApp.gpt).map((g) => g.id), [2]);
    });

    test('多个 Grok 分组时按名称猜（grok / xai），猜不到用第一个', () {
      final a = _group(20, '备用线路', 'grok');
      final b = _group(21, 'Grok-2', 'grok');
      final c = _group(22, 'xAI 高速', 'grok');
      expect(pickGroup([a, b, c], AipApp.grok)!.id, 21);
      expect(pickGroup([a, c], AipApp.grok)!.id, 22);
      expect(pickGroup([a, _group(23, '另一条', 'grok')], AipApp.grok)!.id, 20);
      expect(pickGroup([_group(1, 'Claude-1', 'anthropic')], AipApp.grok), isNull);
    });

    test('平台账号登录：有 Grok 分组时多备一把 Grok 专用密钥', () async {
      gw.addGrokGroup();
      final s = newSession();
      await s.login(gw.email, gw.password);

      expect(gw.keys.map((k) => k['name']), [
        'AI Pilot · 手机 · Claude · Xiaomi 23049PCD8C',
        'AI Pilot · 手机 · GPT · Xiaomi 23049PCD8C',
        'AI Pilot · 手机 · Grok · Xiaomi 23049PCD8C',
      ]);
      expect(gw.keys[2]['group_id'], 10);
      expect(s.keyFor(AipApp.grok), gw.keys[2]['key']);
      expect(s.data!.keyIds[AipApp.grok], gw.keys[2]['id']);
      expect(s.data!.groupIds[AipApp.grok], 10);
      final saved = jsonDecode(jsonEncode(s.data!.toJson())) as Map;
      expect((saved['keys'] as Map)['grok'], gw.keys[2]['key']);
    });

    test('平台账号没有 Grok 分组：不建 Grok 密钥，Claude、GPT 照旧', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      expect(s.keyFor(AipApp.claude), isNotEmpty);
      expect(s.keyFor(AipApp.gpt), isNotEmpty);
      expect(s.keyFor(AipApp.grok), isEmpty);
      expect(gw.keys, hasLength(2));
    });

    test('已有同名 Grok 专用密钥就复用，不重复建', () async {
      gw.addGrokGroup();
      final grok = gw.addKey('AI Pilot · 手机 · Grok · Pixel 9', 10);
      final s = newSession(model: 'Pixel 9');
      await s.login(gw.email, gw.password);
      expect(s.keyFor(AipApp.grok), grok);
      expect(gw.count('POST /api/v1/keys'), 2); // 只新建 Claude、GPT
    });

    test('可选分组与切换：Grok 只能换到别的 grok 分组，换不了别家的', () async {
      gw.addGrokGroup();
      gw.groups.add({
        'id': 13,
        'name': 'Grok-2',
        'platform': 'grok',
        'status': 'active',
      });
      final s = newSession();
      await s.login(gw.email, gw.password);
      final key = s.keyFor(AipApp.grok);
      final keyId = s.data!.keyIds[AipApp.grok]!;

      final v = (await s.loadGroups())!;
      expect(v[AipApp.grok]!.options.map((g) => g.id), [10, 13]);
      expect(v[AipApp.grok]!.current!.name, 'Grok-1');

      await s.setGroup(
        AipApp.grok,
        v[AipApp.grok]!.options.firstWhere((g) => g.id == 13),
      );
      expect(gw.count('PUT /api/v1/keys/$keyId'), 1);
      expect(gw.keys.firstWhere((k) => k['id'] == keyId)['group_id'], 13);
      expect(s.keyFor(AipApp.grok), key);
      expect(s.data!.groupIds[AipApp.grok], 13);
      // Claude、GPT 不受影响
      expect(s.data!.groupIds[AipApp.claude], 1);
      expect(s.data!.groupIds[AipApp.gpt], 2);

      // 别的平台的分组不能给 Grok 用；Grok 分组也不能给别的应用用
      await expectLater(
        s.setGroup(AipApp.grok, _group(1, 'Claude-1', 'anthropic')),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'BAD_GROUP')),
      );
      await expectLater(
        s.setGroup(AipApp.claude, _group(13, 'Grok-2', 'grok')),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'BAD_GROUP')),
      );
      // 启动后核对密钥：留在新分组，不新建
      expect(await s.recheckKeys(), isFalse);
      expect(gw.keys.firstWhere((k) => k['id'] == keyId)['group_id'], 13);
      expect(s.keyFor(AipApp.grok), key);
    });
  });

  group('API 密钥登录', () {
    test('Grok 分组的密钥：只有 Grok 可用', () async {
      gw.keyModels[_grokKey] = _grokModels;
      final s = newSession();
      await s.loginWithKeys([_grokKey]);

      expect(s.keyFor(AipApp.grok), _grokKey);
      expect(s.keyFor(AipApp.claude), isEmpty);
      expect(s.keyFor(AipApp.gpt), isEmpty);
      expect(s.isLoggedIn, isTrue);
      expect(s.displayName, 'API 密钥 …cdef');
      expect(s.scopeId, startsWith('k'));
    });

    test('一把密钥同时列出 Claude 和 Grok 模型时两边都能用', () async {
      const both = 'sk-both-0123456789abcdef';
      gw.keyModels[both] = ['claude-opus-5-5', 'grok-4.7'];
      final s = newSession();
      await s.loginWithKeys([both]);
      expect(s.keyFor(AipApp.claude), both);
      expect(s.keyFor(AipApp.grok), both);
      expect(s.keyFor(AipApp.gpt), isEmpty);
    });

    test('三把密钥：Claude、GPT、Grok 各一把', () async {
      gw.keyModels[_claudeKey] = ['claude-opus-5-5'];
      gw.keyModels[_gptKey] = ['gpt-6.1-sol'];
      gw.keyModels[_grokKey] = ['grok-4.7'];
      final s = newSession();
      await s.loginWithKeys([_claudeKey, _gptKey, _grokKey]);
      expect(s.keyFor(AipApp.claude), _claudeKey);
      expect(s.keyFor(AipApp.gpt), _gptKey);
      expect(s.keyFor(AipApp.grok), _grokKey);
    });

    test('分组不支持 Claude、GPT、Grok 时说明里提到 Grok', () async {
      gw.keyModels['sk-gemini-0123456789abcdef'] = ['gemini-3-pro'];
      final s = newSession();
      await expectLater(
        s.loginWithKeys(['sk-gemini-0123456789abcdef']),
        throwsA(
          isA<ApiError>()
              .having((e) => e.code, 'code', 'NO_APPS')
              .having((e) => e.message, 'message', contains('Grok')),
        ),
      );
    });
  });

  group('设置与请求（OpenAI 兼容 /v1/chat/completions）', () {
    Future<AipSession> threeKeySession() async {
      gw.keyModels[_claudeKey] = ['claude-opus-5-5', 'claude-sonnet-5-5'];
      gw.keyModels[_gptKey] = ['gpt-6.1-sol', 'gpt-5.6', 'text-embedding-3-small'];
      gw.keyModels[_grokKey] = [
        ..._grokModels,
        'grok-embedding-1',
      ];
      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_claudeKey, _gptKey, _grokKey]);
      AipSession.instance = session;
      return session;
    }

    test('Grok 服务商：地址是网关，走 OpenAI 兼容格式，密钥取 Grok 专用密钥', () async {
      await threeKeySession();
      final settings = await newSettings();

      expect(settings.providerConfigs.keys, ['Claude', 'GPT', 'Grok']);
      final grok = settings.getProviderConfig('Grok');
      expect(grok.enabled, isTrue);
      expect(grok.apiKey, _grokKey);
      expect(grok.baseUrl, AipConfig.apiBase);
      expect(grok.providerType, ProviderKind.openai);
      expect(grok.chatPath, '/chat/completions');
      expect(grok.useResponseApi, isFalse);
      expect(grok.proxyEnabled, isFalse);
      expect(grok.multiKeyEnabled, isFalse);
      expect(
        resolveRequestUrl(grok, modelId: 'grok-4.7'),
        'https://claude-gpt.cc/v1/chat/completions',
      );
      // 取不到清单时用预置清单
      expect(grok.models, AipConfig.presetGrokModels);
      expect(grok.models, containsAll(_grokModels));
    });

    test('GPT 切到 Responses 不影响 Grok（Grok 固定 Chat Completions）', () async {
      await threeKeySession();
      final settings = await newSettings();
      await settings.setAipGptUseResponses(true);

      final gpt = settings.getProviderConfig('GPT');
      final grok = settings.getProviderConfig('Grok');
      expect(gpt.useResponseApi, isTrue);
      expect(
        resolveRequestUrl(gpt, modelId: 'gpt-6.1-sol'),
        'https://claude-gpt.cc/v1/responses',
      );
      expect(grok.useResponseApi, isFalse);
      expect(
        resolveRequestUrl(grok, modelId: 'grok-4.7'),
        'https://claude-gpt.cc/v1/chat/completions',
      );
    });

    test('刷新模型列表：用 Grok 专用密钥 GET /v1/models，只留 grok 聊天模型', () async {
      await threeKeySession();
      final harness = await createBusinessTestHarness();
      final settings = await newSettings(harness);
      gw.log.clear();
      gw.requests.clear();

      await AipProviderSync.refresh(settings);

      expect(settings.getProviderConfig('Claude').models, [
        'claude-opus-5-5',
        'claude-sonnet-5-5',
      ]);
      expect(settings.getProviderConfig('GPT').models, [
        'gpt-6.1-sol',
        'gpt-5.6',
      ]);
      expect(settings.getProviderConfig('Grok').models, _grokModels);
      // 每把密钥各查一次 /v1/models，用的是各自的专用密钥
      expect(gw.log.toSet(), {'GET /v1/models'});
      expect(gw.log.length, 3);
      expect(
        gw.requests
            .map((r) => r.headers['authorization'])
            .whereType<String>()
            .toSet(),
        {
          'Bearer $_claudeKey',
          'Bearer $_gptKey',
          'Bearer $_grokKey',
        },
      );
      // 默认模型仍按 Claude → GPT → Grok 的顺序
      expect(settings.currentModelProvider, 'Claude');

      // 清单存下来了，重启后还在
      await harness.preferences.load();
      final reloaded = await newSettings(harness);
      expect(reloaded.getProviderConfig('Grok').models, _grokModels);
    });

    test('只有 Grok 密钥时：Grok 可用，默认模型选 grok-4.7', () async {
      gw.keyModels[_grokKey] = _grokModels;
      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_grokKey]);
      AipSession.instance = session;
      final settings = await newSettings();

      await AipProviderSync.refresh(settings);

      expect(settings.getProviderConfig('Claude').enabled, isFalse);
      expect(settings.getProviderConfig('GPT').enabled, isFalse);
      expect(settings.getProviderConfig('Grok').enabled, isTrue);
      expect(settings.currentModelProvider, 'Grok');
      expect(settings.currentModelId, AipConfig.defaultGrokModel);
      expect(settings.currentModelId, 'grok-4.7');
    });

    test('断网时 Grok 用预置清单，仍能选出默认模型', () async {
      gw.keyModels[_grokKey] = _grokModels;
      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_grokKey]);
      AipSession.instance = session;
      final settings = await newSettings();
      gw.offline = true;

      await AipProviderSync.refresh(settings);

      expect(settings.getProviderConfig('Grok').models, AipConfig.presetGrokModels);
      expect(settings.currentModelProvider, 'Grok');
      expect(settings.currentModelId, 'grok-4.7');
    });

    test('界面上的名字：Grok 4.7 / Grok Build 0.1 / Grok Composer 2.5 fast', () async {
      await threeKeySession();
      final settings = await newSettings();
      await settings.setAipModels('Grok', _grokModels);
      await ModelCatalogService.instance.ensureLoaded();
      final resolver = ModelSpecResolver.instance;
      final cfg = settings.getProviderConfig('Grok');
      expect(resolver.spec(cfg, 'grok-4.7').displayName, 'Grok 4.7');
      expect(resolver.spec(cfg, 'grok-build-0.1').displayName, 'Grok Build 0.1');
      expect(
        resolver.spec(cfg, 'grok-composer-2.5-fast').displayName,
        'Grok Composer 2.5 fast',
      );
    });

    test('图标：Grok 的模型和服务商都用 grok.svg', () {
      expect(BrandAssets.assetForName('grok-4.7'), 'assets/icons/grok.svg');
      expect(BrandAssets.assetForName('grok-build-0.1'), 'assets/icons/grok.svg');
      expect(BrandAssets.assetForName('Grok'), 'assets/icons/grok.svg');
    });
  });

  group('分类、常用、对比、语音', () {
    test('模型分类：grok- 归 Grok；认不出前缀时看服务商', () {
      expect(AipModelCategories.of('Grok', 'grok-4.7').id, 'grok');
      expect(AipModelCategories.of('别家', 'grok-4.7').id, 'grok');
      expect(AipModelCategories.of('Grok', 'some-model').id, 'grok');
      expect(AipModelCategories.of('Claude', 'grok-4.7').id, 'grok');
      expect(AipModelCategories.grok.label, 'Grok');
      expect(AipModelCategories.grok.matchesId('grokk'), isFalse);
      // 分类顺序：Claude、GPT、Grok
      expect(
        AipModelCategories.present([
          (providerKey: 'Grok', modelId: 'grok-4.7'),
          (providerKey: 'GPT', modelId: 'gpt-6.1-sol'),
          (providerKey: 'Claude', modelId: 'claude-opus-5-5'),
        ]).map((c) => c.label),
        ['Claude', 'GPT', 'Grok'],
      );
    });

    test('Grok 的系列分组与短名字', () {
      String fam(String id) => AipModelCategories.family(AipModelCategories.grok, id);
      expect(fam('grok-4.7'), 'Grok 4');
      expect(fam('grok-4.6'), 'Grok 4');
      expect(fam('grok-4.3'), 'Grok 4');
      expect(fam('grok-build-0.1'), 'Grok Build');
      expect(fam('grok-composer-2.5-fast'), 'Grok Composer');
      expect(
        AipModelCategories.shortName(AipModelCategories.grok, 'Grok 4.7'),
        '4.7',
      );
    });

    test('友好名称', () {
      const cases = {
        'grok-4.7': 'Grok 4.7',
        'grok-4.6': 'Grok 4.6',
        'grok-4.5': 'Grok 4.5',
        'grok-4.3': 'Grok 4.3',
        'grok-build-0.1': 'Grok Build 0.1',
        'grok-composer-2.5-fast': 'Grok Composer 2.5 fast',
        'GROK-4.7': 'Grok 4.7',
        'grok': 'grok',
      };
      cases.forEach((id, name) {
        expect(aipModelDisplayName(id), name, reason: id);
      });
      expect(AipPinnedModels.providerOf('grok-4.7'), 'Grok');
      expect(AipPinnedModels.providerOf('grok-build-0.1'), 'Grok');
      expect(AipPinnedModels.providerOf('gpt-6.1-sol'), 'GPT');
      expect(AipPinnedModels.providerOf('claude-opus-5-5'), 'Claude');
    });

    test('“常用”默认名单里有 Grok 4.7（清单里有才显示）', () {
      final withGrok = AipPinnedModels.defaultKeys({
        'Claude': ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-fable-5-1'],
        'GPT': ['gpt-6.1-sol'],
        'Grok': ['grok-4.7'],
      });
      expect(withGrok, [
        'Claude::claude-opus-5-5',
        'Claude::claude-sonnet-5-5',
        'GPT::gpt-6.1-sol',
        'Grok::grok-4.7',
        'Claude::claude-fable-5-1',
      ]);
      final noGrok = AipPinnedModels.defaultKeys({
        'Claude': ['claude-opus-5-5'],
        'GPT': ['gpt-6.1-sol'],
      });
      expect(noGrok, ['Claude::claude-opus-5-5', 'GPT::gpt-6.1-sol']);
    });

    test('对比：Grok 有自己的强调色；当前是 Grok 时默认配 Claude，没有 GPT 时 Claude 配 Grok', () {
      const grok = (providerKey: 'Grok', modelId: 'grok-4.7');
      const claude = (providerKey: 'Claude', modelId: 'claude-opus-5-5');
      const gpt = (providerKey: 'GPT', modelId: 'gpt-6.1-sol');
      final fallback = const Color(0xFF123456);
      final grokLight = AipCompare.accent(grok, brightness: Brightness.light, fallback: fallback);
      final grokDark = AipCompare.accent(grok, brightness: Brightness.dark, fallback: fallback);
      expect(grokLight, isNot(fallback));
      expect(grokDark, isNot(fallback));
      expect(grokLight, isNot(AipCompare.accent(claude, brightness: Brightness.light, fallback: fallback)));
      expect(grokLight, isNot(AipCompare.accent(gpt, brightness: Brightness.light, fallback: fallback)));

      expect(
        AipCompare.suggestPartner(
          current: grok,
          available: const [claude, gpt, grok],
        ),
        claude,
      );
      expect(
        AipCompare.suggestPartner(
          current: claude,
          available: const [claude, grok],
        ),
        grok,
      );
      expect(
        AipCompare.suggestPartner(
          current: claude,
          available: const [claude, gpt, grok],
        ),
        gpt,
      );
    });

    test('语音输入凭证：没有 Claude、GPT 密钥时用 Grok 密钥', () async {
      gw.keyModels[_grokKey] = _grokModels;
      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_grokKey]);
      AipSession.instance = session;
      final prev = AipAsrSession.debugCredential;
      AipAsrSession.debugCredential = null;
      addTearDown(() => AipAsrSession.debugCredential = prev);
      expect(AipAsrSession.credential(), _grokKey);
    });
  });

  group('模型面板（界面）', () {
    testWidgets('分类里多出 Grok：点 Grok 标签列出 Grok 型号，点一下选中', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      gw.keyModels[_claudeKey] = ['claude-opus-5-5'];
      gw.keyModels[_gptKey] = ['gpt-6.1-sol'];
      gw.keyModels[_grokKey] = _grokModels;
      late SettingsProvider settings;
      await tester.runAsync(() async {
        final session = AipSession(
          store: MemoryAipSecureStore(),
          api: GatewayApi(client: gw.client()),
        );
        await session.loginWithKeys([_claudeKey, _gptKey, _grokKey]);
        AipSession.instance = session;
        settings = SettingsProvider(
          (await createBusinessTestHarness()).preferences,
        );
        await settings.loaded;
        await settings.setAipModels('Claude', ['claude-opus-5-5']);
        await settings.setAipModels('GPT', ['gpt-6.1-sol']);
        await settings.setAipModels('Grok', _grokModels);
        await settings.setCurrentModel('Claude', 'claude-opus-5-5');
      });
      addTearDown(settings.dispose);

      final picked = <ModelSelection?>[];
      final palette = ThemePalettes.defaultPalette;
      await tester.pumpWidget(
        MultiProvider(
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
                    onPressed: () async {
                      picked.add(
                        await showModelSelector(
                          context,
                          initialProviderKey: 'Claude',
                          initialModelId: 'claude-opus-5-5',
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
      );

      Future<void> settle() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
      }

      await tester.tap(find.byKey(const ValueKey('open')));
      await settle();

      // 三个分类标签都在
      expect(find.byKey(const ValueKey('aip-category-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-category-gpt')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-category-grok')), findsOneWidget);

      // “常用”里有 Grok 4.7（短名字 4.7）
      final quickGrok = find.byKey(const ValueKey('aip-quick-Grok::grok-4.7'));
      expect(quickGrok, findsOneWidget);
      expect(
        find.descendant(of: quickGrok, matching: find.text('4.7')),
        findsOneWidget,
      );

      // 切到 Grok 分类
      await tester.ensureVisible(find.byKey(const ValueKey('aip-category-grok')));
      await settle();
      await tester.tap(find.byKey(const ValueKey('aip-category-grok')));
      await settle();
      expect(
        find.byKey(const ValueKey('aip-model-Grok::grok-4.7')),
        findsOneWidget,
      );
      expect(find.text('Grok 4.7'), findsOneWidget);
      // 超过 5 个型号按系列分组：Grok 4 默认展开，Build / Composer 折叠
      expect(find.text('Grok Build 0.1'), findsNothing);
      expect(find.text('Grok Composer 2.5 fast'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('aip-family-grok-Grok Build')),
      );
      await settle();
      expect(find.text('Grok Build 0.1'), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-model-Grok::grok-build-0.1')), findsOneWidget);
      expect(find.textContaining('grok-4.7'), findsNothing);

      // 点 Grok 4.7：选中并关闭面板
      await tester.ensureVisible(
        find.byKey(const ValueKey('aip-model-Grok::grok-4.7')),
      );
      await settle();
      await tester.tap(find.byKey(const ValueKey('aip-model-Grok::grok-4.7')));
      await settle();
      expect(picked, hasLength(1));
      expect(picked.single!.providerKey, 'Grok');
      expect(picked.single!.modelId, 'grok-4.7');
    });
  });
}
