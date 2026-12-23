import 'package:Kelivo/aip/aip_pinned_models.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/model_spec.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/model_spec/model_spec_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claude = 'sk-claude-0123456789abcdef';
const _gpt = 'sk-openai-0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;

  Future<SettingsProvider> settingsWith({
    List<String> claude = const [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-haiku-5-5',
      'claude-fable-5-1',
      'claude-fable-5',
      'claude-opus-4-8',
    ],
    List<String> gpt = const ['gpt-6.1-sol', 'gpt-5.6'],
    BusinessTestHarness? harness,
  }) async {
    gw.keyModels[_claude] = claude;
    gw.keyModels[_gpt] = gpt;
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([
      if (claude.isNotEmpty) _claude,
      if (gpt.isNotEmpty) _gpt,
    ]);
    AipSession.instance = session;
    final s = SettingsProvider(
      (harness ?? await createBusinessTestHarness()).preferences,
    );
    await s.loaded;
    addTearDown(s.dispose);
    if (claude.isNotEmpty) await s.setAipModels('Claude', claude);
    if (gpt.isNotEmpty) await s.setAipModels('GPT', gpt);
    return s;
  }

  setUp(() {
    gw = FakeGateway();
    AipPinnedModels.platformPinned = null;
  });
  tearDown(() => AipPinnedModels.platformPinned = null);

  group('“常用”一组', () {
    test('默认：Opus 5.5、Sonnet 5.5、GPT 6.1 sol、Fable（取最新的一个），按这个顺序', () async {
      final s = await settingsWith();
      expect(s.pinnedModels.toList(), [
        'Claude::claude-opus-5-5',
        'Claude::claude-sonnet-5-5',
        'GPT::gpt-6.1-sol',
        'Claude::claude-fable-5-1',
      ]);
    });

    test('网关清单里没有的不显示；没有 5.1 时用 Fable 5', () async {
      final s = await settingsWith(
        claude: ['claude-opus-5-5', 'claude-fable-5', 'claude-haiku-5-5'],
        gpt: ['gpt-5.6'],
      );
      expect(s.pinnedModels.toList(), [
        'Claude::claude-opus-5-5',
        'Claude::claude-fable-5',
      ]);
    });

    test('只有 GPT 密钥时只显示 GPT 的主力模型', () async {
      final s = await settingsWith(claude: const []);
      expect(s.pinnedModels.toList(), ['GPT::gpt-6.1-sol']);
    });

    test('最近用过的跟在后面，最多 3 个，和常用的不重复', () async {
      final s = await settingsWith();
      await s.noteAipModelUsed('Claude', 'claude-opus-5-5'); // 已经是常用，不重复
      await s.noteAipModelUsed('Claude', 'claude-haiku-5-5');
      await s.noteAipModelUsed('GPT', 'gpt-5.6');
      await s.noteAipModelUsed('Claude', 'claude-opus-4-8');
      await s.noteAipModelUsed('Claude', 'claude-fable-5');
      expect(s.pinnedModels.toList(), [
        'Claude::claude-opus-5-5',
        'Claude::claude-sonnet-5-5',
        'GPT::gpt-6.1-sol',
        'Claude::claude-fable-5-1',
        // 最近的在前，只取 3 个
        'Claude::claude-fable-5',
        'Claude::claude-opus-4-8',
        'GPT::gpt-5.6',
      ]);
      // 最近用过的不算“常用”（面板上的心形不亮）
      expect(s.isModelPinned('Claude', 'claude-fable-5'), isFalse);
      expect(s.isModelPinned('Claude', 'claude-opus-5-5'), isTrue);
    });

    test('设为常用：排在主力模型后面、最近用过的前面', () async {
      final s = await settingsWith();
      await s.noteAipModelUsed('GPT', 'gpt-5.6');
      await s.togglePinModel('Claude', 'claude-haiku-5-5');
      expect(s.isModelPinned('Claude', 'claude-haiku-5-5'), isTrue);
      expect(s.pinnedModels.toList(), [
        'Claude::claude-opus-5-5',
        'Claude::claude-sonnet-5-5',
        'GPT::gpt-6.1-sol',
        'Claude::claude-fable-5-1',
        'Claude::claude-haiku-5-5',
        'GPT::gpt-5.6',
      ]);
    });

    test('取消常用：默认的主力模型也能去掉，再点一次回来', () async {
      final s = await settingsWith();
      await s.togglePinModel('Claude', 'claude-sonnet-5-5');
      expect(s.isModelPinned('Claude', 'claude-sonnet-5-5'), isFalse);
      expect(s.pinnedModels.contains('Claude::claude-sonnet-5-5'), isFalse);
      await s.togglePinModel('Claude', 'claude-sonnet-5-5');
      expect(s.pinnedModels.toList()[1], 'Claude::claude-sonnet-5-5');
    });

    test('用户的选择和最近用过的保存在本机，重启后还在', () async {
      final harness = await createBusinessTestHarness();
      final s = await settingsWith(harness: harness);
      await s.togglePinModel('Claude', 'claude-sonnet-5-5'); // 去掉一个默认的
      await s.togglePinModel('GPT', 'gpt-5.6'); // 加一个自己的
      await s.noteAipModelUsed('Claude', 'claude-haiku-5-5');
      final before = s.pinnedModels.toList();

      await harness.preferences.load();
      final again = SettingsProvider(harness.preferences);
      await again.loaded;
      addTearDown(again.dispose);
      expect(again.pinnedModels.toList(), before);
      expect(before, [
        'Claude::claude-opus-5-5',
        'GPT::gpt-6.1-sol',
        'Claude::claude-fable-5-1',
        'GPT::gpt-5.6',
        'Claude::claude-haiku-5-5',
      ]);
    });

    test('平台下发了名单就用平台的；用户取消的仍然优先', () async {
      final s = await settingsWith();
      AipPinnedModels.platformPinned = AipPinnedModels.parsePlatformList([
        'gpt-5.6',
        'claude-haiku-5-5',
        'not-on-gateway',
      ]);
      expect(s.pinnedModels.toList(), [
        'GPT::gpt-5.6',
        'Claude::claude-haiku-5-5',
      ]);
      await s.togglePinModel('GPT', 'gpt-5.6');
      expect(s.pinnedModels.toList(), ['Claude::claude-haiku-5-5']);
    });

    test('平台名单在这台手机上一个都用不了时退回默认名单', () async {
      final s = await settingsWith();
      AipPinnedModels.platformPinned = ['gemini-3-pro'];
      expect(s.pinnedModels.first, 'Claude::claude-opus-5-5');
    });

    test('平台名单的校验', () {
      expect(AipPinnedModels.parsePlatformList(null), isNull);
      expect(AipPinnedModels.parsePlatformList('x'), isNull);
      expect(AipPinnedModels.parsePlatformList(<Object>[]), isNull);
      expect(
        AipPinnedModels.parsePlatformList([
          'claude-opus-5-5',
          42,
          'claude-opus-5-5',
          'has space',
          'sk-abcdefghijklmnopqrstuvwxyz',
          ' gpt-6.1-sol ',
        ]),
        ['claude-opus-5-5', 'gpt-6.1-sol'],
      );
      expect(
        AipPinnedModels.parsePlatformList([for (var i = 0; i < 30; i++) 'm$i']),
        hasLength(12),
      );
    });
  });

  group('友好名称', () {
    test('Claude 和 GPT 的命名规则', () {
      const cases = {
        'claude-opus-5-5': 'Claude Opus 5.5',
        'claude-sonnet-5-5': 'Claude Sonnet 5.5',
        'claude-haiku-5-5': 'Claude Haiku 5.5',
        'claude-fable-5-1': 'Claude Fable 5.1',
        'claude-fable-5': 'Claude Fable 5',
        'claude-opus-5': 'Claude Opus 5',
        'claude-opus-4-8': 'Claude Opus 4.8',
        'claude-sonnet-4-5-20250929': 'Claude Sonnet 4.5',
        'claude-haiku-4-5-20251001': 'Claude Haiku 4.5',
        'claude-opus-4-5-20251101': 'Claude Opus 4.5',
        'gpt-6.1-sol': 'GPT 6.1 sol',
        'gpt-5.6': 'GPT 5.6',
        'gpt-5.3-codex': 'GPT 5.3 Codex',
        'gpt-5-mini': 'GPT 5 mini',
        'gpt-4o': 'GPT 4o',
        // 0.2.14：GPT 生图模型和 Mythos 的友好名称
        'gpt-image-2': 'GPT Image 2',
        'gpt-image-1': 'GPT Image 1',
        'gpt-image-1-mini': 'GPT Image 1 mini',
        'gpt-image-1.5': 'GPT Image 1.5',
        'chatgpt-image-latest': 'ChatGPT Image latest',
        'dall-e-3': 'DALL-E 3',
        'claude-mythos-1': 'Claude Mythos 1',
        'claude-mythos-1-0': 'Claude Mythos 1.0',
        // 0.2.14：Grok 的生图 / 生视频模型
        'grok-imagine-image': 'Grok Imagine Image',
        'grok-imagine-image-2.0': 'Grok Imagine Image 2.0',
        'grok-imagine-image-quality': 'Grok Imagine Image quality',
        'xai/grok-imagine-image': 'Grok Imagine Image',
        'grok-imagine-video': 'Grok Imagine Video',
        'grok-imagine-video-1.5': 'Grok Imagine Video 1.5',
        'claude-opus-5-6': 'Claude Opus 5.6',
        // 平台返回别的写法（点号分隔版本 / 带日期 / 带服务商前缀）也能认
        'claude-opus-5.6': 'Claude Opus 5.6',
        'claude-opus-5-6-20260101': 'Claude Opus 5.6',
        'anthropic/claude-opus-5-6': 'Claude Opus 5.6',
        'openai/gpt-image-2': 'GPT Image 2',
        'o3': 'o3',
        'some-other-model': 'some-other-model',
      };
      cases.forEach((id, name) {
        expect(aipModelDisplayName(id), name, reason: id);
      });
    });

    test('界面上用的模型名称就是友好名称，能力识别不受影响', () async {
      final s = await settingsWith();
      final resolver = ModelSpecResolver.instance;
      final opus = resolver.spec(
        s.getProviderConfig('Claude'),
        'claude-opus-5-5',
      );
      expect(opus.displayName, 'Claude Opus 5.5');
      expect(opus.supportsImageInput, isTrue);
      expect(opus.abilities.contains(ModelAbility.reasoning), isTrue);
      expect(
        resolver.spec(s.getProviderConfig('GPT'), 'gpt-6.1-sol').displayName,
        'GPT 6.1 sol',
      );
      // 预置清单（取不到网关清单时）也有友好名称
      expect(
        resolver
            .spec(s.getProviderConfig('Claude'), 'claude-haiku-5-5')
            .displayName,
        'Claude Haiku 5.5',
      );
    });
  });
}
