// AI Pilot（0.2.9）：内置生图工具 image_gen 的单元测试。
// 覆盖：有 / 没有 GPT 分组时的声明；模型、画质、画幅、张数参数；参考图解析（用户发的图、之前画成的图）；
// 调生图接口的参数；成功结果（给模型的文字 + 图片 + 元数据）；各种失败的说明。
import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_friendly_error.dart';
import 'package:Kelivo/aip/aip_image_gen.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/openai_images.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/network/provider_http_exception.dart';
import 'package:Kelivo/utils/mcp_structured_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _gptKey = 'sk-openai-0123456789abcdef';
const _grokKey = 'sk-grok-0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;

  setUp(() {
    gw = FakeGateway();
  });

  Future<SettingsProvider> makeSettings({
    bool withGpt = true,
    List<String> grokModels = const [],
  }) async {
    if (grokModels.isNotEmpty) gw.addGrokGroup();
    gw.keyModels[_claudeKey] = ['claude-opus-5-5'];
    gw.keyModels[_gptKey] = ['gpt-6.1-sol'];
    if (grokModels.isNotEmpty) gw.keyModels[_grokKey] = grokModels;
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([
      _claudeKey,
      if (withGpt) _gptKey,
      if (grokModels.isNotEmpty) _grokKey,
    ]);
    AipSession.instance = session;
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    return settings;
  }

  ProviderConfig gptWith(List<String> models) => ProviderConfig.defaultsFor(
    AipConfig.gptProviderKey,
  ).copyWith(apiKey: _gptKey, enabled: true, models: models);

  ProviderConfig grokWith(List<String> models) => ProviderConfig.defaultsFor(
    AipConfig.grokProviderKey,
  ).copyWith(apiKey: _grokKey, enabled: true, models: models);

  ChatMessage userMsg(List<MessagePart> parts) => ChatMessage(
    role: 'user',
    parts: parts,
    conversationId: 'c1',
  );

  ChatMessage drawMsg(String id, List<String> uris) => ChatMessage(
    role: 'assistant',
    parts: [
      ToolCallPart(
        jsonEncode({
          'id': id,
          'name': 'image_gen',
          'arguments': '{"prompt":"猫"}',
          'content': '已生成',
          'metadata': {kMcpResultMetadataKey: mcpResultMetadata(uris)},
        }),
      ),
    ],
    conversationId: 'c1',
  );

  group('声明与参数', () {
    test('有 GPT 分组才声明 image_gen；没有 GPT 密钥就不声明', () async {
      final withGpt = await makeSettings();
      final def = AipImageGen.toolDefinitionFor(withGpt);
      expect(def, isNotNull);
      final fn = (def!['function'] as Map).cast<String, dynamic>();
      expect(fn['name'], 'image_gen');
      final params = fn['parameters'] as Map;
      expect(params['required'], ['prompt']);
      final props = params['properties'] as Map;
      expect((props['aspect_ratio'] as Map)['enum'], AipImageGen.ratios);
      expect(
        (props['quality'] as Map)['enum'],
        ['auto', 'low', 'medium', 'high'],
      );
      expect((props['n'] as Map)['minimum'], 1);
      expect((props['n'] as Map)['maximum'], 4);
      expect((props['refs'] as Map)['type'], 'array');

      final noGpt = await makeSettings(withGpt: false);
      expect(AipImageGen.gptConfig(noGpt), isNull);
      expect(AipImageGen.toolDefinitionFor(noGpt), isNull);
    });

    test('生图模型默认偏好和桌面版一致：gpt-image-2.6-sunburst → gpt-image-2 → 第一个，没有就用默认', () {
      expect(
        AipImageGen.modelFor(
          gptWith(['gpt-6.1-sol', 'gpt-image-2', 'gpt-image-2.6-sunburst']),
        ),
        'gpt-image-2.6-sunburst',
      );
      expect(
        AipImageGen.modelFor(
          gptWith(['gpt-image-2', 'gpt-image-2.6-sunburst']),
        ),
        'gpt-image-2.6-sunburst',
      );
      expect(
        AipImageGen.modelFor(
          gptWith(['gpt-image-1', 'gpt-image-2', 'gpt-image-2.6']),
        ),
        'gpt-image-2',
      );
      // 清单里还有别的 2.6 但没有 2.6-sunburst / 2 时，取第一个生图模型
      expect(
        AipImageGen.modelFor(gptWith(['gpt-6.1-sol', 'gpt-image-2.6'])),
        'gpt-image-2.6',
      );
      expect(
        AipImageGen.modelFor(gptWith(['gpt-6.1-sol', 'dall-e-3', 'gpt-image-1'])),
        'dall-e-3',
      );
      expect(AipImageGen.modelFor(gptWith(['gpt-6.1-sol'])), 'gpt-image-2');
    });

    test('可选生图模型：GPT 的 gpt-image-* / dall-e-* 在前，Grok 的 grok-imagine-image* 在后；聊天和视频模型不列', () async {
      final settings = await makeSettings(grokModels: ['grok-imagine-image']);
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-6.1-sol', 'gpt-image-2', 'gpt-image-2.6-sunburst', 'dall-e-3']),
      );
      await settings.setProviderConfig(
        'Grok',
        grokWith([
          'grok-4.1',
          'grok-imagine-video',
          'grok-imagine-image',
          'grok-imagine-image-2.0',
        ]),
      );
      expect(AipImageGen.availableModels(settings), [
        'gpt-image-2',
        'gpt-image-2.6-sunburst',
        'dall-e-3',
        'grok-imagine-image',
        'grok-imagine-image-2.0',
      ]);
    });

    test('resolveModel：用户选的模型在清单里就用它；没选或不在清单就按默认偏好回退', () async {
      final settings = await makeSettings(grokModels: ['grok-imagine-image']);
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-image-2', 'gpt-image-2.6-sunburst']),
      );
      await settings.setProviderConfig(
        'Grok',
        grokWith(['grok-imagine-image']),
      );
      expect(AipImageGen.resolveModel(settings), 'gpt-image-2.6-sunburst');

      await settings.setAipImageModel('grok-imagine-image');
      expect(AipImageGen.resolveModel(settings), 'grok-imagine-image');

      // 选的模型不在清单里：回退到默认偏好顺序
      await settings.setAipImageModel('gpt-image-1.5');
      expect(AipImageGen.resolveModel(settings), 'gpt-image-2.6-sunburst');

      // 清单里有 1.5 和 2（没有 sunburst）：选了就用，没选回退到 2
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-image-1.5', 'gpt-image-2', 'gpt-image-2.6']),
      );
      expect(AipImageGen.resolveModel(settings), 'gpt-image-1.5');
      await settings.setAipImageModel('');
      expect(AipImageGen.resolveModel(settings), 'gpt-image-2');
    });

    test('只有 Grok 分组：能用 grok-imagine-image 生图，也声明 image_gen；没有 GPT 也没有 Grok 就不声明', () async {
      final settings = await makeSettings(
        withGpt: false,
        grokModels: ['grok-4.1', 'grok-imagine-image'],
      );
      await settings.setProviderConfig(
        'Grok',
        grokWith(['grok-4.1', 'grok-imagine-image', 'grok-imagine-image-2.0']),
      );
      expect(AipImageGen.gptConfig(settings), isNull);
      expect(AipImageGen.grokConfig(settings), isNotNull);
      expect(AipImageGen.toolDefinitionFor(settings), isNotNull);
      expect(AipImageGen.resolveModel(settings), 'grok-imagine-image');

      final none = await makeSettings(withGpt: false);
      expect(AipImageGen.grokConfig(none), isNull);
      expect(AipImageGen.toolDefinitionFor(none), isNull);
    });

    test('Grok 生图模型走 OpenAI 兼容的 /v1/images/generations（不是聊天接口）', () {
      final grok = grokWith([
        'grok-4.1',
        'grok-imagine-image',
        'grok-imagine-image-2.0',
        'grok-imagine-image-quality',
        'grok-imagine-video',
      ]);
      for (final id in const [
        'grok-imagine-image',
        'grok-imagine-image-2.0',
        'grok-imagine-image-quality',
      ]) {
        expect(shouldUseOpenAIImagesApi(grok, id), isTrue, reason: id);
      }
      expect(shouldUseOpenAIImagesApi(grok, 'grok-4.1'), isFalse);
      expect(shouldUseOpenAIImagesApi(grok, 'grok-imagine-video'), isFalse);
    });

    test('画质：认识的模型四档都有；不认识的模型 low 抬成 high；乱写的回 auto', () {
      for (final m in ['gpt-image-2', 'gpt-image-2.5', 'gpt-image-2.6']) {
        expect(AipImageGen.qualityFor(m, 'low'), 'low', reason: m);
        expect(AipImageGen.qualityFor(m, 'high'), 'high');
        expect(AipImageGen.qualityFor(m, 'medium'), 'medium');
        expect(AipImageGen.qualityFor(m, 'auto'), 'auto');
      }
      expect(AipImageGen.qualityFor('gpt-image-1', 'low'), 'high');
      expect(AipImageGen.qualityFor('dall-e-3', 'low'), 'high');
      expect(AipImageGen.qualityFor('dall-e-3', 'medium'), 'medium');
      expect(AipImageGen.qualityFor('gpt-image-2', 'ultra'), 'auto');
      expect(AipImageGen.qualityFor('gpt-image-2', null), 'auto');
    });

    test('画幅 / 张数 / 提示词', () {
      expect(AipImageGen.ratioFor('16:9'), '16:9');
      expect(AipImageGen.ratioFor('4:3'), '1:1');
      expect(AipImageGen.ratioFor(null), '1:1');
      expect(AipImageGen.countFor(3), 3);
      expect(AipImageGen.countFor('2'), 2);
      expect(AipImageGen.countFor(99), 4);
      expect(AipImageGen.countFor(0), 1);
      expect(AipImageGen.countFor(null), 1);
      expect(
        AipImageGen.buildPrompt('一只猫', '16:9'),
        '一只猫\n\n画面比例 16:9，宽屏横向构图。',
      );
      expect(AipImageGen.buildPrompt('一只猫', 'bad'), '一只猫');
    });
  });

  group('参考图解析', () {
    test('last：优先最近一张画成的图；没画过就是用户最近发的图', () {
      final msgs = [
        userMsg([
          const ImagePart(uri: 'https://x/u1.png'),
          const ImagePart(uri: 'https://x/u2.png'),
        ]),
        drawMsg('toolu_a', ['https://x/g1.png', 'https://x/g2.png']),
      ];
      expect(AipImageGen.resolveRefs(['last'], msgs), ['https://x/g2.png']);
      expect(AipImageGen.resolveRefs(['last'], msgs.sublist(0, 1)), [
        'https://x/u2.png',
      ]);
      expect(AipImageGen.resolveRefs(['last_user'], msgs), [
        'https://x/u1.png',
        'https://x/u2.png',
      ]);
      expect(AipImageGen.resolveRefs(['gen:toolu_a:0'], msgs), [
        'https://x/g1.png',
      ]);
      expect(AipImageGen.resolveRefs(['gen:toolu_a'], msgs), [
        'https://x/g1.png',
        'https://x/g2.png',
      ]);
      // 去重、保持顺序
      expect(
        AipImageGen.resolveRefs(
          ['gen:toolu_a:1', 'last', 'gen:toolu_a:1'],
          msgs,
        ),
        ['https://x/g2.png'],
      );
    });

    test('用户发的 FilePart（image/*）也能当参考图；不可用的、非图片的不算', () {
      final msgs = [
        userMsg([
          const FilePart(
            uri: 'https://x/a.jpg',
            name: 'a.jpg',
            mime: 'image/jpeg',
          ),
          const FilePart(
            uri: 'https://x/b.pdf',
            name: 'b.pdf',
            mime: 'application/pdf',
          ),
          const ImagePart(uri: 'https://x/gone.png', unavailable: true),
        ]),
      ];
      expect(AipImageGen.resolveRefs(['last_user'], msgs), ['https://x/a.jpg']);
    });

    test('找不到 / 没有图 / 超过 5 张：给出给模型看的原因', () {
      final empty = [userMsg([const TextPart('你好')])];
      expect(
        () => AipImageGen.resolveRefs(['last'], empty),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            '对话里还没有可以当参考图的图。',
          ),
        ),
      );
      expect(
        () => AipImageGen.resolveRefs(['last_user'], empty),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'message', '用户还没有发过图。'),
        ),
      );
      expect(
        () => AipImageGen.resolveRefs(['gen:nope:0'], empty),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            '找不到参考图“gen:nope:0”。',
          ),
        ),
      );
      final drawn = [drawMsg('t1', ['https://x/g1.png'])];
      expect(
        () => AipImageGen.resolveRefs(['gen:t1:3'], drawn),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => AipImageGen.resolveRefs(
          ['last', 'last', 'last', 'last', 'last', 'last'],
          drawn,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            '参考图最多 5 张。',
          ),
        ),
      );
    });
  });

  group('调用', () {
    test('成功：按参数调生图接口，结果带图片、编号和元数据', () async {
      final settings = await makeSettings();
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-6.1-sol', 'gpt-image-2.6']),
      );
      ProviderConfig? sentCfg;
      String? sentModel;
      List<Map<String, dynamic>>? sentMessages;
      List<String>? sentRefs;
      Map<String, dynamic>? sentBody;
      final result = await AipImageGen.run(
        settings: settings,
        toolCallId: 'toolu_123',
        args: {
          'prompt': '一只橘猫在窗台上',
          'aspect_ratio': '3:2',
          'quality': 'low',
          'n': 2,
        },
        send: (gpt, model, messages, {userImagePaths, extraBody}) {
          sentCfg = gpt;
          sentModel = model;
          sentMessages = messages;
          sentRefs = userImagePaths;
          sentBody = extraBody;
          return Stream.fromIterable(const [
            ImageSnapshot(id: 'i0', data: 'https://x/0.png'),
            ImageSnapshot(id: 'i1', data: 'https://x/1.png'),
            Finish(),
          ]);
        },
      );
      expect(sentCfg?.apiKey, _gptKey);
      expect(sentModel, 'gpt-image-2.6');
      expect(sentRefs, isNull);
      expect(sentBody, {
        'n': 2,
        'size': '1536x1024',
        'quality': 'low',
      });
      expect(sentMessages, hasLength(1));
      expect(sentMessages!.single['role'], 'user');
      expect(
        sentMessages!.single['content'],
        '一只橘猫在窗台上\n\n画面比例 3:2，横向构图，宽大于高。',
      );
      final out = result as ClientToolResult;
      expect(out.content, contains('已生成 2 张图'));
      expect(out.content, contains('gen:toolu_123:0'));
      expect(out.content, contains('gen:toolu_123:1'));
      expect(out.content, contains('![](https://x/0.png)'));
      expect(out.content, contains('![](https://x/1.png)'));
      expect(out.content, isNot(contains('参考图')));
      final uris = mcpResultImageUris(
        readMcpResultMetadata(out.metadata),
      );
      expect(uris, ['https://x/0.png', 'https://x/1.png']);
    });

    test('调用时按偏好选模型：GPT 默认 gpt-image-2.6-sunburst；选了 Grok 就用 Grok 的配置和密钥，且不带 quality', () async {
      final settings = await makeSettings(grokModels: ['grok-imagine-image']);
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-6.1-sol', 'gpt-image-2', 'gpt-image-2.6-sunburst']),
      );
      await settings.setProviderConfig(
        'Grok',
        grokWith(['grok-4.1', 'grok-imagine-image', 'grok-imagine-video']),
      );

      Future<(ProviderConfig?, String?, Map<String, dynamic>?)> runOnce() async {
        ProviderConfig? cfg;
        String? model;
        Map<String, dynamic>? body;
        await AipImageGen.run(
          settings: settings,
          toolCallId: 'toolu_p',
          args: {
            'prompt': '一只猫',
            'aspect_ratio': '1:1',
            'quality': 'low',
            'n': 1,
          },
          send: (c, m, messages, {userImagePaths, extraBody}) {
            cfg = c;
            model = m;
            body = extraBody;
            return Stream.fromIterable(const [
              ImageSnapshot(id: 'i0', data: 'https://x/0.png'),
            ]);
          },
        );
        return (cfg, model, body);
      }

      final a = await runOnce();
      expect(a.$1?.apiKey, _gptKey);
      expect(a.$2, 'gpt-image-2.6-sunburst');
      expect(a.$3, {'n': 1, 'size': '1024x1024', 'quality': 'low'});

      await settings.setAipImageModel('grok-imagine-image');
      final b = await runOnce();
      expect(b.$1?.apiKey, _grokKey);
      expect(b.$2, 'grok-imagine-image');
      // Grok Imagine 没有 quality 参数，不发
      expect(b.$3, {'n': 1, 'size': '1024x1024'});
    });

    test('用户选的模型已从清单消失：回退到默认偏好 gpt-image-2', () async {
      final settings = await makeSettings();
      await settings.setProviderConfig(
        'GPT',
        gptWith(['gpt-image-2', 'gpt-image-2.6-sunburst']),
      );
      await settings.setAipImageModel('gpt-image-1.5');
      String? sentModel;
      await AipImageGen.run(
        settings: settings,
        args: {'prompt': '猫'},
        send: (c, m, messages, {userImagePaths, extraBody}) {
          sentModel = m;
          return Stream.fromIterable(const [
            ImageSnapshot(id: 'i0', data: 'https://x/0.png'),
          ]);
        },
      );
      expect(sentModel, 'gpt-image-2.6-sunburst');
    });

    test('改图：refs 解析成参考图传给生图接口，结果说明用了几张参考图', () async {
      final settings = await makeSettings();
      final history = [
        userMsg([const ImagePart(uri: 'https://x/user.png')]),
        drawMsg('toolu_a', ['https://x/g1.png']),
      ];
      List<String>? sentRefs;
      final result = await AipImageGen.run(
        settings: settings,
        toolCallId: 'toolu_b',
        args: {
          'prompt': '把背景换成海边',
          'refs': ['last'],
        },
        messages: history,
        send: (gpt, model, messages, {userImagePaths, extraBody}) {
          sentRefs = userImagePaths;
          return Stream.fromIterable(const [
            ImageSnapshot(id: 'i0', data: 'https://x/new.png'),
          ]);
        },
      );
      expect(sentRefs, ['https://x/g1.png']);
      final out = result as ClientToolResult;
      expect(out.content, contains('（这次用了 1 张参考图）'));
      expect(out.content, contains('gen:toolu_b:0'));
    });

    test('没有 GPT 分组 / prompt 为空 / refs 不对：不调接口，给模型一句说明', () async {
      final noGpt = await makeSettings(withGpt: false);
      var called = 0;
      Stream<StreamChunk> never() {
        called++;
        return const Stream.empty();
      }

      final a = await AipImageGen.run(
        settings: noGpt,
        args: {'prompt': '猫'},
        send: (g, m, ms, {userImagePaths, extraBody}) => never(),
      );
      expect(a, contains('没有可用的生图分组'));
      expect(a, contains('GPT'));
      final settings = await makeSettings();
      final b = await AipImageGen.run(
        settings: settings,
        args: {'prompt': '  '},
        send: (g, m, ms, {userImagePaths, extraBody}) => never(),
      );
      expect(b, contains('prompt 不能为空'));
      final c = await AipImageGen.run(
        settings: settings,
        args: {
          'prompt': '猫',
          'refs': ['last'],
        },
        send: (g, m, ms, {userImagePaths, extraBody}) => never(),
      );
      expect(c, contains('对话里还没有可以当参考图的图'));
      expect(called, 0);
    });

    test('平台没返回图片：给模型一句说明', () async {
      final settings = await makeSettings();
      final r = await AipImageGen.run(
        settings: settings,
        args: {'prompt': '猫'},
        send: (g, m, ms, {userImagePaths, extraBody}) =>
            Stream.fromIterable(const [Finish()]),
      );
      expect(r, contains('平台没有返回图片'));
    });

    test('失败分类：审核 / 429 / 5xx / 403 / 余额 / 密钥 / 网络 / 其它', () {
      ProviderHttpException httpErr(int code, String body) =>
          ProviderHttpException(
            // 按 UTF-8 构造响应体，中文错误信息不会在 latin1 编码时抛错
            http.Response.bytes(utf8.encode(body), code),
            body,
          );
      expect(
        AipImageGen.failureText(httpErr(400, 'content_policy_violation')),
        contains('内容审核'),
      );
      expect(
        AipImageGen.failureText(httpErr(429, 'rate limit')),
        contains('请求太频繁'),
      );
      expect(
        AipImageGen.failureText(httpErr(502, 'bad gateway')),
        contains('暂时忙不过来'),
      );
      expect(
        AipImageGen.failureText(httpErr(403, 'no permission')),
        contains('需要 GPT 或 Grok 分组'),
      );
      expect(
        AipImageGen.failureText(httpErr(404, 'model not found')),
        contains('需要 GPT 或 Grok 分组'),
      );
      expect(
        AipImageGen.failureText(
          httpErr(402, 'insufficient_quota: 余额不足'),
        ),
        contains('余额不足'),
      );
      expect(
        AipImageGen.failureText(httpErr(401, 'invalid_api_key')),
        contains('密钥不能用了'),
      );
      expect(
        AipImageGen.failureText(const SocketExceptionLike('failed host lookup')),
        contains('连不上平台'),
      );
      expect(
        AipImageGen.failureText(httpErr(400, 'weird')),
        contains('没有接受这次请求'),
      );
    });

    test('friendly error：HTTP 回应不误报成网络问题', () {
      final e500 = ProviderHttpException(
        http.Response('oops', 500),
        'oops',
      );
      expect(AipFriendlyErrors.classify(e500), isNull);
      final e402 = ProviderHttpException(
        http.Response('insufficient_quota', 402),
        'insufficient_quota',
      );
      expect(AipFriendlyErrors.classify(e402)?.kind, AipFriendlyKind.balance);
      final e401 = ProviderHttpException(
        http.Response('unauthorized', 401),
        'unauthorized',
      );
      expect(
        AipFriendlyErrors.classify(e401)?.kind,
        AipFriendlyKind.invalidKey,
      );
      final e403 = ProviderHttpException(
        http.Response('forbidden', 403),
        'forbidden',
      );
      expect(
        AipFriendlyErrors.classify(e403)?.kind,
        AipFriendlyKind.forbidden,
      );
      expect(
        AipFriendlyErrors.classify(const SocketExceptionLike('connection refused'))
            ?.kind,
        AipFriendlyKind.network,
      );
    });
  });
}

/// 构造一个不会被当成 ProviderHttpException 的“网络错”：用 SocketException 的文本特征。
class SocketExceptionLike implements Exception {
  const SocketExceptionLike(this.message);
  final String message;
  @override
  String toString() => 'SocketException: $message';
}
