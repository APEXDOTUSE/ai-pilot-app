// “抓包式”核对：用和正式版完全一样的地址（https://claude-gpt.cc/...）把
// 登录 → 备密钥 → 取模型清单 → 查余额用量 → Claude 对话 → GPT 对话 跑一遍，
// 网络白名单记录进程里发生过的每一次连接。发往网关的连接被改接到本机的假网关，
// 所以不会发出任何真实请求；除网关以外的任何连接都会让测试失败。
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_usage.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

class _Seen {
  _Seen(this.method, this.host, this.path, this.headers, this.body);
  final String method;
  final String host;
  final String path;
  final Map<String, String> headers;
  final String body;
}

String _sse(List<(String?, Map<String, dynamic>)> events, {bool done = false}) {
  final b = StringBuffer();
  for (final (name, data) in events) {
    if (name != null) b.writeln('event: $name');
    b.writeln('data: ${jsonEncode(data)}');
    b.writeln();
  }
  if (done) b.writeln('data: [DONE]\n');
  return b.toString();
}

final _claudeStream = _sse([
  (
    'message_start',
    {
      'type': 'message_start',
      'message': {
        'id': 'msg_1',
        'type': 'message',
        'role': 'assistant',
        'model': 'claude-opus-5-5',
        'content': <dynamic>[],
        'usage': {'input_tokens': 12, 'output_tokens': 1},
      },
    },
  ),
  (
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'thinking', 'thinking': ''},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'thinking_delta', 'thinking': '用户在打招呼，'},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'thinking_delta', 'thinking': '礼貌回应即可。'},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'signature_delta', 'signature': 'c2ln'},
    },
  ),
  ('content_block_stop', {'type': 'content_block_stop', 'index': 0}),
  (
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 1,
      'content_block': {'type': 'text', 'text': ''},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 1,
      'delta': {'type': 'text_delta', 'text': '你好！'},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 1,
      'delta': {'type': 'text_delta', 'text': '有什么可以帮你？'},
    },
  ),
  ('content_block_stop', {'type': 'content_block_stop', 'index': 1}),
  (
    'message_delta',
    {
      'type': 'message_delta',
      'delta': {'stop_reason': 'end_turn', 'stop_sequence': null},
      'usage': {'output_tokens': 20},
    },
  ),
  ('message_stop', {'type': 'message_stop'}),
]);

Map<String, dynamic> _chunk(Map<String, dynamic> delta, {String? finish}) => {
  'id': 'chatcmpl-1',
  'object': 'chat.completion.chunk',
  'model': 'gpt-6.1-sol',
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
};

final _gptStream = _sse([
  (null, _chunk({'role': 'assistant', 'content': ''})),
  (null, _chunk({'reasoning_content': '简单问候。'})),
  (null, _chunk({'content': '你好，'})),
  (null, _chunk({'content': '我是 GPT。'})),
  (null, _chunk(<String, dynamic>{}, finish: 'stop')),
], done: true);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;
  late HttpServer server;
  late List<_Seen> seen;
  late http.Client fake;
  HttpOverrides? previous;

  setUp(() async {
    gw = FakeGateway();
    fake = gw.client();
    seen = <_Seen>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decodeStream(req);
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
      final host = req.headers.host ?? '';
      seen.add(_Seen(req.method, host, req.uri.path, headers, body));
      final res = req.response;
      if (req.uri.path == '/v1/messages' ||
          req.uri.path == '/v1/chat/completions') {
        res.headers.contentType = ContentType('text', 'event-stream');
        res.add(
          utf8.encode(
            req.uri.path == '/v1/messages' ? _claudeStream : _gptStream,
          ),
        );
        await res.close();
        return;
      }
      // 其余接口交给内存里的假网关
      final forwarded =
          http.Request(req.method, Uri.parse('https://$host${req.uri}'))
            ..headers.addAll(headers)
            ..body = body;
      final r = await http.Response.fromStream(await fake.send(forwarded));
      res.statusCode = r.statusCode;
      res.headers.contentType = ContentType.json;
      res.add(r.bodyBytes);
      await res.close();
    });

    previous = HttpOverrides.current;
    HttpOverrides.global = AipHttpOverrides();
    AipNetworkGuard.blockedHosts.clear();
    AipNetworkGuard.connectedHosts.clear();
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
  });

  tearDown(() async {
    AipNetworkGuard.debugGatewayConnector = null;
    HttpOverrides.global = previous;
    await server.close(force: true);
  });

  test('全流程只连接 claude-gpt.cc', () async {
    // 1. 平台账号登录（真实的 HTTP 栈，地址是正式地址）
    final session = AipSession(
      store: MemoryAipSecureStore(),
      deviceModel: () async => 'Pixel 9',
    );
    AipSession.instance = session;
    await session.login(gw.email, gw.password);
    expect(session.isLoggedIn, isTrue);

    // 2. 设置加载、取模型清单、默认模型
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    await AipProviderSync.refresh(settings);
    expect(settings.currentModelId, 'claude-opus-5-5');

    // 3. 余额和今日用量
    final usage = await fetchAipUsage(session);
    expect(usage!.balance, 12.5);

    // 4. Claude 对话（Anthropic 原生格式，流式，带思考过程）
    Future<(String, String)> chat(String provider, String model) async {
      final text = StringBuffer();
      final thinking = StringBuffer();
      await for (final chunk in ChatApiService.sendMessageStream(
        config: settings.getProviderConfig(provider),
        modelId: model,
        messages: const [
          {'role': 'user', 'content': '你好'},
        ],
      )) {
        if (chunk is TextDelta) text.write(chunk.text);
        if (chunk is ReasoningDelta) thinking.write(chunk.text);
      }
      return (text.toString(), thinking.toString());
    }

    final (claudeText, claudeThinking) = await chat(
      'Claude',
      'claude-opus-5-5',
    );
    expect(claudeText, '你好！有什么可以帮你？');
    expect(claudeThinking, '用户在打招呼，礼貌回应即可。');

    // 5. GPT 对话（OpenAI 兼容格式）
    final (gptText, gptThinking) = await chat('GPT', 'gpt-6.1-sol');
    expect(gptText, '你好，我是 GPT。');
    expect(gptThinking, '简单问候。');

    // ---- 核对：连接 ----
    expect(AipNetworkGuard.connectedHosts, {AipConfig.gatewayHost});
    expect(AipNetworkGuard.blockedHosts, isEmpty);
    expect(seen.map((r) => r.host).toSet(), {AipConfig.gatewayHost});

    // ---- 核对：请求 ----
    final paths = seen.map((r) => '${r.method} ${r.path}').toSet();
    expect(paths, {
      'POST /api/v1/auth/login',
      'GET /api/v1/keys',
      'GET /api/v1/groups/available',
      'POST /api/v1/keys',
      'GET /v1/models',
      'GET /api/v1/user/profile',
      'GET /api/v1/usage/dashboard/stats',
      'POST /v1/messages',
      'POST /v1/chat/completions',
    });

    final claudeKey = session.keyFor(AipApp.claude);
    final gptKey = session.keyFor(AipApp.gpt);
    final claudeReq = seen.firstWhere((r) => r.path == '/v1/messages');
    expect(claudeReq.headers['x-api-key'], claudeKey);
    expect(claudeReq.headers['authorization'], 'Bearer $claudeKey');
    expect(claudeReq.headers['anthropic-version'], '2023-06-01');
    final claudeBody = jsonDecode(claudeReq.body) as Map<String, dynamic>;
    expect(claudeBody['model'], 'claude-opus-5-5');
    expect(claudeBody['stream'], isTrue);
    // 这一版是纯聊天：不带任何工具
    expect(claudeBody.containsKey('tools'), isFalse);

    final gptReq = seen.firstWhere((r) => r.path == '/v1/chat/completions');
    expect(gptReq.headers['authorization'], 'Bearer $gptKey');
    final gptBody = jsonDecode(gptReq.body) as Map<String, dynamic>;
    expect(gptBody['model'], 'gpt-6.1-sol');
    expect(gptBody.containsKey('tools'), isFalse);

    // 登录请求之外，账号密码不出现在任何请求里；密钥只出现在发给网关的鉴权头里
    for (final r in seen.where((r) => r.path != '/api/v1/auth/login')) {
      expect(r.body.contains(gw.password), isFalse, reason: r.path);
    }
    // 没有任何统计、上报类的请求
    expect(
      seen.where(
        (r) => RegExp(
          'report|telemetry|analytics|diag|ping|heartbeat|update',
        ).hasMatch(r.path),
      ),
      isEmpty,
    );
  });

  test('上游代码里的第三方地址：经同一网络栈请求时被拒绝，不建立连接', () async {
    // 这些是上游各功能（更新检查、内置服务商、内置搜索、模型资料、在线字体、
    // 图表渲染、头像、其他服务商）会访问的地址。界面入口已经收起；这里证明
    // 即使代码走到，也连不出去。
    const urls = [
      'https://kelivo.psycheas.top/update.json',
      'https://api.psycheas.top/v1/models',
      'https://models.dev/api.json',
      'https://fonts.gstatic.com/s/x.ttf',
      'https://www.plantuml.com/plantuml/svg/abc',
      'https://q2.qlogo.cn/headimg_dl?dst_uin=1&spec=100',
      'https://favicone.com/example.com',
      'https://api.openai.com/v1/models',
      'https://api.anthropic.com/v1/models',
      'https://openrouter.ai/api/v1/models',
      'https://api.tavily.com/search',
      'https://registry.npmjs.org/@openai/codex/latest',
      'https://esm.sh/markdown-it@14.0.0',
    ];
    for (final url in urls) {
      await expectLater(
        http.get(Uri.parse(url)),
        throwsA(anything),
        reason: url,
      );
    }
    expect(AipNetworkGuard.connectedHosts, isEmpty);
    expect(AipNetworkGuard.blockedHosts, {
      for (final url in urls) Uri.parse(url).host,
    });
    expect(seen, isEmpty);
  });
}
